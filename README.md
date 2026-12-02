# asdf-pipelinek

[asdf](https://asdf-vm.com) plugin for [PipelineK](https://github.com/Rubentxu/pipeline-kotlin).

Installs the **official release ZIP** from
[github.com/Rubentxu/pipeline-kotlin/releases](https://github.com/Rubentxu/pipeline-kotlin/releases),
verifies its SHA-256 against the published `SHA256SUMS`, and fails closed on any
mismatch. The plugin **never compiles PipelineK** and **never installs Java**.

## Install

```bash
asdf plugin add pipelinek https://github.com/Rubentxu/asdf-pipelinek.git
asdf install pipelinek 0.40.0        # or the latest stable
asdf set --home pipelinek 0.40.0     # or per-project with asdf local
```

## Requirements

- **JDK 21+** must be available (system JDK, SDKMAN, or `asdf` java plugin).
  The plugin does not install Java. If `pipelinek version` fails with a Java
  error, see the hint printed by `bin/install`.
- `curl`, `unzip`, `sha256sum` (coreutils), `awk`, `find`, `zip` (tests only).

## GitHub Authentication (Optional)

The plugin uses the GitHub API to list available versions. To avoid rate limits:

1. **Using gh CLI** (recommended):
   ```bash
   gh auth login
   ```

2. **Using environment variable**:
   ```bash
   export GITHUB_TOKEN="your_token_here"
   ```

3. **Without authentication**: Works but has a rate limit of 60 requests/hour.

The plugin resolves a token from `GITHUB_TOKEN`, `GITHUB_API_TOKEN`, the `gh`
CLI, or `~/.config/gh/hosts.yml`, in that order. A failed authenticated request
is retried anonymously, so a stale token cannot make the plugin unusable.

### Reading install errors

`bin/download` reports the HTTP status it got, so a failure says which problem
you actually have instead of a generic "could not download":

| Message | Meaning | Fix |
|---|---|---|
| `... does not exist: version X was not found` | No such release (HTTP 404) | `asdf list all pipelinek` to see real versions |
| `GitHub refused the request (HTTP 403)` | Anonymous rate limit (60/hour) or rejected token | `gh auth login`, or `export GITHUB_TOKEN=...` |
| `rate limit exceeded (HTTP 429)` | Throttled | Wait, or authenticate |
| `could not reach GitHub` | DNS/proxy/TLS failure, no response | Check your connection and `HTTPS_PROXY` |

Every one of these still aborts without installing anything.


## How the artifact is found

The plugin does **not** build the asset name from the version. It reads it out
of the `SHA256SUMS` manifest the release publishes: the single entry shaped like
a distribution archive (`pipelinek-<something>.zip`) is the artifact, and its
name is whatever the release actually used.

This matters because a release tag and its asset name are independent. The
`v0.47.0` line publishes `v0.47.0-rc1`'s archive as
`pipelinek-0.47.0-rc1.zip` but `v0.47.0-rc2`'s as `pipelinek-0.47.0.zip`, and a
GA promoted from a candidate keeps the candidate's asset name. A plugin that
derived the name from the tag could install neither: it would request a file no
release has ever published. Reading the name fixes release candidates and
promoted GA releases at the same time, without either renaming assets.

If the manifest lists no such entry, or more than one, the install aborts
without installing anything.

## Detecting corrupt installs

asdf answers `version X is already installed` **without revalidating the
directory**, so an install labelled `0.103.0` that holds `0.102.0`'s jars — a
copy, a rename, a half-written leftover — serves the old version silently
forever. Rebuilding one is `asdf uninstall pipelinek X && asdf install
pipelinek X` (`asdf install --force` does NOT exist as of asdf v0.19.0, measured
locally). The plugin closes the hole at three moments:

**`bin/install` verifies its own work.** Before declaring success it compares
every installed `bin/` and `lib/` file against the still-on-disk verified
archive, and runs the name-level health check below. A mismatch aborts the
install, removes the partial tree, and costs no network (the archive is
already in hand).

**`bin/exec-env` tripwire.** On every `pipelinek` invocation, the callback
compares the install directory's label with the version baked into the names of
its `lib/pipeline-application-*.jar` files. A provable mismatch prints a
warning to stderr with the exact repair command. It never blocks the command,
never starts a JVM, and says nothing about layouts it cannot judge (a promoted
GA holding its candidate's jars is legitimate; so is the duplicate-jar shape of
the real v0.51.0-rc1 archive). Silence it with
`export PIPELINEK_SKIP_INSTALL_CHECK=1`.

**`bin/verify-install` doctor.** Checks every installed version (or just the
ones you name):

```bash
bash bin/verify-install              # name-level check, offline, fast
bash bin/verify-install --deep       # + re-download the release ZIP, verify its
                                     #   published SHA-256, compare every bin/
                                     #   and lib/ file digest
bash bin/verify-install --fix        # remove installs PROVEN corrupt
```

`--fix` only deletes what is demonstrably inconsistent: an install that could
not be verified (network down, release gone) is reported `UNVERIFIED` and left
untouched — a failed fetch is not evidence about the install. After a removal,
reinstall normally:

```bash
asdf install pipelinek 0.103.0
``` Guessing between candidates is exactly the failure
this replaces.

## Version policy

- `asdf install pipelinek <version>` accepts any published release tag,
  including prereleases like `0.40.0-rc1` (always pinned explicitly).
- `asdf latest pipelinek` returns **stable releases only**; prereleases
  (`-rc*`, etc.) are never the default.
- `asdf latest pipelinek <prefix>` narrows to that prefix, e.g.
  `asdf latest pipelinek 0.40` → `0.40.0`.

## Requirements

- **JDK 21+** must be available (system JDK, SDKMAN, or `asdf` java plugin).
  The plugin does not install Java. If `pipelinek version` fails with a Java
  error, see the hint printed by `bin/install`.
- `curl`, `unzip`, `sha256sum` (coreutils), `awk`, `find`, `zip` (tests only).

## Security

Every download is verified against the `SHA256SUMS` asset published with the
release. A digest mismatch aborts the install before any file is placed.
Releases also ship CycloneDX SBOMs (`bom.json`/`bom.xml`) — see the release page.

## Development

```bash
./test/run-tests.bash    # offline contract tests, no network required
shellcheck bin/* lib/*.bash test/*.bash
```

The tests replay a recorded copy of the upstream release API
(`test/fixtures/releases.json`) through a `curl` stub, and cover the three
defects that previously made every install fail: wrong digest-manifest asset
name, a hardcoded assumption about the ZIP's top-level directory name, and a
`bin/latest` callback that asdf never invokes.

## License

MIT
