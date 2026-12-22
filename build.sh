#!/bin/sh
set -e
SRC="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Applications/GPUSwitch.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework Cocoa -framework IOKit -o "$APP/Contents/MacOS/GPUSwitch" "$SRC/main.m"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
[ -f "$SRC/AppIcon.icns" ] && cp "$SRC/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$SRC/logos/intel.svg" "$SRC/logos/amd.svg" "$APP/Contents/Resources/"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "Собрано: $APP"
