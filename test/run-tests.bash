#!/usr/bin/env bash
# Offline contract tests for the asdf-pipelinek plugin.
#
# No network: upstream responses are served from recorded fixtures through a
# curl stub on PATH. Every test asserts a behaviour that previously failed in
# production, so a regression here is a regression for users.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Exported: the curl stub is a separate process and reads these from the env.
export FIXTURES="${REPO_ROOT}/test/fixtures"
PASS=0
FAIL=0
FAILED_NAMES=()

red()   { printf '\033[31m%s\033[0m\n' "$1"; }
green() { printf '\033[32m%s\033[0m\n' "$1"; }

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES+=("$1")
  red "  FAIL $1"
  shift
  [ "$#" -gt 0 ] && printf '       %s\n' "$@"
  return 0
}

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    ok "$name"
  else
    fail "$name" "expected: [$expected]" "actual:   [$actual]"
  fi
}

assert_contains() {
  local name="$1" needle="$2" haystack="$3"
  case "$haystack" in
    *"$needle"*) ok "$name" ;;
    *) fail "$name" "expected to contain: [$needle]" "actual: [$haystack]" ;;
  esac
}

assert_not_contains() {
  local name="$1" needle="$2" haystack="$3"
  case "$haystack" in
    *"$needle"*) fail "$name" "expected NOT to contain: [$needle]" "actual: [$haystack]" ;;
    *) ok "$name" ;;
  esac
}

assert_status() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    ok "$name"
  else
    fail "$name" "expected exit: $expected" "actual exit:   $actual"
  fi
}

section() { printf '\n%s\n' "$1"; }

# Build a sandbox that mirrors a release ZIP: one top-level dir holding bin/ and
# lib/. The dir name deliberately does NOT match the version, mirroring the real
# v0.43.0 artifact whose top dir is "pipelinek-0.43.0-rc1".
make_release_zip() {
  local out="$1" topdir="$2"
  local work
  work="$(mktemp -d)"
  mkdir -p "${work}/${topdir}/bin" "${work}/${topdir}/lib"
  cat > "${work}/${topdir}/bin/pipelinek" <<'LAUNCHER'
#!/bin/sh
# stand-in for the Gradle launcher: resolves APP_HOME as the parent of bin/
APP_HOME=$( cd -P "$(dirname "$0")/.." > /dev/null && printf '%s\n' "$PWD" )
if [ -d "$APP_HOME/lib" ]; then
  echo "pipelinek-ok lib=$(ls "$APP_HOME/lib" | tr '\n' ',')"
else
  echo "pipelinek-broken: no lib at $APP_HOME/lib" >&2
  exit 1
fi
LAUNCHER
  chmod +x "${work}/${topdir}/bin/pipelinek"
  echo "dummy-jar" > "${work}/${topdir}/lib/pipeline-application.jar"
  ( cd "$work" && zip -qr "$out" "$topdir" )
  rm -rf "$work"
}

# A curl stub that serves recorded fixtures, so tests never touch the network.
# Lookup order: $STUB_FIXTURES (per-test overrides) then $FIXTURES (committed).
make_curl_stub() {
  local dir="$1"
  mkdir -p "$dir"
  cat > "${dir}/curl" <<STUB
#!/usr/bin/env bash
# Test double for curl. Serves recorded fixtures by URL basename; no network.
# Honours the real flags the plugin uses: -fsSL, --retry N, -o FILE, -H header,
# and -w FORMAT. -w matters: bin/download reads the HTTP status to tell a missing
# version (404) apart from a refused request (403), so a stub that ignored -w
# would feed the plugin a status string real curl never sends.
out=""
url=""
prev=""
wfmt=""
for a in "\$@"; do
  case "\$prev" in
    -o) out="\$a"; prev=""; continue ;;
    -w) wfmt="\$a"; prev=""; continue ;;
  esac
  case "\$a" in
    -o) prev="-o"; continue ;;
    -w) prev="-w"; continue ;;
    http*) url="\$a" ;;
  esac
  prev="\$a"
done

# Emit the -w format the way real curl does: %-expansions become the status,
# anything else passes through.
emit_status() {
  [ -z "\$wfmt" ] && return 0
  case "\$wfmt" in
    *'%{http_code}'*) printf '%s' "\${wfmt//'%{http_code}'/\$1}" ;;
    *) printf '%s' "\$wfmt" ;;
  esac
}

# Drop the query string, then map a bare path to its recorded file.
path="\${url%%\?*}"
name="\$(basename "\$path")"
[ -z "\$name" ] && name=releases

# A download path the SERVER refuses: the stub answers with the status the
# test names and serves NO body, so the plugin sees the refusal and not a
# truncated file. This is the shape of the measured 2026-11-08 outage, where
# github.com answered 504 for every release asset while the API answered.
case "\$url" in
  */releases/download/*)
    if [ -n "\${STUB_DOWNLOAD_STATUS:-}" ]; then
      emit_status "\$STUB_DOWNLOAD_STATUS"
      exit 22
    fi
    ;;
esac

for base in "\${STUB_FIXTURES:-}" "\$FIXTURES"; do
  [ -z "\$base" ] && continue
  [ -d "\$base" ] || continue
  for cand in "\$name" "\$name.json" "\$name.txt"; do
    if [ -f "\$base/\$cand" ]; then
      if [ -n "\$out" ]; then cat "\$base/\$cand" > "\$out"; else cat "\$base/\$cand"; fi
      emit_status 200
      exit 0
    fi
  done
done

echo "curl(stub): no fixture for \$url" >&2
emit_status "\${STUB_STATUS:-404}"
exit 22
STUB
  chmod +x "${dir}/curl"
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# shellcheck source=../lib/common.bash
source "${REPO_ROOT}/lib/common.bash"

########################################################################
section "version helpers (lib/common.bash)"

assert_eq "latest stable ignores prereleases" \
  "0.43.0" \
  "$(printf '%s\n' '0.43.0-rc1 0.43.0 0.42.0-rc1 0.40.0 0.39.0 0.1.0' | pk_latest_stable)"

assert_eq "latest stable, newline separated" \
  "0.43.0" \
  "$(printf '%s\n' 0.43.0-rc1 0.43.0 0.40.0 | pk_latest_stable)"

assert_eq "no stable version yields empty output" \
  "" \
  "$(printf '%s\n' 0.43.0-rc1 0.42.0-rc2 | pk_latest_stable)"

assert_eq "sorts numerically, not lexically" \
  "0.1.0 0.2.0 0.10.0 0.39.0" \
  "$(printf '%s\n' 0.39.0 0.10.0 0.2.0 0.1.0 | pk_sort_versions | tr '\n' ' ' | sed 's/ $//')"

assert_eq "orders rc numerically (rc1<rc2<rc10)" \
  "0.40.0-rc1 0.40.0-rc2 0.40.0-rc10" \
  "$(printf '%s\n' 0.40.0-rc10 0.40.0-rc2 0.40.0-rc1 | pk_sort_versions | tr '\n' ' ' | sed 's/ $//')"

assert_eq "orders multi-digit patch numerically" \
  "0.43.9 0.43.10" \
  "$(printf '%s\n' 0.43.10 0.43.9 | pk_sort_versions | tr '\n' ' ' | sed 's/ $//')"

assert_eq "stable follows its own prereleases (SemVer precedence)" \
  "0.40.0-rc1 0.40.0" \
  "$(printf '%s\n' 0.40.0 0.40.0-rc1 | pk_sort_versions | tr '\n' ' ' | sed 's/ $//')"

assert_eq "alpha/beta are prereleases" "yes" \
  "$(pk_is_prerelease 1.0.0-beta1 && echo yes || echo no)"
assert_eq "plain version is not a prerelease" "yes" \
  "$(pk_is_prerelease 0.43.0 && echo no || echo yes)"
assert_eq "build metadata counts as unstable" "yes" \
  "$(pk_is_prerelease '0.43.0+build5' && echo yes || echo no)"

assert_eq "prefix filter keeps only matching lines" \
  "0.43.0 0.43.0-rc1" \
  "$(printf '%s' '0.43.0 0.43.0-rc1 0.42.0' | pk_filter_prefix 0.43 | tr '\n' ' ' | sed 's/ $//')"
# asdf matches a version query as a plain prefix ("list all nodejs 18" selects
# every 18.x), so 0.4 legitimately matches 0.432.0. The filter must not
# over-match on a NON-prefix version, which is what 9.9 checks.
assert_eq "prefix filter matches 0.4x family" \
  "0.4.0 0.432.0 0.43.0" \
  "$(printf '%s' '0.4.0 0.432.0 0.43.0' | pk_filter_prefix 0.4 | tr '\n' ' ' | sed 's/ $//')"
assert_eq "prefix filter rejects a non-matching major" \
  "" \
  "$(printf '%s' '0.4.0 0.43.0' | pk_filter_prefix 9.9 | tr '\n' ' ' | sed 's/ *$//')"

# Sorting must terminate on any input, including equal fragments.
assert_eq "sorting equal versions terminates" \
  "0.43.0 0.43.0" \
  "$(printf '%s\n' 0.43.0 0.43.0 | pk_sort_versions | tr '\n' ' ' | sed 's/ $//')"

########################################################################
section "the archive name is READ from the manifest, not derived from the tag"

# The real v0.43.0 release publishes an asset named exactly "SHA256SUMS".
assert_eq "digest manifest asset name" "SHA256SUMS" "$(pk_sums_asset)"
assert_eq "release URL shape" \
  "https://github.com/Rubentxu/pipeline-kotlin/releases/download/v0.43.0/SHA256SUMS" \
  "$(pk_release_url 0.43.0 SHA256SUMS)"

# A manifest writer, so each test states its fixture as data and not as shell.
write_manifest() { cat > "$1"; }

M="${WORK}/m1"

# THE regression. v0.47.0-rc2 publishes its archive as "pipelinek-0.47.0.zip"
# under the tag "v0.47.0-rc2", alongside an sbom and two json manifests. A plugin
# that built the name from the tag asked for "pipelinek-0.47.0-rc2.zip", which
# no release has ever published, so no release candidate of this project could
# be installed. Reading the name out of the manifest resolves it.
write_manifest "$M" <<'SUMS'
02b1632edcd351bce3ee49ab735b72df21941595036ef5edcb7dbb3d4e9dd635  pipelinek-0.47.0.zip
f6d158afb015e8016bd21b2534a8526ac38181e8512a75f19e5038302787b2dc  pipelinek-0.47.0.sbom.json
e491f02e99a495bba412173c3c1c717e099d44160b4e7957c6192654f8113579  distribution-manifest.json
e6583293b43f1c30de98789e6f7d4e539cc9970b2e4ea35fbb77cfd6982ba7a4  candidate-handoff.json
SUMS
assert_eq "resolves the rc2 archive, whose name differs from its tag" \
  "pipelinek-0.47.0.zip" "$(pk_distribution_zip "$M")"
assert_eq "digest comes from the same manifest" \
  "02b1632edcd351bce3ee49ab735b72df21941595036ef5edcb7dbb3d4e9dd635" \
  "$(pk_manifest_digest "$M" pipelinek-0.47.0.zip)"
# The sbom shares the version prefix, so classification cannot be a bare
# "starts with pipelinek-" test.
assert_not_contains "the sbom is not mistaken for the archive" \
  "sbom" "$(pk_distribution_zip "$M")"

# A release with both runtime and SDK ZIPs must select only the runtime ZIP.
write_manifest "$M" <<'SUMS'
02b1632edcd351bce3ee49ab735b72df21941595036ef5edcb7dbb3d4e9dd635  pipelinek-0.47.0.zip
aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  pipelinek-0.47.0.sdk.zip
SUMS
assert_eq "runtime archive wins when release also has an SDK ZIP" \
  "pipelinek-0.47.0.zip" "$(pk_distribution_zip "$M")"
assert_eq "only the runtime ZIP is returned as a candidate" \
  "$(printf '02b1632edcd351bce3ee49ab735b72df21941595036ef5edcb7dbb3d4e9dd635\tpipelinek-0.47.0.zip')" \
  "$(pk_manifest_dist_rows "$M")"

# v0.47.0-rc1 did carry a tag-shaped name, and must still resolve.
write_manifest "$M" <<'SUMS'
3bbe586b1fa2e6574fd11c1dd79292d51c330e92e7da87bf4f4c47071bbc0d7c  pipelinek-0.47.0-rc1.zip
85020ea692fe92161b803acd4f840184fc19a11ffdf74326ad89b0f4d446b146  pipelinek-0.47.0-rc1.sbom.json
SUMS
assert_eq "resolves an rc1 archive named after its tag" \
  "pipelinek-0.47.0-rc1.zip" "$(pk_distribution_zip "$M")"

# A promoted GA carries the candidate's asset name verbatim under the GA tag, so
# the GA-shaped manifest has to resolve to the same bytes the candidate shipped.
write_manifest "$M" <<'SUMS'
02b1632edcd351bce3ee49ab735b72df21941595036ef5edcb7dbb3d4e9dd635  pipelinek-0.47.0.zip
02b1632edcd351bce3ee49ab735b72df21941595036ef5edcb7dbb3d4e9dd635  pipelinek-0.47.0.sbom.json
SUMS
assert_eq "resolves the GA archive" "pipelinek-0.47.0.zip" "$(pk_distribution_zip "$M")"

# The older plain shape, unchanged.
write_manifest "$M" <<'SUMS'
59478baf669407aa905239e3754aff48d77d20f8fad4de8e48464583fb929397  pipelinek-0.46.0.zip
5591480be83676a1172a3b714f52926b92a54ef133998a7652f9ce1f1e66ddd2  pipelinek-0.46.0.sbom.json
SUMS
assert_eq "resolves a plain GA archive" "pipelinek-0.46.0.zip" "$(pk_distribution_zip "$M")"

# Unresolvable manifests must fail closed rather than fall back to a guess.
write_manifest "$M" <<'SUMS'
deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef  manifest.json
SUMS
out="$(pk_distribution_zip "$M" 2>&1)"
assert_status "a manifest with no archive fails closed" "1" "$?"
assert_contains "and says so" "no distribution archive" "$out"

write_manifest "$M" <<'SUMS'
aaaa  pipelinek-0.47.0.zip
bbbb  pipelinek-0.47.0-hotfix.zip
SUMS
out="$(pk_distribution_zip "$M" 2>&1)"
assert_status "two candidate archives fail closed" "1" "$?"
assert_contains "ambiguity is named as such" "ambiguous" "$out"

# One name with two digests is a self-contradicting manifest. Accepting either
# digest would reduce the SHA-256 check to proving the file matches one of two
# conflicting claims.
write_manifest "$M" <<'SUMS'
aaaa  pipelinek-0.47.0.zip
bbbb  pipelinek-0.47.0.zip
SUMS
out="$(pk_manifest_digest "$M" pipelinek-0.47.0.zip 2>&1)"
assert_status "conflicting digests fail closed" "1" "$?"
assert_contains "and report the contradiction" "different digests" "$out"

# The same name repeated with the same digest is benign.
write_manifest "$M" <<'SUMS'
aaaa  pipelinek-0.47.0.zip
aaaa  pipelinek-0.47.0.zip
SUMS
assert_eq "a repeated identical entry still resolves" "aaaa" \
  "$(pk_manifest_digest "$M" pipelinek-0.47.0.zip 2>/dev/null)"

out="$(pk_manifest_digest "$M" pipelinek-9.9.9.zip 2>&1)"
assert_status "an unknown asset has no digest" "1" "$?"

# Manifest shapes seen in the wild: CRLF line endings, the binary-mode '*'
# marker, single-tab separation, and leading indentation.
write_manifest "$M" <<'SUMS'
  cccc	pipelinek-0.47.0.zip
SUMS
assert_eq "leading blanks and tab separation parse" "pipelinek-0.47.0.zip" \
  "$(pk_distribution_zip "$M")"

printf 'dddd *pipelinek-0.47.0.zip\r\n' > "$M"
assert_eq "binary-mode marker and CRLF parse" "dddd" \
  "$(pk_manifest_digest "$M" pipelinek-0.47.0.zip 2>/dev/null)"

########################################################################
section "bin/download resolves the archive from the release (P0-1 regression)"

STUB_BIN="${WORK}/stubbin"
make_curl_stub "$STUB_BIN"

DL="${WORK}/dl"
mkdir -p "$DL"
make_release_zip "${DL}/pipelinek-0.43.0.zip" "pipelinek-0.43.0-rc1"
real_digest="$(sha256sum "${DL}/pipelinek-0.43.0.zip" | awk '{print $1}')"

# Per-test manifest overrides live in the sandbox, never in the repo.
SUMS="${WORK}/sums"
mkdir -p "$SUMS"
export STUB_FIXTURES="$SUMS"

# The ZIP is a real local artifact; copy it where the stub can serve it by name.
cp "${DL}/pipelinek-0.43.0.zip" "${SUMS}/"

printf '%s  pipelinek-0.43.0.zip\n' "$real_digest" > "${SUMS}/SHA256SUMS"
out="$(PATH="${STUB_BIN}:$PATH" ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL" "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "download succeeds with correct asset names" "0" "$?"
assert_contains "download reports verification" "SHA-256 verified" "$out"

# A digest that does not match must abort and leave nothing usable behind.
DL_BAD="${WORK}/dlbad"
mkdir -p "$DL_BAD"
cp "${DL}/pipelinek-0.43.0.zip" "${DL_BAD}/"
printf '%s  pipelinek-0.43.0.zip\n' \
  "0000000000000000000000000000000000000000000000000000000000000000" \
  > "${SUMS}/SHA256SUMS"

out="$(PATH="${STUB_BIN}:$PATH" ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL_BAD" "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "download fails closed on digest mismatch" "1" "$?"
assert_contains "download explains the mismatch" "verification FAILED" "$out"

# A manifest that lists no distribution archive at all must also fail closed.
printf 'deadbeef  some-other-file.zip\n' > "${SUMS}/SHA256SUMS"
out="$(PATH="${STUB_BIN}:$PATH" ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL_BAD" "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "download fails closed when the manifest lists no archive" "1" "$?"
assert_contains "download explains the unresolvable manifest" \
  "does not identify a distribution archive" "$out"

# A manifest naming the artifact with a binary-mode '*' marker must still verify.
printf '%s *pipelinek-0.43.0.zip\n' "$real_digest" > "${SUMS}/SHA256SUMS"
out="$(PATH="${STUB_BIN}:$PATH" ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL_BAD" "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "sha256sum binary-mode manifest is tolerated" "0" "$?"

# THE regression, end to end. Version 0.47.0-rc2 whose archive is published as
# "pipelinek-0.47.0.zip". Before this change the plugin requested
# "pipelinek-0.47.0-rc2.zip", which 404s, and no release candidate of this
# project could be installed by asdf or mise.
RC_DL="${WORK}/dlrc"
RC_SUMS="${WORK}/sumsrc"
mkdir -p "$RC_DL" "$RC_SUMS"
make_release_zip "${RC_SUMS}/pipelinek-0.47.0.zip" "pipelinek-0.47.0"
rc_digest="$(sha256sum "${RC_SUMS}/pipelinek-0.47.0.zip" | awk '{print $1}')"
cat > "${RC_SUMS}/SHA256SUMS" <<SUMSRC
${rc_digest}  pipelinek-0.47.0.zip
${rc_digest}  pipelinek-0.47.0.sbom.json
SUMSRC

out="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="$RC_SUMS" ASDF_INSTALL_TYPE=version \
  ASDF_INSTALL_VERSION=0.47.0-rc2 ASDF_DOWNLOAD_PATH="$RC_DL" \
  "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "an rc whose archive is named after the GA installs" "0" "$?"
assert_contains "it asks for the name the release published" \
  "download/v0.47.0-rc2/pipelinek-0.47.0.zip" "$out"
assert_contains "and verifies it" "SHA-256 verified" "$out"
if [ -f "${RC_DL}/pipelinek-0.47.0.zip" ]; then
  ok "the archive lands under its published name"
else
  fail "the archive lands under its published name" \
    "download dir: $(find "$RC_DL" -mindepth 1 | tr '\n' ' ')"
fi

RC_INSTALL="${WORK}/installrc"
out="$(ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.47.0-rc2 \
  ASDF_DOWNLOAD_PATH="$RC_DL" ASDF_INSTALL_PATH="$RC_INSTALL" \
  "${REPO_ROOT}/bin/install" 2>&1)"
assert_status "and installs from it" "0" "$?"
if [ -x "${RC_INSTALL}/bin/pipelinek" ]; then
  ok "an rc installs a working launcher"
else
  fail "an rc installs a working launcher" \
    "tree: $(find "$RC_INSTALL" -maxdepth 2 | tr '\n' ' ')"
fi

# Restore the fixture the remaining sections rely on.
printf '%s  pipelinek-0.43.0.zip\n' "$real_digest" > "${SUMS}/SHA256SUMS"

########################################################################
section "the download has two paths"

# MEASURED on 2026-11-08: github.com answered HTTP 504 for EVERY release
# asset of this project AND of an unrelated one, for twenty minutes, while
# api.github.com answered normally and served the very same asset by its id.
# A user in that window was told the release was unusable, and it was not.
#
# So the direct path is tried first and the REST API is the second road to the
# same bytes. The digest is verified after the download either way, so the
# second road cannot change WHICH bytes are accepted.

API_DIR="${WORK}/api"
mkdir -p "$API_DIR"
# The single release the API answers for a tag lookup.
cat > "${API_DIR}/v0.43.0" <<'JSON'
{
  "tag_name": "v0.43.0",
  "name": "PipelineK v0.43.0",
  "assets": [
    {
      "url": "https://api.github.com/repos/Rubentxu/pipeline-kotlin/releases/assets/4242",
      "id": 4242,
      "name": "SHA256SUMS"
    },
    {
      "url": "https://api.github.com/repos/Rubentxu/pipeline-kotlin/releases/assets/4343",
      "id": 4343,
      "name": "pipelinek-0.43.0.zip"
    }
  ]
}
JSON
# The bytes the API serves, addressed by the asset id.
printf '%s  pipelinek-0.43.0.zip\n' "$real_digest" > "${API_DIR}/4242"
cp "${DL}/pipelinek-0.43.0.zip" "${API_DIR}/4343"

DL_504="${WORK}/dl504"
mkdir -p "$DL_504"
out_504="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="$API_DIR" STUB_DOWNLOAD_STATUS=504 \
  ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL_504" "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "a download path the server refuses does not stop the install" "0" "$?"
assert_contains "and the bytes it served are still verified" "SHA-256 verified" "$out_504"

# When NEITHER path serves the bytes, the install fails closed. The second
# road is a fallback, never a way to accept something unverified.
DL_504_ALSO="${WORK}/dl504also"
mkdir -p "$DL_504_ALSO"
out_504_also="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="${WORK}/empty" \
  STUB_DOWNLOAD_STATUS=504 ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL_504_ALSO" "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "a download refused on both paths fails closed" "1" "$?"
assert_contains "and says the release is unusable" \
  "unusable without its digest manifest" "$out_504_also"

########################################################################
section "download distinguishes WHY a fetch failed"

# The point of capturing the HTTP status: a 404 (no such version) and a 403
# (rate limit / refused) used to produce the identical opaque message, so a user
# could not tell a typo from a throttled request. These force each status
# through the stub and assert the two messages genuinely differ.

DL_404="${WORK}/dl404"
mkdir -p "$DL_404"
out_404="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="${WORK}/empty" STUB_STATUS=404 \
  ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=9.99.99 \
  ASDF_DOWNLOAD_PATH="$DL_404" "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "404 fails closed" "1" "$?"
assert_contains "404 says the version does not exist" "does not exist" "$out_404"
assert_contains "404 points at list all" "list all" "$out_404"

DL_403="${WORK}/dl403"
mkdir -p "$DL_403"
out_403="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="${WORK}/empty" STUB_STATUS=403 \
  ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL_403" "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "403 fails closed" "1" "$?"
assert_contains "403 names the HTTP status" "403" "$out_403"
assert_contains "403 suggests authenticating" "GITHUB_TOKEN" "$out_403"
# The decisive assertion: a 404 must NOT read like a 403 and vice versa.
assert_not_contains "403 does not claim the version is missing" \
  "does not exist" "$out_403"
assert_not_contains "404 does not blame the rate limit" \
  "rate limit" "$out_404"

# A request that never reached the server (DNS/proxy/TLS) reports 000, which is
# a network problem, not a missing version.
DL_000="${WORK}/dl000"
mkdir -p "$DL_000"
out_000="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="${WORK}/empty" STUB_STATUS=000 \
  ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL_000" "${REPO_ROOT}/bin/download" 2>&1)"
assert_status "network failure fails closed" "1" "$?"
assert_contains "000 says GitHub was unreachable" "could not reach" "$out_000"
assert_not_contains "000 does not claim the version is missing" \
  "does not exist" "$out_000"

# Fail-closed must be total: no partial artifact may survive a failed fetch.
assert_eq "404 leaves no partial download behind" "0" \
  "$(find "$DL_404" -mindepth 1 | grep -c . || true)"

########################################################################
section "bin/install handles a mismatched top-level dir (P0-2 regression)"

INSTALL="${WORK}/install"
mkdir -p "$INSTALL"
out="$(ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL" ASDF_INSTALL_PATH="$INSTALL" \
  "${REPO_ROOT}/bin/install" 2>&1)"
assert_status "install succeeds despite mismatched dir name" "0" "$?"

if [ -x "${INSTALL}/bin/pipelinek" ]; then
  ok "launcher is at \$ASDF_INSTALL_PATH/bin/pipelinek"
else
  fail "launcher is at \$ASDF_INSTALL_PATH/bin/pipelinek" \
    "tree: $(find "$INSTALL" -maxdepth 2 | tr '\n' ' ')"
fi

if [ -d "${INSTALL}/lib" ]; then
  ok "lib/ is hoisted next to bin/"
else
  fail "lib/ is hoisted next to bin/" "tree: $(find "$INSTALL" -maxdepth 2 | tr '\n' ' ')"
fi

leftover="$(find "$INSTALL" -mindepth 1 -maxdepth 1 -type d -name 'pipelinek-*' | wc -l)"
assert_eq "no nested leftover version dir" "0" "$leftover"

# The launcher resolves lib/ relative to its own parent, so the flattened tree
# must actually run.
out="$("${INSTALL}/bin/pipelinek" 2>&1)"
assert_status "installed launcher executes" "0" "$?"
assert_contains "installed launcher finds lib/" "pipelinek-ok" "$out"

# list-bin-paths must now succeed and expose the right path.
out="$(ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_INSTALL_PATH="$INSTALL" "${REPO_ROOT}/bin/list-bin-paths" 2>&1)"
assert_status "list-bin-paths succeeds after install" "0" "$?"
assert_eq "list-bin-paths reports bin" "bin" "$(printf '%s' "$out" | tr -d '[:space:]')"

# Fail closed when the download step produced nothing.
out="$(ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="${WORK}/empty" ASDF_INSTALL_PATH="${WORK}/install-empty" \
  "${REPO_ROOT}/bin/install" 2>&1)"
assert_status "install fails closed without a verified download" "1" "$?"
assert_contains "install says what it looked for" "no pipelinek-*.zip" "$out"

# Two archives in the download directory means resolution cannot be trusted, and
# installing either would be a coin flip on which release this is.
AMB="${WORK}/dlamb"
mkdir -p "$AMB"
cp "${DL}/pipelinek-0.43.0.zip" "${AMB}/"
cp "${DL}/pipelinek-0.43.0.zip" "${AMB}/pipelinek-0.43.0-other.zip"
out="$(ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$AMB" ASDF_INSTALL_PATH="${WORK}/install-amb" \
  "${REPO_ROOT}/bin/install" 2>&1)"
assert_status "install fails closed on two archives" "1" "$?"
assert_contains "and refuses to guess" "Refusing to guess" "$out"
assert_eq "nothing was installed" "0" \
  "$(find "${WORK}/install-amb" -mindepth 1 2>/dev/null | grep -c . || true)"

########################################################################
section "latest-stable callback honours the asdf contract (P0-3 regression)"

if [ -x "${REPO_ROOT}/bin/latest-stable" ]; then
  ok "bin/latest-stable exists (the name asdf 0.19 invokes)"
else
  fail "bin/latest-stable exists (the name asdf 0.19 invokes)" \
    "asdf calls bin/latest-stable; bin/latest is never invoked"
fi

if [ -e "${REPO_ROOT}/bin/latest" ]; then
  fail "bin/latest is gone (it was dead code)" "remove the never-invoked callback"
else
  ok "bin/latest is gone (it was dead code)"
fi

VERSIONS="0.1.0 0.2.0 0.39.0 0.39.1-rc4 0.40.0 0.40.0-rc8 0.43.0 0.43.0-rc1"
assert_eq "latest stable from a mixed list" \
  "0.43.0" "$(printf '%s' "$VERSIONS" | pk_latest_stable)"
assert_eq "prefix query 0.40 returns latest stable 0.40.x" \
  "0.40.0" "$(printf '%s' "$VERSIONS" | pk_filter_prefix 0.40 | pk_latest_stable)"
assert_eq "prefix query 0.39 returns latest stable 0.39.x" \
  "0.39.0" "$(printf '%s' "$VERSIONS" | pk_filter_prefix 0.39 | pk_latest_stable)"

# The callback must work end to end against the recorded release fixture.
# An empty override dir means "no per-test overrides", so the committed
# releases.json fixture is still used.
#
# PATH must carry the stub here. Without it this callback reached the real
# GitHub API and returned whichever release is newest today, so the assertion
# silently tested production instead of the fixture, and only failed because
# upstream had moved on since the fixture was recorded. Every run that did NOT
# fail was a run that proved nothing about the contract.
export STUB_FIXTURES="$WORK/no-overrides"
mkdir -p "$STUB_FIXTURES"
assert_eq "latest-stable callback returns the newest stable" \
  "0.43.0" "$(PATH="${STUB_BIN}:$PATH" "${REPO_ROOT}/bin/latest-stable" 2>/dev/null)"
assert_eq "latest-stable honours a prefix query" \
  "0.40.0" "$(PATH="${STUB_BIN}:$PATH" "${REPO_ROOT}/bin/latest-stable" 0.40 2>/dev/null)"
assert_eq "latest-stable fails closed for an unknown query" "1" \
  "$(PATH="${STUB_BIN}:$PATH" "${REPO_ROOT}/bin/latest-stable" 9.99 >/dev/null 2>&1; echo $?)"

########################################################################
section "bin/list-all output contract"

out="$(PATH="${STUB_BIN}:$PATH" "${REPO_ROOT}/bin/list-all" 2>&1)"
status=$?
assert_status "list-all succeeds against fixture" "0" "$status"

# asdf requires ONE line, space separated, newest last.
lines="$(printf '%s' "$out" | grep -c '')"
assert_eq "list-all emits a single line" "1" "$lines"
assert_eq "list-all lists every recorded release" "22" \
  "$(printf '%s' "$out" | tr ' ' '\n' | grep -c .)"
newest="$(printf '%s' "$out" | tr ' ' '\n' | pk_latest_stable)"
assert_eq "newest stable is last after sorting" "0.43.0" "$newest"
assert_not_contains "no prerelease leaks as newest" "-rc" "$newest"
# The stable release must be the final token, so asdf's tail fallback is safe.
assert_eq "last token is the newest stable release" "0.43.0" \
  "$(printf '%s' "$out" | tr ' ' '\n' | grep -v '^$' | tail -1)"

FALLBACK_FIXTURES="${WORK}/empty-release-list"
mkdir -p "$FALLBACK_FIXTURES"
printf '[]\n' > "${FALLBACK_FIXTURES}/releases.json"
cat > "${FALLBACK_FIXTURES}/tags.json" <<'TAGS'
[
  {"ref": "refs/tags/v0.74.0-rc1"},
  {"ref": "refs/tags/v0.75.0"},
  {"ref": "refs/tags/wu-lpr-090"},
  {"ref": "refs/tags/checkpoint-2026-10-22"}
]
TAGS
fallback_versions="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="$FALLBACK_FIXTURES" \
  "${REPO_ROOT}/bin/list-all" 2>/dev/null)"
assert_status "empty release list falls back to Git tag refs" "0" "$?"
assert_eq "fallback returns only SemVer tags" "0.74.0-rc1 0.75.0" \
  "$(printf '%s' "$fallback_versions" | tr ' ' '\n' | pk_sort_versions | tr '\n' ' ' | sed 's/ $//')"
latest_fallback="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="$FALLBACK_FIXTURES" \
  "${REPO_ROOT}/bin/latest-stable" 2>/dev/null)"
assert_eq "latest-stable resolves the stable version from tag refs" "0.75.0" "$latest_fallback"

# Build a minimal installed tree: executable launcher plus the named runtime
# jars. Defined here because both new sections need it.
make_install_tree() {
  # $1 root, then the versions of the pipeline-application jars to place.
  local root="$1"; shift
  mkdir -p "${root}/bin" "${root}/lib"
  printf '#!/bin/sh\necho stub\n' > "${root}/bin/pipelinek"
  chmod +x "${root}/bin/pipelinek"
  local jv
  for jv in "$@"; do
    printf 'content-%s\n' "$jv" > "${root}/lib/pipeline-application-${jv}.jar"
  done
}

########################################################################
section "bin/install verifies its own work (the already-installed trap)"

# asdf revalidates NOTHING after the first install, so the only moment a broken
# tree can be caught for free is while the verified archive is still in hand.
# These tests pin that the gate aborts and leaves no half-install behind.

make_versioned_zip() {
  # $1 out, $2 topdir, $3 version baked into the runtime jar's NAME.
  local out="$1" topdir="$2" jar_version="$3"
  local work; work="$(mktemp -d)"
  mkdir -p "${work}/${topdir}/bin" "${work}/${topdir}/lib"
  printf '#!/bin/sh\necho v\n' > "${work}/${topdir}/bin/pipelinek"
  chmod +x "${work}/${topdir}/bin/pipelinek"
  printf 'j\n' > "${work}/${topdir}/lib/pipeline-application-${jar_version}.jar"
  ( cd "$work" && zip -qr "$out" "$topdir" )
  rm -rf "$work"
}

GATE_DL="${WORK}/gatedl"
mkdir -p "$GATE_DL"
# The archive itself is consistent; its jar merely says 9.99.9 while the install
# is requested as 0.43.0. That is exactly the mislabeled-install shape.
make_versioned_zip "${GATE_DL}/pipelinek-0.43.0.zip" "pipelinek-0.43.0" 9.99.9
out="$(ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$GATE_DL" ASDF_INSTALL_PATH="${WORK}/gateinstall" \
  "${REPO_ROOT}/bin/install" 2>&1)"
status=$?
assert_eq "install fails closed on a mislabeled runtime jar" "1" "$status"
assert_contains "and names the inconsistency" "inconsistent" "$out"
assert_eq "and leaves nothing installed" "0" \
  "$(find "${WORK}/gateinstall" -mindepth 1 2>/dev/null | grep -c . || true)"

# The honest path still installs, and now says the tree was checked against the
# archive it came from.
out="$(ASDF_INSTALL_TYPE=version ASDF_INSTALL_VERSION=0.43.0 \
  ASDF_DOWNLOAD_PATH="$DL" ASDF_INSTALL_PATH="${WORK}/install-ok" \
  "${REPO_ROOT}/bin/install" 2>&1)"
status=$?
assert_status "a faithful archive still installs" "0" "$status"
assert_contains "install verifies the tree against the archive" \
  "Verified: installed bin/ and lib/ match" "$out"
assert_contains "and keeps its announced success line" "pipelinek 0.43.0 installed." "$out"

# --- the shared helpers both bin/install and bin/verify-install now use ---
ARCH="${WORK}/archroot"
make_install_tree "$ARCH" 1.0.0
rc=0; out="$(pk_install_matches_archive "$ARCH" "$ARCH")" || rc=$?
assert_eq "a tree matches itself" "0" "$rc"
printf 'tampered\n' > "${ARCH}/lib/pipeline-application-1.0.0.jar"
rc=0; out="$(pk_install_matches_archive "$ARCH" "$ARCH")" || rc=$?
# self-comparison cannot see this; compare against a pristine copy instead.
ARCH2="${WORK}/archroot2"
make_install_tree "$ARCH2" 1.0.0
rc=0; out="$(pk_install_matches_archive "$ARCH2" "$ARCH")" || rc=$?
assert_eq "an edited file is caught by digest" "1" "$rc"
assert_contains "and pointed at by name" "digest differs: lib/pipeline-application-1.0.0.jar" "$out"
rm -f "${ARCH2}/bin/pipelinek"
rc=0; out="$(pk_install_matches_archive "$ARCH2" "$ARCH")" || rc=$?
assert_contains "a missing file is named as absent" "absent from install: bin/pipelinek" "$out"

FLAT="${WORK}/flatarch"
make_install_tree "$FLAT" 1.0.0
assert_eq "a flat tree is its own runtime root" "$FLAT" "$(pk_find_runtime_root "$FLAT")"
NESTED="${WORK}/nestedarch"
mkdir -p "${NESTED}/pipelinek-0.43.0-rc1/bin"
printf '#!/bin/sh\n' > "${NESTED}/pipelinek-0.43.0-rc1/bin/pipelinek"
chmod +x "${NESTED}/pipelinek-0.43.0-rc1/bin/pipelinek"
assert_eq "a wrapper dir is resolved structurally, not by name" \
  "${NESTED}/pipelinek-0.43.0-rc1" "$(pk_find_runtime_root "$NESTED")"
rc=0; pk_find_runtime_root "${WORK}/no-here-at-ll" >/dev/null || rc=$?
assert_eq "a tree with no launcher has no runtime root" "1" "$rc"

########################################################################
section "corrupt install detection (bin/exec-env, bin/verify-install)"

# asdf answers "already installed" without revalidating the directory, so a
# dir labelled 0.103.0 can hold 0.102.0's jars forever. These tests pin the
# two defences: the exec-env tripwire and the verify-install doctor.

HEALTH="${WORK}/installs/pipelinek/0.103.0"
make_install_tree "$HEALTH" 0.103.0
rc=0; out="$(pk_install_health "$HEALTH")" || rc=$?
assert_eq "matching install is healthy" "0" "$rc"

# THE production failure: asdf said 0.103.0 was installed, pipelinek said 0.102.0.
mkdir -p "${WORK}/installs/pipelinek"
make_install_tree "${WORK}/installs/pipelinek/0.103.0x" 0.102.0
rc=0; out="$(pk_install_health "${WORK}/installs/pipelinek/0.103.0x")" || rc=$?
assert_eq "a dir holding another version's jars is flagged" "1" "$rc"
assert_contains "and the reason names the real jar version" "0.102.0" "$out"

# A promoted rc ships the GA's bytes: 0.43.0 legitimately holds
# pipeline-application-0.43.0-rc1.jar (measured on the real 0.43.0 install).
RC_OK="${WORK}/installs/pipelinek/0.43.0-promoted"
make_install_tree "$RC_OK" 0.43.0-rc1
rc=0; out="$(pk_install_health "$RC_OK")" || rc=$?
assert_status "the promoted-rc base version is NOT flagged: $out" "0" "$rc"

MIXED="${WORK}/installs/pipelinek/0.103.0-mixed"
make_install_tree "$MIXED" 0.103.0 0.102.0
rc=0; out="$(pk_install_health "$MIXED")" || rc=$?
assert_eq "mixed runtime jars are flagged" "1" "$rc"
assert_contains "and the reason says they mix" "mixes 2" "$out"

# Measured on the real v0.51.0-rc1 install: that archive ships every jar twice,
# as 0.51.0 and 0.51.0-rc1. Same base, so it is a promote-era build quirk, not
# a copied install. Flagging it would make the tripwire cry wolf on a release
# asdf itself installed from verified bytes.
DUAL="${WORK}/installs/pipelinek/0.51.0-rc1-dual"
make_install_tree "$DUAL" 0.51.0 0.51.0-rc1
rc=0; out="$(pk_install_health "$DUAL")" || rc=$?
assert_status "an rc dir holding its GA's duplicate jars is NOT flagged: $out" "0" "$rc"

EMPTY="${WORK}/installs/pipelinek/0.99.0-empty"
mkdir -p "$EMPTY"
rc=0; out="$(pk_install_health "$EMPTY")" || rc=$?
assert_eq "an empty leftover dir is flagged" "1" "$rc"

JARS="${WORK}/installs/pipelinek/0.99.0-otherlayout"
mkdir -p "${JARS}/bin" "${JARS}/lib"
printf '#!/bin/sh\n' > "${JARS}/bin/pipelinek"; chmod +x "${JARS}/bin/pipelinek"
printf 'x\n' > "${JARS}/lib/some-other-thing.jar"
rc=0; out="$(pk_install_health "$JARS")" || rc=$?
assert_status "an unknown-but-nonempty layout is NOT flagged: $out" "0" "$rc"

# --- bin/exec-env contract ---
out="$(ASDF_INSTALL_PATH="${WORK}/installs/pipelinek/0.103.0x" \
  "${REPO_ROOT}/bin/exec-env" 2>"${WORK}/warn.txt")"
status=$?
assert_eq "exec-env never blocks a command" "0" "$status"
assert_eq "exec-env emits no stdout (asdf evals it)" "" "$out"
warn="$(cat "${WORK}/warn.txt")"
assert_contains "exec-env warns about the corrupt dir on stderr" "corrupt" "$warn"
assert_contains "and gives the exact repair command" \
  "asdf uninstall pipelinek 0.103.0x" "$warn"

out="$(ASDF_INSTALL_PATH="$HEALTH" "${REPO_ROOT}/bin/exec-env" 2>&1)"
assert_eq "a healthy install is silent on both streams" "" "$out"

out="$(ASDF_INSTALL_PATH="${WORK}/installs/pipelinek/0.103.0x" \
  PIPELINEK_SKIP_INSTALL_CHECK=1 "${REPO_ROOT}/bin/exec-env" 2>&1)"
assert_eq "the skip switch silences the tripwire entirely" "" "$out"

out="$(ASDF_INSTALL_PATH="${WORK}/installs/pipelinek/does-not-exist" \
  "${REPO_ROOT}/bin/exec-env" 2>&1)"
status=$?
assert_eq "a missing install dir still exits 0 (warn, never block)" "0" "$status"

# --- bin/verify-install: cheap mode ---
DATA="${WORK}/data"
make_install_tree "${DATA}/installs/pipelinek/0.102.0" 0.102.0
make_install_tree "${DATA}/installs/pipelinek/0.103.0" 0.102.0   # the bug
out="$(ASDF_DATA_DIR="$DATA" "${REPO_ROOT}/bin/verify-install" 2>&1)"
status=$?
assert_eq "verify-install exits 1 when a corrupt install exists" "1" "$status"
# The report is column-padded; normalise spaces so the assertions state the
# pairing of version and verdict, not the padding width.
norm="$(printf '%s' "$out" | tr -s ' ')"
assert_contains "it names the corrupt version" "0.103.0 CORRUPT" "$norm"
assert_contains "and passes the healthy one" "0.102.0 OK" "$norm"

out="$(ASDF_DATA_DIR="$DATA" "${REPO_ROOT}/bin/verify-install" 0.99.9 2>&1)"
status=$?
assert_eq "an uninstalled version is reported, not an error" "0" "$status"
assert_contains "and says NOT INSTALLED" "NOT INSTALLED" "$out"

out="$(ASDF_DATA_DIR="$DATA" "${REPO_ROOT}/bin/verify-install" --fix 2>&1)"
assert_contains "--fix removes the corrupt install" "REMOVED" "$out"
if [ ! -e "${DATA}/installs/pipelinek/0.103.0" ]; then
  ok "the corrupt dir is actually gone"
else
  fail "the corrupt dir is actually gone" "still there"
fi
if [ -x "${DATA}/installs/pipelinek/0.102.0/bin/pipelinek" ]; then
  ok "--fix never touches the healthy install"
else
  fail "--fix never touches the healthy install" "it was removed or broke"
fi

out="$(ASDF_DATA_DIR="${WORK}/no-data-here" "${REPO_ROOT}/bin/verify-install" 2>&1)"
assert_status "no installs at all is not a failure" "0" "$?"
assert_contains "and it says where it looked" "no pipelinek installs found" "$out"

# --- bin/verify-install: --deep against a served archive ---
# A deep check is the only one that catches jars NAMED correctly whose BYTES
# were edited or left half-written. The archive is served by the curl stub, so
# this stays hermetic.
DEEP_ZIP="${WORK}/deepsrc"
mkdir -p "$DEEP_ZIP"
cat > "${DEEP_ZIP}/launcher-bytes" <<'LAUNCHER'
#!/bin/sh
echo deep-stub-launcher
LAUNCHER
make_deep_release() {
  # Builds pipelinek-0.43.0.zip with a versioned runtime jar, publishes its
  # digest into the fixtures dir, and prints the zip path.
  local work; work="$(mktemp -d)"
  mkdir -p "${work}/pipelinek-0.43.0/bin" "${work}/pipelinek-0.43.0/lib"
  cp "${DEEP_ZIP}/launcher-bytes" "${work}/pipelinek-0.43.0/bin/pipelinek"
  chmod +x "${work}/pipelinek-0.43.0/bin/pipelinek"
  printf 'official-runtime-bytes\n' > "${work}/pipelinek-0.43.0/lib/pipeline-application-0.43.0.jar"
  ( cd "$work" && zip -qr "${DEEP_ZIP}/pipelinek-0.43.0.zip" pipelinek-0.43.0 )
  rm -rf "$work"
  local d; d="$(sha256sum "${DEEP_ZIP}/pipelinek-0.43.0.zip" | awk '{print $1}')"
  printf '%s  pipelinek-0.43.0.zip\n' "$d" > "${DEEP_ZIP}/SHA256SUMS"
}
make_deep_release

# Install through the REAL pipeline (download+install against the stub) so the
# tree under test has exactly the shape bin/install produces.
DEEP_DATA="${WORK}/deepdata"
DEEP_DL="${WORK}/deepdl"
mkdir -p "$DEEP_DL"
PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="$DEEP_ZIP" ASDF_INSTALL_TYPE=version \
  ASDF_INSTALL_VERSION=0.43.0 ASDF_DOWNLOAD_PATH="$DEEP_DL" \
  "${REPO_ROOT}/bin/download" >/dev/null 2>&1
PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="$DEEP_ZIP" ASDF_INSTALL_TYPE=version \
  ASDF_INSTALL_VERSION=0.43.0 ASDF_DOWNLOAD_PATH="$DEEP_DL" \
  ASDF_INSTALL_PATH="${DEEP_DATA}/installs/pipelinek/0.43.0" \
  "${REPO_ROOT}/bin/install" >/dev/null 2>&1

out="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="$DEEP_ZIP" ASDF_DATA_DIR="$DEEP_DATA" \
  "${REPO_ROOT}/bin/verify-install" --deep 2>&1)"
status=$?
assert_eq "deep verification passes a faithful install" "0" "$status"
assert_contains "and reports it against the archive" "matches 0.43.0 archive" "$out"

# Correct file NAME, correct directory label, wrong BYTES: the cheap check
# cannot see this, the deep one must. The label has to stay 0.43.0 or the
# cheap check would catch the copy first and the deep path would go untested.
TAMPER_DATA="${WORK}/deepdata2"
TAMPERED="${TAMPER_DATA}/installs/pipelinek/0.43.0"
mkdir -p "${TAMPER_DATA}/installs/pipelinek"
cp -r "${DEEP_DATA}/installs/pipelinek/0.43.0" "$TAMPERED"
printf 'tampered\n' > "${TAMPERED}/lib/pipeline-application-0.43.0.jar"
out="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="$DEEP_ZIP" ASDF_DATA_DIR="$TAMPER_DATA" \
  "${REPO_ROOT}/bin/verify-install" --deep 2>&1)"
status=$?
assert_eq "deep verification catches edited bytes under a correct name" "1" "$status"
assert_contains "and points at the exact file" "digest differs: lib/pipeline-application-0.43.0.jar" "$out"

# A version the network cannot confirm is UNVERIFIED, never CORRUPT, and --fix
# must leave it alone: a failed fetch is not evidence about the install.
out="$(PATH="${STUB_BIN}:$PATH" STUB_FIXTURES="${WORK}/no-overrides" \
  ASDF_DATA_DIR="$DEEP_DATA" "${REPO_ROOT}/bin/verify-install" --deep --fix 0.43.0 2>&1)"
status=$?
assert_eq "an unfetchable archive is not an install failure" "0" "$status"
assert_contains "and it is reported as UNVERIFIED" "UNVERIFIED" "$out"
if [ -x "${DEEP_DATA}/installs/pipelinek/0.43.0/bin/pipelinek" ]; then
  ok "--fix never removes an install it could not verify"
else
  fail "--fix never removes an install it could not verify" "it was deleted"
fi

assert_status "a bad option is a usage error" "2" \
  "$("${REPO_ROOT}/bin/verify-install" --nope >/dev/null 2>&1; echo $?)"

########################################################################
printf '\n'
if [ "$FAIL" -eq 0 ]; then
  green "all ${PASS} assertions passed"
  exit 0
fi
red "${FAIL} of $((PASS + FAIL)) assertions failed:"
for n in "${FAILED_NAMES[@]}"; do printf '  - %s\n' "$n"; done
exit 1
