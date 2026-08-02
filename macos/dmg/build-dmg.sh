#!/usr/bin/env bash
# build-dmg.sh (Ticket T10e, macos/dmg) — assembles Glyphux.app from a
# release build dir and wraps it in a clean .dmg.
#
# Usage:
#   BUILD_DIR=<dir with glyphuxd + glyphux binaries> ./dmg/build-dmg.sh [version]
#
# BUILD_DIR is the release build dir (the same binaries the artifact
# contract ships); VERSION defaults to the repo VERSION file. The .app is
# assembled fresh (never mutated in place) into dist/, then hdiutil creates
# the dmg. Deterministic-ish: fixed layout, no hidden Finder junk; the
# volume name embeds the version.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

VERSION="${1:-$(cat "$ROOT/VERSION" 2>/dev/null || echo 0.2.0)}"
BUILD_DIR="${BUILD_DIR:-$ROOT/dist}"
APP_TEMPLATE="$HERE/../app"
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
if [ ! -f "$APP_TEMPLATE/Contents/Resources/AppIcon.icns" ]; then
    echo "build-dmg: AppIcon.icns missing — drop the icon asset into macos/app/Contents/Resources/ first (never fabricated in-repo)" >&2
    exit 1
fi

echo "==> Assembling Glyphux.app in $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp -R "$APP_TEMPLATE/Contents/Info.plist" "$APP/Contents/Info.plist"
cp -R "$APP_TEMPLATE/Contents/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp -R "$HERE/../app/Contents/MacOS/launcher" "$APP/Contents/MacOS/launcher"
chmod +x "$APP/Contents/MacOS/launcher"
# The release binaries fill the launcher's slots.
cp "$BUILD_DIR/glyphuxd" "$APP/Contents/MacOS/glyphuxd"
cp "$BUILD_DIR/glyphux" "$APP/Contents/MacOS/glyphux"
chmod +x "$APP/Contents/MacOS/glyphuxd" "$APP/Contents/MacOS/glyphux"

echo "==> Creating $DMG"
rm -f "$DMG"
hdiutil create -volname "$VOLUME" -srcfolder "$APP" -ov -format UDZO "$DMG"
echo "==> Done: $DMG"
