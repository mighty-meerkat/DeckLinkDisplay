#!/bin/sh
# Builds a Release copy of DeckLink Display and installs it in /Applications,
# replacing any older copy. Run after each update:  ./release.sh
set -e
cd "$(dirname "$0")"

APP_NAME="DeckLinkDisplay"
BUILT="build/Release/$APP_NAME.app"
INSTALLED="/Applications/$APP_NAME.app"

./regen.sh

echo "Building Release…"
# Always build from scratch: ./regen.sh rewrites the entitlements file, and Xcode
# refuses to reuse an earlier build when that file has a newer timestamp.
rm -rf build
xcodebuild -project "$APP_NAME.xcodeproj" -target "$APP_NAME" -configuration Release \
  SYMROOT="$PWD/build" -allowProvisioningUpdates -quiet build

if [ ! -d "$BUILT" ]; then
  echo "Build finished but $BUILT wasn't found."
  exit 1
fi

if pgrep -x "$APP_NAME" >/dev/null; then
  echo "Quitting the running copy (outputs stop for a moment)…"
  pkill -TERM -x "$APP_NAME" || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x "$APP_NAME" >/dev/null || break
    sleep 0.5
  done
  pkill -KILL -x "$APP_NAME" 2>/dev/null || true
fi

echo "Installing to /Applications…"
rm -rf "$INSTALLED"
ditto "$BUILT" "$INSTALLED"

VERSION=$(defaults read "$INSTALLED/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo "?")
BUILD=$(defaults read "$INSTALLED/Contents/Info" CFBundleVersion 2>/dev/null || echo "?")
echo "Installed DeckLink Display $VERSION ($BUILD). Launching…"
open "$INSTALLED"
