# glyphux/installer

![Smoke CI](https://github.com/glyphux/installer/actions/workflows/smoke.yml/badge.svg)

The installer repository for **glyphux** — per the owner's three-repo split,
installer/registry work lives in their own repositories, never in
`glyphux/glyphux` (the core repo) `dev` branch.

This repository is **infrastructure + installer development only**. It
contains no Go code and no `go.mod`; nothing here reaches into
`glyphux/glyphux` internals or source.

## The artifact contract this repo consumes

Everything this repo installs comes from **GitHub Releases on
`glyphux/glyphux`** — never from core internals, never from source, never
from an ad-hoc build. The core repo's release pipeline
(`.github/workflows/release.yml`, driven by `cmd/glyphux-release` there)
publishes, per version tag push, the following for each platform:

| Asset | Shape |
|---|---|
| `glyphux-<version>-<goos>-<goarch>.zip` | deterministic per-platform archive containing `glyphux`, `glyphuxd` (`.exe` on Windows) and a `VERSION` file |
| `SHA256SUMS` | `sha256sum`-format listing (`<hex>  <name>`) covering every archive |

Platform matrix (5): `linux/amd64`, `linux/arm64`, `darwin/amd64`,
`darwin/arm64`, `windows/amd64`.

### Resolution rules (locked)

- **Default**: resolve the **latest release** of `glyphux/glyphux` via the
  GitHub API and use its archives.
- **Pin**: an operator may set `GLYPHUX_VERSION` (e.g. `v0.2.0`) to pin a
  specific release; no other resolution is supported.
- **Boundary**: released artifacts **only**. This repo never reads
  `glyphux/glyphux` source, never builds from source, and never touches
  core internals. If the artifact contract changes in core, it changes
  here first (this README + the installer tests), then the installer
  adapts — never the reverse.
- **Integrity**: every downloaded archive is verified against the release's
  `SHA256SUMS` before anything is extracted or executed.

## Layout

- `windows/` — the Windows installer (`install.ps1`): single-user, no
  admin, no service (locked decision). Also the graphical wrapper
  (`setup.iss`, see below).
- `launcher/` — Option C (no UI): locate the daemon, start it, poll its
  HTTP health endpoint, open the browser.
- `tests/` — behavior-first smoke tests (run with `pwsh`).

## Graphical installer (setup.exe)

`windows/setup.iss` is an Inno Setup 6 script that produces a
**double-clickable `Glyphux-Setup-<version>.exe`** for non-technical users.
It is a THIN WRAPPER by design: it packages the same engine
(`windows/install.ps1` + `launcher/launcher.ps1`) and its `[Code]` step
executes the engine, which does the download, verification (manifest
signature → manifest↔SHA256SUMS → zip-vs-manifest), zip-slip-safe
extraction, transactional install, rollback, state, and Start Menu shortcut
creation. There is **no reimplemented install logic** in the `.iss` (the
static test `tests/setup-iss.ps1` fails if any is added). Same locked
decisions as the engine: per-user (`%LOCALAPPDATA%\Programs\Glyphux`), no
admin, no service.

Engine failures are never silent: the engine runs from a `[Code]`
`Exec(...)` (not a `[Run]` entry — Inno ignores `[Run]` exit codes), the
`ResultCode <> 0` check shows a critical dialog naming the failure and the
install log (`%LOCALAPPDATA%\Glyphux\logs`) and aborts the wizard
(`RaiseException`), so a failed checksum/signature/health install never
presents a "Setup completed" success.

Uninstall ownership: `[UninstallRun]` runs `windows/install.ps1 -Uninstall`
first, so Control-Panel uninstall removes the engine's `versions\`,
`current` junction, `state.json`/`current.json` and the Start Menu shortcut
(the engine preserves user data under `%LOCALAPPDATA%\Glyphux` by
default); Inno then removes whatever remains of the `{app}` payload.

### Build

Requires Inno Setup 6.3+ (for `x64compatible` / ARM64-capable
`ArchitecturesAllowed`). The version is NEVER hardcoded in the script —
it is injected from the single-source `VERSION` file:

```sh
ISCC.exe /DVersion=$(cat VERSION) windows/setup.iss
```

Missing `/DVersion` fails the compile (`#ifndef Version` → `#error`), so a
stale or unknown-version setup cannot be built silently. Output lands in
`build/setup/Glyphux-Setup-<version>.exe` (gitignored). The engine accepts
the same bare version (`Test-GlyphuxVersion`), keeping setup.exe and the
installed release consistent.

### Signing

Signing is strictly opt-in via a preprocessor guard — no cert path is
hardcoded in the script:

```sh
ISCC.exe /DVersion=$(cat VERSION) /DSignTool="... signtool command using \"$f\" ..." windows/setup.iss
```

The release pipeline supplies `/DSignTool` from secrets only; without it
the setup is built unsigned (dev). The pinned release public key
(`keys/release-pubkey.asc`) is included only when a release build passes
`/DIncludeReleaseKey=1`. **Pairing rule (SX-3):** a key-bundled setup must
be paired ONLY with a genuinely signed core release — whenever the release
pipeline passes `/DIncludeReleaseKey=1` it MUST also set the signing
secrets (and `/DSignTool`). If the core manifest is unsigned or the
signature is missing/refused, the engine fails closed ("unsigned release
not permitted" / "no pinned public key") and the `[Code]` error dialog
surfaces that failure instead of a silent success.

### CI

- `smoke.yml` runs the static `setup-iss` contract (S12/S13) on both
  runners in the hermetic engine suite.
- `setup-exe.yml` (windows-latest) installs Inno Setup, runs the static
  contract, runs the compile smoke (`tests/setup-compile.ps1` — compile
  only, the produced setup.exe is never executed), and uploads the setup
  artifact. No signing cert in dev CI.

## Testing

The smoke tests (`tests/install-dryrun-smoke.ps1`, `tests/launcher-smoke.ps1`)
run in CI on both `windows-latest` and `ubuntu-latest` (pwsh is preinstalled
on both). Locally, a patched PowerShell is required (≥ 7.2.9 / ≥ 7.3.3) due
to the `Expand-Archive` zip-slip CVE; the installer mitigates it by only
extracting checksum-verified archives from the trusted release source.

## Security

See [SECURITY.md](SECURITY.md). In short: report issues privately; the
installer verifies artifact checksums before executing anything.
