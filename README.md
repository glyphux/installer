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
  admin, no service (locked decision).
- `launcher/` — Option C (no UI): locate the daemon, start it, poll its
  HTTP health endpoint, open the browser.
- `tests/` — behavior-first smoke tests (run with `pwsh`).

## Testing

The smoke tests (`tests/install-dryrun-smoke.ps1`, `tests/launcher-smoke.ps1`)
run in CI on both `windows-latest` and `ubuntu-latest` (pwsh is preinstalled
on both). Locally, a patched PowerShell is required (≥ 7.2.9 / ≥ 7.3.3) due
to the `Expand-Archive` zip-slip CVE; the installer mitigates it by only
extracting checksum-verified archives from the trusted release source.

## Security

See [SECURITY.md](SECURITY.md). In short: report issues privately; the
installer verifies artifact checksums before executing anything.
