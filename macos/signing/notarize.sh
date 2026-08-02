#!/usr/bin/env bash
# notarize.sh (Ticket T10e, macos/signing) — scaffold for codesign +
# notarytool submission of the assembled app/dmg.
#
# GUARDED: signing/notarization requires Apple credentials, which are NEVER
# stored in this repo. When APPLE_CERT and APPLE_NOTARY are absent the
# script exits with a clear message instead of guessing. When present, it
# runs the documented Apple flow (developer ID application codesign, then
# notarytool submit + staple). Secrets arrive ONLY via environment.
#
# Required env (no defaults, no repo copies):
#   APPLE_CERT        - "Developer ID Application: <Team Name> (<Team ID>)"
#   APPLE_NOTARY      - "apple-id:password:team-id" (notarytool credential)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

APP="${APP:-$ROOT/dist/Glyphux.app}"
DMG="${DMG:-$ROOT/dist/Glyphux.dmg}"

if [ -z "${APPLE_CERT:-}" ] || [ -z "${APPLE_NOTARY:-}" ]; then
    echo "notarize: APPLE_CERT and APPLE_NOTARY are both required (set them in the environment; secrets never live in this repo)." >&2
    echo "  APPLE_CERT   = the 'Developer ID Application' identity" >&2
    echo "  APPLE_NOTARY = notarytool credential 'apple-id:password:team-id'" >&2
    exit 1
fi

echo "==> codesign (deep, hardened runtime) $APP"
codesign --force --deep --options runtime --sign "$APPLE_CERT" "$APP"
echo "==> codesign verification"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> notarytool submit $DMG"
# One auth path only: the env-supplied credential (APPLE_NOTARY). The
# --keychain-profile variant was dropped — passing it together with
# --credential is contradictory and guaranteed to fail.
xcrun notarytool submit "$DMG" --wait --credential "$APPLE_NOTARY"

echo "==> staple $DMG"
xcrun stapler staple "$DMG"
echo "==> Done: $DMG notarized and stapled"
