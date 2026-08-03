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

## macOS DMG + Linux AppImage packaging (I7/I8)

The same release binaries (`glyphuxd` + `glyphux` from a release build dir,
`BUILD_DIR`) are wrapped for macOS and Linux by two thin, fail-closed build
scripts — both shellcheck-clean, both single-sourcing the version from the
repo `VERSION` file (arg `$1` / env `VERSION` override, never hardcoded).

### macOS — `macos/dmg/build-dmg.sh`

```sh
BUILD_DIR=<dir with glyphuxd + glyphux> macos/dmg/build-dmg.sh [version]
```

- Assembles `Glyphux.app` fresh into `dist/` and wraps it in
  `dist/Glyphux-<version>.dmg` (UDZO, volume `Glyphux <version>`).
- Fail-closed: missing/invalid version, missing `BUILD_DIR` binaries,
  missing `Info.plist`/`AppIcon.icns` (never fabricated in-repo), or a
  missing `hdiutil` (not on macOS) each stop with a clear message and
  non-zero exit.
- `codesign` runs ONLY when an identity is provided via `APPLE_CERT`
  (opt-in; never hardcoded). Without it the dmg is built unsigned.
- `macos/app/Contents/Info.plist` carries `CFBundleShortVersionString` and
  `CFBundleVersion` equal to the repo `VERSION` (single source; asserted by
  `tests/macos-build.sh`).

### macOS signing/notarization — `macos/signing/notarize.sh`

```sh
APPLE_CERT="Developer ID Application: <Team> (<ID>)" \
APPLE_NOTARY_PROFILE=<keychain profile> \
  macos/signing/notarize.sh
```

- Codesign (deep, hardened runtime), `notarytool submit --wait`, staple.
- **Never passes the notary credential on argv.** Auth is via
  `APPLE_NOTARY_PROFILE` (keychain profile) or the native env credentials
  `APPLE_ID` + `APPLE_PASSWORD` + `APPLE_TEAM_ID`; the inline
  `apple-id:password:team-id` argv form is deliberately removed (visible to
  `ps`). Fails closed when no auth source is present. Secrets never live in
  the repo and are never echoed.

### Linux — `linux/appimage/build-appimage.sh`

```sh
BUILD_DIR=<dir with glyphuxd + glyphux> linux/appimage/build-appimage.sh [version]
```

- Assembles the standard AppDir (`AppRun` → `usr/bin/glyphuxd`, `glyphux`,
  `glyphux.desktop` with `Exec=glyphuxd`, hicolor icon) into `dist/`, then
  `appimagetool` produces `dist/Glyphux-<version>-x86_64.AppImage`.
- Fail-closed: version, `BUILD_DIR` binaries, and icon
  (`linux/desktop/glyphux.png`, never fabricated in-repo) are each guarded;
  a missing `appimagetool` stops with a clear message after the AppDir is
  assembled (exit 1).

### Release signing (documented, never hardcoded)

`codesign`/`notarize.sh` run ONLY when the release pipeline supplies the
secrets (`APPLE_CERT`, `APPLE_NOTARY_PROFILE` or the `APPLE_ID` env trio) —
never in dev CI, never committed. Artifacts from dev CI are unsigned by
design; the release pipeline signs before publishing.

### CI (`packaging.yml`)

- `smoke.yml` lint job: static S16/S17/S18 contracts (`tests/macos-build.sh
  --static`, `tests/macos-notarize.sh`, `tests/linux-appimage.sh --static`)
  plus `build-scripts-lint.sh` (bash -n + shellcheck).
- `macos-dmg` (macos-latest): hermetic S16 build — asserts a UDZO
  `Glyphux-<version>.dmg` and uploads it as **`glyphux-dmg-smoke`**.
- `linux-appimage` (ubuntu-latest): installs the **pinned** appimagetool
  `1.9.1` (sha256-verified; never `continuous`), hermetic S18 build — asserts
  `Glyphux-<version>-x86_64.AppImage` and uploads it as
  **`glyphux-appimage-smoke`**.

> These CI packages are **smoke fixtures, not shippable products** (MAC-5):
> they pack placeholder `glyphuxd`/`glyphux` stub binaries and a synthetic
> icon, and exist only to prove the packaging pipeline end-to-end. Shipping
> requires real assets — the real `AppIcon.icns`
> (`macos/app/Contents/Resources/`) and `linux/desktop/glyphux.png` must be
> committed, the real release binaries supplied via `BUILD_DIR`, and the
> release pipeline must run the sign/notarize step with secrets. The build
> scripts fail closed without those assets, by design.

## Testing

The smoke tests (`tests/install-dryrun-smoke.ps1`, `tests/launcher-smoke.ps1`)
run in CI on both `windows-latest` and `ubuntu-latest` (pwsh is preinstalled
on both). Locally, a patched PowerShell is required (≥ 7.2.9 / ≥ 7.3.3) due
to the `Expand-Archive` zip-slip CVE; the installer mitigates it by only
extracting checksum-verified archives from the trusted release source.

## Security

See [SECURITY.md](SECURITY.md). In short: report issues privately; the
installer verifies artifact checksums before executing anything.
