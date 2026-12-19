#!/bin/bash
# Builds release artifacts for StorageBar+: dist/StorageBarPlus-<version>-arm64.zip and .dmg
# Usage: ./scripts/package.sh [path/to/StorageBar+.app] [version]
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="StorageBar+"
APP_PATH="${1:-$HOME/Applications/${APP_NAME}.app}"
VERSION="${2:-dev}"
DIST_DIR="dist"

if [ ! -d "$APP_PATH" ]; then
  echo "App bundle not found: $APP_PATH" >&2
  exit 1
fi

mkdir -p "$DIST_DIR"

ZIP_OUT="$DIST_DIR/StorageBarPlus-${VERSION}-arm64.zip"
DMG_OUT="$DIST_DIR/StorageBarPlus-${VERSION}-arm64.dmg"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

# 1. Zip (keeps symlinks and bundle metadata intact)
rm -f "$ZIP_OUT"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_OUT"

# 2. DMG with an /Applications symlink for drag-to-install
cp -R "$APP_PATH" "$STAGE_DIR/"
ln -s /Applications "$STAGE_DIR/Applications"
rm -f "$DMG_OUT"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG_OUT"

echo "Packaged:"
echo "  $ZIP_OUT"
echo "  $DMG_OUT"

# 3. SHA256SUMS.txt (basenames so `shasum -a 256 -c` works right after download)
SUM_OUT="$DIST_DIR/SHA256SUMS.txt"
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$ZIP_OUT")" "$(basename "$DMG_OUT")") > "$SUM_OUT"
echo "  $SUM_OUT"
