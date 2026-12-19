#!/bin/bash
# Rebuild AppIcon.icns (repo root) from assets/AppIcon.iconset.
# Usage: ./assets/build_icns.sh   (run from anywhere; uses the repo root as output)
set -e
cd "$(dirname "$0")/.."
iconutil -c icns assets/AppIcon.iconset -o AppIcon.icns
echo "Created $(pwd)/AppIcon.icns"
echo "build.sh copies it into ~/Applications/StorageBar+.app/Contents/Resources/AppIcon.icns"
