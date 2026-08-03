#!/usr/bin/env bash
# tests/macos-notarize.sh — behavior contract for S17 (Red-Team A7):
# notarize.sh must NEVER pass the Apple notary credential on argv, must
# prefer keychain-profile / env-credential auth, and must fail closed when
# the required environment is absent. Static assertions + one hermetic
# fail-closed execution (no macOS tooling needed; no secrets anywhere).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/macos/signing/notarize.sh"
SRC="$(cat "$SCRIPT" 2>/dev/null || true)"

failures=0
fail() { echo "FAIL: $1"; failures=$((failures + 1)); }
ok() { echo "ok: $1"; }

if [ -z "$SRC" ]; then
    fail "cannot read $SCRIPT"
else
    ok "read $SCRIPT"
fi

echo "-- Static: no credential ever travels on argv"
if printf '%s' "$SRC" | grep -Fq -- '--credential'; then fail "script still uses --credential (secret on argv)"; else ok "no --credential inline anywhere"; fi

echo "-- Static: an argv-safe auth source is offered (keychain profile or env credentials)"
if printf '%s' "$SRC" | grep -Fq 'APPLE_NOTARY_PROFILE'; then ok "keychain-profile auth supported (APPLE_NOTARY_PROFILE)"; else fail "no APPLE_NOTARY_PROFILE path"; fi
if printf '%s' "$SRC" | grep -Fq 'APPLE_ID'; then ok "env-credential auth supported (APPLE_ID)"; else fail "no APPLE_ID env path"; fi
if printf '%s' "$SRC" | grep -Fq 'APPLE_PASSWORD'; then ok "env-credential auth supported (APPLE_PASSWORD)"; else fail "no APPLE_PASSWORD env path"; fi
if printf '%s' "$SRC" | grep -Fq -- '--keychain-profile'; then ok "uses --keychain-profile when APPLE_NOTARY_PROFILE set"; else fail "no --keychain-profile usage"; fi

echo "-- Static: the secret value is never echoed"
# shellcheck disable=SC2016  # literal regex
if printf '%s' "$SRC" | grep -E 'echo .*(\$APPLE_(PASSWORD|NOTARY)|password)'; then fail "script echoes the credential value"; else ok "no echo of credential values"; fi

echo "-- Static: codesign identity remains required and fail-closed"
if printf '%s' "$SRC" | grep -Fq 'APPLE_CERT required'; then ok "APPLE_CERT required message"; else fail "no APPLE_CERT required message"; fi

echo "-- Hermetic: fails closed when no notary auth source is present"
rc=0
err="$(env -i PATH="$PATH" HOME="$HOME" bash "$SCRIPT" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ]; then
    if printf '%s' "$err" | grep -Fq 'APPLE_CERT required'; then ok "fails closed on missing APPLE_CERT"; else fail "unexpected message: $err"; fi
else
    fail "script succeeded with no credentials (must fail closed)"
fi

if [ "$failures" -gt 0 ]; then
    echo "macos-notarize: $failures assertion(s) FAILED"
    exit 1
fi
echo "macos-notarize: ALL PASS"
exit 0