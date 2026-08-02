# Security

## Reporting a vulnerability

Do **not** open a public issue for security problems. Report privately to
the maintainers via GitHub's private vulnerability reporting on this
repository, or by direct contact with the glyphux maintainers.

Please include:

- the affected component (installer script, launcher, artifact resolution),
- a description of the issue and the impact,
- steps to reproduce,
- (if known) a suggested fix.

## Installer security posture

- **Released artifacts only**: this repo never installs from source or
  from core internals — only GitHub Releases of `glyphux/glyphux`.
- **Checksum verification**: every downloaded archive is verified against
  the release's `SHA256SUMS` before extraction or execution. The
  SHA256SUMS file itself is fetched over HTTPS from the release.
- **No admin, no service**: the Windows installer is single-user and never
  escalates privileges or registers services (locked decision).
- **No secrets**: the installer stores no credentials and requests no
  scopes.
