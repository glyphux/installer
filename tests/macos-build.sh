#!/usr/bin/env bash
# tests/macos-build.sh — behavior contract for S16 (macOS DMG packaging).
#
# Static assertions ALWAYS run (no macOS required). The hermetic full build
# (tiny .app -> UDZO .dmg in a temp dir, fully isolated via GLYPHUX_ROOT /
# APP_TEMPLATE overrides) runs ONLY when hdiutil is present, else it SKIPs
# cleanly. Pass --static to force static-only (lint-job CI uses this).
# Runs under bash; hermetic (temp dirs removed via EXIT trap).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/macos/dmg/build-dmg.sh"
PLIST="$ROOT/macos/app/Contents/Info.plist"
SRC="$(cat "$SCRIPT" 2>/dev/null || true)"
VERSION_FILE="$(tr -d '\r\n' < "$ROOT/VERSION" 2>/dev/null || true)"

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
if printf '%s' "$SRC" | grep -Fq 'echo 0.2.0'; then fail "build-dmg.sh has a hardcoded version fallback"; else ok "no hardcoded version fallback"; fi
if printf '%s' "$SRC" | grep -Fq 'VERSION required'; then ok "version-required message present"; else fail "no version-required message"; fi
if printf '%s' "$SRC" | grep -Fq '^[0-9]'; then ok "version validated with a bare-semver regex"; else fail "no version validation regex"; fi
if printf '%s' "$SRC" | grep -Fq 'GLYPHUX_ROOT'; then ok "ROOT overridable (hermetic builds)"; else fail "ROOT not overridable"; fi

echo "-- StaticS: artifact naming + version is derived from arg/env/VERSION"
# shellcheck disable=SC2016  # literal '$VERSION' is the grep pattern, not expansion
if printf '%s' "$SRC" | grep -Fq 'Glyphux-$VERSION.dmg'; then ok "produced dmg is Glyphux-<version>.dmg"; else fail "dmg name is not Glyphux-<version>.dmg"; fi

echo "-- StaticS: fail-fast guards"
if printf '%s' "$SRC" | grep -Fq 'command -v hdiutil'; then ok "hdiutil presence guard"; else fail "no hdiutil presence guard"; fi
if printf '%s' "$SRC" | grep -Fq 'BUILD_DIR must contain executable glyphuxd and glyphux'; then ok "release binaries guard"; else fail "no release-binaries guard"; fi
if printf '%s' "$SRC" | grep -Fq 'Info.plist missing in app template'; then ok "Info.plist guard"; else fail "no Info.plist guard"; fi

echo "-- StaticS: codesign is opt-in (never a hardcoded identity)"
# shellcheck disable=SC2016  # literal pattern
if printf '%s' "$SRC" | grep -Fq '${APPLE_CERT:-}'; then ok "codesign gated on APPLE_CERT (opt-in)"; else fail "codesign not gated on APPLE_CERT"; fi
if printf '%s' "$SRC" | grep -Fq -- '--options runtime'; then ok "codesign uses hardened-runtime options"; else fail "no --options runtime on codesign"; fi

echo "-- StaticS: Info.plist version == repo VERSION (single source)"
if [ -n "$VERSION_FILE" ]; then
    if grep -A1 '<key>CFBundleShortVersionString</key>' "$PLIST" | grep -Fq "<string>$VERSION_FILE</string>"; then ok "CFBundleShortVersionString == VERSION"; else fail "CFBundleShortVersionString != VERSION ($VERSION_FILE)"; fi
    if grep -A1 '<key>CFBundleVersion</key>' "$PLIST" | grep -Fq "<string>$VERSION_FILE</string>"; then ok "CFBundleVersion == VERSION"; else fail "CFBundleVersion != VERSION ($VERSION_FILE)"; fi
else
    fail "repo VERSION file missing"
fi

echo "-- StaticS: aura close, bash -n"
if bash -n "$SCRIPT"; then ok "bash -n clean"; else fail "bash -n fails on $SCRIPT"; fi

echo "-- Hermetic: fail closed on a missing/invalid version (no VERSION file)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/root"
rc=0
err="$(GLYPHUX_ROOT="$work/root" BUILD_DIR="$work/root/build" APP_TEMPLATE="$work/root/template" bash "$SCRIPT" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ]; then
    if printf '%s' "$err" | grep -Fq 'VERSION required'; then ok "missing VERSION fails closed with clear message"; else fail "missing VERSION did not produce the expected message: $err"; fi
else
    fail "missing VERSION unexpectedly succeeded (rc=0)"
fi

echo "-- Conditional (macOS only): build a tiny .app + UDZO dmg in a temp dir"
if [ "$STATIC_ONLY" = true ]; then
    echo "SKIP: --static passed (lint job) — no hermetic dmg build"
elif command -v hdiutil >/dev/null 2>&1; then
    mkdir -p "$work/root/build" \
             "$work/root/template/Contents/MacOS" \
             "$work/root/template/Contents/Resources"
    printf '0.2.0\n' > "$work/root/VERSION"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$work/root/build/glyphuxd"; chmod +x "$work/root/build/glyphuxd"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$work/root/build/glyphux";  chmod +x "$work/root/build/glyphux"
    cat > "$work/root/template/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>launcher</string>
<key>CFBundleIdentifier</key><string>org.glyphux.Glyphux</string>
<key>CFBundleName</key><string>Glyphux</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2.0</string>
<key>CFBundleVersion</key><string>0.2.0</string>
</dict></plist>
EOF
    # shellcheck disable=SC2016  # intentional literal script text
    printf '#!/usr/bin/env bash\nexec "$(dirname "$0")/glyphuxd" "$@"\n' > "$work/root/template/Contents/MacOS/launcher"; chmod +x "$work/root/template/Contents/MacOS/launcher"
    # Hermetic icon: any bytes suffice for the build (Finder validates the
    # icns at runtime, not build time). Never committed to the repo.
    printf 'x' > "$work/root/template/Contents/Resources/AppIcon.icns"
    out="$(GLYPHUX_ROOT="$work/root" BUILD_DIR="$work/root/build" APP_TEMPLATE="$work/root/template" bash "$SCRIPT" 2>&1)" \
        || { echo "FAIL: hermetic dmg build failed: $out"; failures=$((failures + 1)); }
    if [ -f "$work/root/dist/Glyphux-0.2.0.dmg" ]; then
        ok "Glyphux-0.2.0.dmg produced"
        mkdir -p "$ROOT/build/packaging"
        cp "$work/root/dist/Glyphux-0.2.0.dmg" "$ROOT/build/packaging/Glyphux-0.2.0.dmg"
        ok "artifact staged at build/packaging/Glyphux-0.2.0.dmg (CI upload)"
        if hdiutil imageinfo "$work/root/dist/Glyphux-0.2.0.dmg" 2>/dev/null | grep -qi 'UDZO'; then
            ok "dmg is UDZO format (hdiutil imageinfo)"
        else
            fail "dmg is not UDZO (hdiutil imageinfo)"
        fi
    else
        echo "  build output: $out"
        fail "Glyphux-0.2.0.dmg not produced"
    fi
else
    echo "SKIP: hdiutil not found — conditional dmg build skipped (CI macos-latest runs it)"
fi

if [ "$failures" -gt 0 ]; then
    echo "macos-build: $failures assertion(s) FAILED"
    exit 1
fi
echo "macos-build: ALL PASS"
exit 0