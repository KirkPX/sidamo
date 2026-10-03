#!/bin/bash
# Build a distributable Sidamo.app for a GitHub release.
#
# Ad-hoc signed only (no Developer ID, no notarization) — that's the most a
# personal project can do without paying Apple. Ad-hoc signing is required on
# Apple Silicon just to let the binary launch at all; it does nothing to
# satisfy Gatekeeper. Anyone who downloads the zip will see the "cannot
# verify developer" prompt on first launch and needs to approve it manually
# — see "Installing from a GitHub release" in README.md.
#
# Does NOT touch ~/Applications or kill a running copy, unlike build-app.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

APP=Sidamo
BUNDLE="build/$APP.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
ZIP="build/$APP-$VERSION.zip"

swift build -c release

rm -rf build
mkdir -p "$BUNDLE/Contents/MacOS"
cp ".build/release/$APP" "$BUNDLE/Contents/MacOS/$APP"
cp Info.plist "$BUNDLE/Contents/"
# The release workflow sets these, so each published build carries its own number and
# Claudio can tell a newer release from the one a Mac already has. Stamped before signing:
# the signature covers Info.plist.
if [[ -n "${SIDAMO_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $SIDAMO_VERSION" "$BUNDLE/Contents/Info.plist"
  VERSION="$SIDAMO_VERSION"
  ZIP="build/$APP-$VERSION.zip"
fi
if [[ -n "${SIDAMO_BUILD:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $SIDAMO_BUILD" "$BUNDLE/Contents/Info.plist"
fi
codesign --force --sign - "$BUNDLE"

# ditto, not zip/Finder-compress: it's the form Apple's own notarization
# tooling expects, and it preserves the code signature and resource forks
# that a plain `zip` can mangle.
rm -f "$ZIP"
ditto -c -k --keepParent "$BUNDLE" "$ZIP"

echo "Built $ZIP"
echo "Attach it to a GitHub release. Recipients: see \"Installing from a"
echo "GitHub release\" in README.md for the Gatekeeper approval step."
