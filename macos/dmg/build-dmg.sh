#!/usr/bin/env bash
# build-dmg.sh (Ticket T10e, macos/dmg; hardened per I7/S16) — assembles
# Glyphux.app from a release build dir and wraps it in a clean .dmg.
#
# Usage:
#   BUILD_DIR=<dir with glyphuxd + glyphux binaries> ./dmg/build-dmg.sh [version]
#
# Version is SINGLE-SOURCED: arg $1, else env VERSION, else the repo VERSION
# file — and it fails closed (bare semver only; nothing hardcoded, so a
# stale version can never be packaged silently). BUILD_DIR is the release
# build dir (the same binaries the artifact contract ships). The .app is
# assembled fresh (never mutated in place) into dist/, then hdiutil creates
# the dmg. codesign runs ONLY when an identity is provided via APPLE_CERT
# (opt-in, never hardcoded). Deterministic-ish: fixed layout, no hidden
# Finder junk; the volume name embeds the version.
#
# Hermetic overrides (for behavior tests / CI smoke builds):
#   GLYPHUX_ROOT  - alternate root (redirects dist/, VERSION read)
#   APP_TEMPLATE  - alternate .app template (default: ../app next to this)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${GLYPHUX_ROOT:-$(cd "$HERE/../.." && pwd)}"

# --- Version: single source, fail-closed (bare semver only). ---
VERSION="${1:-${VERSION:-}}"
if [ -z "$VERSION" ]; then
    VERSION="$(cat "$ROOT/VERSION" 2>/dev/null || true)"
fi
if [ -z "$VERSION" ] || ! printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "build-dmg: VERSION required (bare MAJOR.MINOR.PATCH semver, e.g. 0.2.0) — pass as \$1, set VERSION env, or ensure the repo VERSION file; got: '$VERSION'" >&2
    exit 1
fi

BUILD_DIR="${BUILD_DIR:-$ROOT/dist}"
APP_TEMPLATE="${APP_TEMPLATE:-$HERE/../app}"
APP="$ROOT/dist/Glyphux.app"
DMG="$ROOT/dist/Glyphux-$VERSION.dmg"
VOLUME="Glyphux $VERSION"

# --- Guards: fail with clear messages instead of half-built bundles. ---
if [ ! -d "$BUILD_DIR" ]; then
    echo "build-dmg: BUILD_DIR $BUILD_DIR does not exist (pass a release build dir)" >&2
    exit 1
fi
if [ ! -x "$BUILD_DIR/glyphuxd" ] || [ ! -x "$BUILD_DIR/glyphux" ]; then
    echo "build-dmg: BUILD_DIR must contain executable glyphuxd and glyphux" >&2
    exit 1
fi
if [ ! -f "$APP_TEMPLATE/Contents/Info.plist" ]; then
    echo "build-dmg: Info.plist missing in app template ($APP_TEMPLATE)" >&2
    exit 1
fi
if [ ! -f "$APP_TEMPLATE/Contents/Resources/AppIcon.icns" ]; then
    echo "build-dmg: AppIcon.icns missing — drop the icon asset into macos/app/Contents/Resources/ first (never fabricated in-repo)" >&2
    exit 1
fi
if ! command -v hdiutil >/dev/null 2>&1; then
    echo "build-dmg: hdiutil not found — dmg creation requires macOS" >&2
    exit 1
fi

echo "==> Assembling Glyphux.app in $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp -R "$APP_TEMPLATE/Contents/Info.plist" "$APP/Contents/Info.plist"
# MAC-1: the version is single-sourced — the committed plist carries the
# @VERSION@ placeholder; substitute the resolved version at build time so no
# real version is ever hardcoded in the repo and the artifact always derives
# from the repo VERSION file.
sed -i.sav -e "s|@VERSION@|$VERSION|g" "$APP/Contents/Info.plist"
rm -f "$APP/Contents/Info.plist.sav"
if grep -Fq '@VERSION@' "$APP/Contents/Info.plist"; then
    echo "build-dmg: plist version placeholder was not substituted (template plist must contain @VERSION@)" >&2
    exit 1
fi
cp -R "$APP_TEMPLATE/Contents/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp -R "$APP_TEMPLATE/Contents/MacOS/launcher" "$APP/Contents/MacOS/launcher"
chmod +x "$APP/Contents/MacOS/launcher"
# The release binaries fill the launcher's slots.
cp "$BUILD_DIR/glyphuxd" "$APP/Contents/MacOS/glyphuxd"
cp "$BUILD_DIR/glyphux" "$APP/Contents/MacOS/glyphux"
chmod +x "$APP/Contents/MacOS/glyphuxd" "$APP/Contents/MacOS/glyphux"

# codesign is OPT-IN: only when an identity is supplied via APPLE_CERT
# (release pipeline secret; never hardcoded). The plain build is unsigned.
if [ -n "${APPLE_CERT:-}" ]; then
    if ! command -v codesign >/dev/null 2>&1; then
        echo "build-dmg: codesign requested (APPLE_CERT set) but codesign not found" >&2
        exit 1
    fi
    echo "==> codesign (hardened runtime) $APP (APPLE_CERT provided)"
    codesign --force --options runtime --sign "$APPLE_CERT" "$APP"
else
    echo "==> skipping codesign (no APPLE_CERT identity provided; signing is opt-in)"
fi

echo "==> Creating $DMG"
rm -f "$DMG"
hdiutil create -volname "$VOLUME" -srcfolder "$APP" -ov -format UDZO "$DMG"
echo "==> Done: $DMG"
