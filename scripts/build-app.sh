#!/bin/bash
# Build Sidamo.app and install it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."

APP=Sidamo
BUNDLE="build/$APP.app"

swift build -c release

rm -rf build
mkdir -p "$BUNDLE/Contents/MacOS"
cp ".build/release/$APP" "$BUNDLE/Contents/MacOS/$APP"
cp Info.plist "$BUNDLE/Contents/"
codesign --force --sign - "$BUNDLE"

# Replace any running install.
pkill -x "$APP" 2>/dev/null || true
mkdir -p ~/Applications
rm -rf ~/Applications/"$APP".app
cp -R "$BUNDLE" ~/Applications/

echo "Installed ~/Applications/$APP.app"
echo "Launch it:  open ~/Applications/$APP.app"
