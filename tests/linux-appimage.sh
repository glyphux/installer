#!/usr/bin/env bash
# tests/linux-appimage.sh — behavior contract for S18 (Linux AppImage
# packaging). Static assertions ALWAYS run (no tooling needed). The hermetic
# full build (AppDir -> .AppImage in a temp dir via GLYPHUX_ROOT) runs ONLY
# when appimagetool is present, else SKIPs cleanly. Pass --static to force
# static-only (lint-job CI).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/linux/appimage/build-appimage.sh"
DESKTOP="$ROOT/linux/desktop/glyphux.desktop"
SRC="$(cat "$SCRIPT" 2>/dev/null || true)"

failures=0
STATIC_ONLY=false
[ "${1:-}" = "--static" ] && STATIC_ONLY=true

fail() { echo "FAIL: $1"; failures=$((failures + 1)); }
ok() { echo "ok: $1"; }

if [ -z "$SRC" ]; then
    fail "cannot read $SCRIPT"
else
    ok "read $SCRIPT"
fi

echo "-- Static: version is fail-closed and single-sourced (never a hardcoded fallback)"
if printf '%s' "$SRC" | grep -Fq 'echo 0.2.0'; then fail "build-appimage.sh has a hardcoded version fallback"; else ok "no hardcoded version fallback"; fi
if printf '%s' "$SRC" | grep -Fq 'VERSION required'; then ok "version-required message present"; else fail "no version-required message"; fi
if printf '%s' "$SRC" | grep -Fq '^[0-9]'; then ok "version validated with a bare-semver regex"; else fail "no version validation regex"; fi
if printf '%s' "$SRC" | grep -Fq 'GLYPHUX_ROOT'; then ok "ROOT overridable (hermetic builds)"; else fail "ROOT not overridable"; fi

echo "-- Static: artifact naming"
# shellcheck disable=SC2016  # literal '$VERSION' is the grep pattern, not expansion
if printf '%s' "$SRC" | grep -Fq 'Glyphux-$VERSION-x86_64.AppImage'; then ok "produced AppImage is Glyphux-<version>-x86_64.AppImage"; else fail "AppImage name is not Glyphux-<version>-x86_64.AppImage"; fi

echo "-- Static: AppDir assembly"
if printf '%s' "$SRC" | grep -Fq 'APPDIR/AppRun'; then ok "AppRun generated in AppDir"; else fail "no AppRun generation"; fi
if printf '%s' "$SRC" | grep -Fq 'APPDIR/usr/bin/glyphuxd'; then ok "glyphuxd copied to usr/bin"; else fail "no glyphuxd copy into usr/bin"; fi
if [ -f "$DESKTOP" ] && grep -Fq 'Exec=glyphuxd' "$DESKTOP"; then ok ".desktop references glyphuxd (Exec=glyphuxd)"; else fail ".desktop does not reference glyphuxd"; fi
if printf '%s' "$SRC" | grep -Fq 'BUILD_DIR must contain executable glyphuxd and glyphux'; then ok "release binaries guard"; else fail "no release-binaries guard"; fi

echo "-- Static: icon handling fails closed unless provided"
if printf '%s' "$SRC" | grep -Fq 'icon'; then ok "icon guard present"; else fail "no icon guard"; fi

echo "-- Static: appimagetool-absent path fails closed with a clear message"
if printf '%s' "$SRC" | grep -Fq 'appimagetool not found'; then ok "appimagetool-not-found message"; else fail "no appimagetool-not-found message"; fi
if printf '%s' "$SRC" | grep -Fq 'exit 1'; then ok "non-zero exit on missing appimagetool"; else fail "no exit 1 path"; fi

echo "-- Static: bash -n"
if bash -n "$SCRIPT"; then ok "bash -n clean"; else fail "bash -n fails on $SCRIPT"; fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "-- Hermetic: fails closed on a missing version (no VERSION file)"
mkdir -p "$work/root"
rc=0
err="$(GLYPHUX_ROOT="$work/root" BUILD_DIR="$work/root/build" ICON_SOURCE="$work/root/icon.png" bash "$SCRIPT" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ]; then
    if printf '%s' "$err" | grep -Fq 'VERSION required'; then ok "missing VERSION fails closed with clear message"; else fail "missing VERSION message wrong: $err"; fi
else
    fail "missing VERSION unexpectedly succeeded (rc=0)"
fi

echo "-- Hermetic: icon-missing fails closed (clear message, non-zero)"
printf '0.2.0\n' > "$work/root/VERSION"
mkdir -p "$work/root/build" "$work/root/linux/desktop"
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/root/build/glyphuxd"; chmod +x "$work/root/build/glyphuxd"
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/root/build/glyphux";  chmod +x "$work/root/build/glyphux"
cp "$DESKTOP" "$work/root/linux/desktop/glyphux.desktop"
rc=0
err="$(GLYPHUX_ROOT="$work/root" BUILD_DIR="$work/root/build" bash "$SCRIPT" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ]; then
    if printf '%s' "$err" | grep -Fq 'missing'; then ok "icon-missing fails closed with clear message"; else fail "icon-missing message wrong: $err"; fi
else
    fail "icon-missing unexpectedly succeeded (rc=0)"
fi

echo "-- Conditional (appimagetool present): hermetic AppDir -> AppImage build"
if [ "$STATIC_ONLY" = true ]; then
    echo "SKIP: --static passed (lint job) — no hermetic AppImage build"
elif command -v appimagetool >/dev/null 2>&1; then
    mkdir -p "$work/root/linux/desktop"
    printf 'PNG' > "$work/root/linux/desktop/glyphux.png"
    out="$(GLYPHUX_ROOT="$work/root" BUILD_DIR="$work/root/build" bash "$SCRIPT" 2>&1)" \
        || { echo "FAIL: hermetic AppImage build failed: $out"; failures=$((failures + 1)); }
    if [ -f "$work/root/dist/Glyphux-0.2.0-x86_64.AppImage" ]; then
        ok "Glyphux-0.2.0-x86_64.AppImage produced"
        mkdir -p "$ROOT/build/packaging"
        cp "$work/root/dist/Glyphux-0.2.0-x86_64.AppImage" "$ROOT/build/packaging/Glyphux-0.2.0-x86_64.AppImage"
        ok "artifact staged at build/packaging/Glyphux-0.2.0-x86_64.AppImage (CI upload)"
    else
        echo "  build output: $out"
        fail "Glyphux-0.2.0-x86_64.AppImage not produced"
    fi
else
    echo "SKIP: appimagetool not found — conditional AppImage build skipped (CI ubuntu-latest runs it)"
fi

if [ "$failures" -gt 0 ]; then
    echo "linux-appimage: $failures assertion(s) FAILED"
    exit 1
fi
echo "linux-appimage: ALL PASS"
exit 0