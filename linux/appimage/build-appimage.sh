#!/usr/bin/env bash
# build-appimage.sh (Ticket T10e, linux/appimage; hardened per I8/S18) —
# assembles an AppImage from a release build dir.
#
# Usage:
#   BUILD_DIR=<dir with glyphuxd + glyphux binaries> ./appimage/build-appimage.sh [version]
#
# Version is SINGLE-SOURCED: arg $1, else env VERSION, else the repo VERSION
# file — fail-closed (bare semver only; nothing hardcoded). Creates the
# standard AppDir layout (launcher + glyphuxd + glyphux from BUILD_DIR,
# .desktop + icon), then runs appimagetool when present. If appimagetool is
# NOT installed the script stops with a clear message after assembling the
# AppDir — the AppDir itself is still inspectable.
#
# Hermetic override (for behavior tests / CI smoke builds):
#   GLYPHUX_ROOT  - alternate root (redirects dist/, VERSION read,
#                    linux/desktop/ assets)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${GLYPHUX_ROOT:-$(cd "$HERE/../.." && pwd)}"

# --- Version: single source, fail-closed (bare semver only). ---
VERSION="${1:-${VERSION:-}}"
if [ -z "$VERSION" ]; then
    VERSION="$(cat "$ROOT/VERSION" 2>/dev/null || true)"
fi
if [ -z "$VERSION" ] || ! printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "build-appimage: VERSION required (bare MAJOR.MINOR.PATCH semver, e.g. 0.2.0) — pass as \$1, set VERSION env, or ensure the repo VERSION file; got: '$VERSION'" >&2
    exit 1
fi

BUILD_DIR="${BUILD_DIR:-$ROOT/dist}"
APPDIR="$ROOT/dist/Glyphux.AppDir"
ICON_SOURCE="${ICON_SOURCE:-$ROOT/linux/desktop/glyphux.png}"

# --- Guards. ---
if [ ! -d "$BUILD_DIR" ]; then
    echo "build-appimage: BUILD_DIR $BUILD_DIR does not exist (pass a release build dir)" >&2
    exit 1
fi
if [ ! -x "$BUILD_DIR/glyphuxd" ] || [ ! -x "$BUILD_DIR/glyphux" ]; then
    echo "build-appimage: BUILD_DIR must contain executable glyphuxd and glyphux" >&2
    exit 1
fi
if [ ! -f "$ICON_SOURCE" ]; then
    echo "build-appimage: icon $ICON_SOURCE missing (drop a glyphux.png into linux/desktop/ — never fabricated in-repo)" >&2
    exit 1
fi

echo "==> Assembling AppDir in $APPDIR"
rm -rf "$APPDIR"
mkdir -p "$APPDIR/usr/bin" "$APPDIR/usr/share/applications" "$APPDIR/usr/share/icons/hicolor/256x256/apps"

cat > "$APPDIR/AppRun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
exec "$HERE/usr/bin/glyphuxd" "$@"
EOF
chmod +x "$APPDIR/AppRun"

cp "$BUILD_DIR/glyphuxd" "$APPDIR/usr/bin/glyphuxd"
cp "$BUILD_DIR/glyphux" "$APPDIR/usr/bin/glyphux"
chmod +x "$APPDIR/usr/bin/glyphuxd" "$APPDIR/usr/bin/glyphux"
cp "$ROOT/linux/desktop/glyphux.desktop" "$APPDIR/usr/share/applications/glyphux.desktop"
cp "$ICON_SOURCE" "$APPDIR/usr/share/icons/hicolor/256x256/apps/glyphux.png"

if command -v appimagetool >/dev/null 2>&1; then
    echo "==> appimagetool: building AppImage"
    appimagetool "$APPDIR" "$ROOT/dist/Glyphux-$VERSION-x86_64.AppImage"
    echo "==> Done: dist/Glyphux-$VERSION-x86_64.AppImage"
else
    echo "build-appimage: appimagetool not found — AppDir assembled at $APPDIR." >&2
    echo "Install appimagetool (https://github.com/AppImage/appimagetool) and re-run to produce the AppImage." >&2
    exit 1
fi