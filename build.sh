#!/bin/zsh
# Builds StorageBar+ into ~/Applications and (re)starts it.
set -e
cd "${0:A:h}"
# AppIcon.icns is a build artifact (not tracked): regenerate from assets/AppIcon.iconset if missing.
if [ ! -f AppIcon.icns ]; then ./assets/build_icns.sh; fi
APP="$HOME/Applications/StorageBar+.app"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 *.swift -o "$APP/Contents/MacOS/StorageBar" -framework AppKit
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp assets/MenuBarIcon/menubar_icon.png "$APP/Contents/Resources/MenuBarIcon.png"
cp assets/MenuBarIcon/menubar_icon@2x.png "$APP/Contents/Resources/MenuBarIcon@2x.png"
touch "$APP"   # make Finder/Spotlight pick up icon changes
codesign --force --sign - "$APP"
pkill -x StorageBar 2>/dev/null || true
open "$APP"
echo "Built and launched $APP"
