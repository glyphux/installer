#!/usr/bin/env bash
# notarize.sh (Ticket T10e, macos/signing; hardened per I7/S17) — codesign +
# notarytool submission of the assembled app/dmg.
#
# GUARDED: signing/notarization requires Apple credentials, which are NEVER
# stored in this repo and NEVER passed on argv. The credential is provided
# via ONE of two argv-safe sources:
#   1. APPLE_NOTARY_PROFILE  -> --keychain-profile NAME (credentials already
#      stored in the login keychain; the profile name is not a secret).
#   2. APPLE_ID + APPLE_PASSWORD + APPLE_TEAM_ID environment variables —
#      notarytool's native env-credential auth; notarytool reads them from
#      the environment itself, so the password never appears on argv.
# There is deliberately NO argv-inline credential form: passing
# apple-id:password:team-id inline puts the secret on the command line
# (visible to ps).
# The script fails closed (exit 1, clear message) when no auth source and
# the required environment are present.
#
# Required env (no defaults, no repo copies):
#   APPLE_CERT        - "Developer ID Application: <Team Name> (<Team ID>)"
# One of:
#   APPLE_NOTARY_PROFILE         - keychain profile name
#   APPLE_ID + APPLE_PASSWORD + APPLE_TEAM_ID  - env credentials
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

APP="${APP:-$ROOT/dist/Glyphux.app}"
DMG="${DMG:-$ROOT/dist/Glyphux.dmg}"

if [ -z "${APPLE_CERT:-}" ]; then
    echo "notarize: APPLE_CERT required (the 'Developer ID Application' identity; secrets never live in this repo)." >&2
    exit 1
fi

# Notary auth source — argv-safe only. Prefer the keychain profile; fall
# back to notarytool's env-credential auth. The inline credential form is
# never used: no secret travels on the command line.
if [ -n "${APPLE_NOTARY_PROFILE:-}" ]; then
    NOTARY_AUTH=(--keychain-profile "$APPLE_NOTARY_PROFILE")
elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_PASSWORD:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ]; then
    # notarytool reads APPLE_ID / APPLE_PASSWORD / APPLE_TEAM_ID from the
    # environment itself — no secret is placed on the command line.
    NOTARY_AUTH=()
else
    echo "notarize: no notary auth source. Set APPLE_NOTARY_PROFILE (keychain profile name) OR APPLE_ID + APPLE_PASSWORD + APPLE_TEAM_ID env. Secrets are NEVER passed on argv." >&2
    exit 1
fi

echo "==> codesign (deep, hardened runtime) $APP"
codesign --force --deep --options runtime --sign "$APPLE_CERT" "$APP"
echo "==> codesign verification"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> notarytool submit $DMG"
# MAC-2: macOS ships stock bash 3.2, where "${arr[@]}" on an EMPTY array
# errors under `set -u` (pre-bash-4.4). The "${arr[@]+...}" idiom expands
# to the elements only when the array is non-empty — safe on 3.2 — while
# still quoting each element (profile names may contain spaces).
xcrun notarytool submit "$DMG" --wait "${NOTARY_AUTH[@]+${NOTARY_AUTH[@]}}"

echo "==> staple $DMG"
xcrun stapler staple "$DMG"
echo "==> Done: $DMG notarized and stapled"
