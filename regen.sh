#!/bin/sh
# Regenerates DeckLinkDisplay.xcodeproj from project.yml, keeping your signing team.
# Run this whenever files are added or removed:  ./regen.sh
set -e
cd "$(dirname "$0")"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "xcodegen not found. Install it with: brew install xcodegen"
  exit 1
fi

if [ -z "$DEVELOPMENT_TEAM" ] && [ -f DeckLinkDisplay.xcodeproj/project.pbxproj ]; then
  DEVELOPMENT_TEAM=$(sed -n 's/.*DEVELOPMENT_TEAM = "\{0,1\}\([A-Z0-9]\{10\}\)"\{0,1\};.*/\1/p' \
    DeckLinkDisplay.xcodeproj/project.pbxproj | head -n 1)
fi
if [ -z "$DEVELOPMENT_TEAM" ] && [ -f .team ]; then
  DEVELOPMENT_TEAM=$(cat .team)
fi

if [ -n "$DEVELOPMENT_TEAM" ]; then
  echo "$DEVELOPMENT_TEAM" > .team
  echo "Signing team: $DEVELOPMENT_TEAM"
else
  echo "No signing team found. Pick one in Xcode (Signing & Capabilities), then run ./regen.sh again."
fi

export DEVELOPMENT_TEAM
xcodegen generate
