#!/bin/bash
# Builds Backdrop.app into ./build/ — uses only tools that ship with macOS.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Backdrop.app"
rm -rf "$APP"   # only ever removes this project's own previous build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web"

echo "Compiling…"
clang -O2 -fobjc-arc -fmodules -mmacosx-version-min=13.0 app/Backdrop.m \
  -o "$APP/Contents/MacOS/Backdrop" \
  -framework Cocoa -framework WebKit -framework ServiceManagement -framework Security -framework Carbon

cp app/Info.plist "$APP/Contents/Info.plist"
cp index.html calendar.css calendar.js "$APP/Contents/Resources/web/"

# "Ad-hoc" signature: lets macOS run it locally and allows "Open at login".
codesign --force --sign - "$APP" >/dev/null

echo "Built $APP"
echo "Start it with:  open \"$APP\""
