# Release signing key pinning

`windows/install.ps1` verifies `release-manifest.json.sig` (a detached
ASCII-armored GPG signature of `release-manifest.json`, produced by the core
repo's `glyphux-release -sign` / the release workflow) against a pinned
public key **before** trusting `SHA256SUMS`.

## Where the key lives

Drop the release public key here as:

```
keys/release-pubkey.asc
```

This repo deliberately ships **no** key file. Consequences (all
behavior-tested in `tests/install-release-integrity.ps1`):

| State                                         | Policy                                        |
| --------------------------------------------- | --------------------------------------------- |
| no key, no `.sig`                             | dev mode — verification skipped, the manifest is still cross-checked against `SHA256SUMS` |
| no key, `.sig` present                        | **refused** — never trust a signature we cannot verify |
| key present, `.sig` present                   | always verified (default)                     |
| key present, no `.sig`, channel `dev`         | permitted (documented dev policy)             |
| key present, no `.sig`, channel `stable`/`beta` | **refused** — unsigned release not permitted |
| `-RequireSignature` + no `.sig` / no key      | **refused** — fail closed                     |

## How to pin the real key at release time

The core release signing key (`GLYPHUX_RELEASE_GPG_KEY`) is exported and
committed here, e.g.:

```sh
gpg --armor --export 0xGLYPHUX-RELEASE-KEY > keys/release-pubkey.asc
git add keys/release-pubkey.asc
```

The harness (`tests/_install-harness.ps1`) never needs the real key: the
signature verifier is abstracted for behavior tests, and
`tests/install-signed-fixture.ps1` exercises the **real** `gpg` round-trip
with a throwaway keypair when `gpg` is installed (SKIPs cleanly otherwise).

## Hermetic note

Verification runs in a throwaway keyring (`glyphux-gpg-<pid>` under the
system temp dir) holding only the pinned key — the installer never touches
the caller's `~/.gnupg` — and the keyring is removed in a `finally` block.
