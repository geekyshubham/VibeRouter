#!/bin/bash
# Makes a disk image holding an app and a shortcut to the Applications folder.
# usage: make-dmg.sh <app> <output.dmg>
set -euo pipefail

APP="${1:?usage: make-dmg.sh <app> <output.dmg>}"
DMG="${2:?usage: make-dmg.sh <app> <output.dmg>}"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

ditto "$APP" "$STAGE/$(basename "$APP")"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname VibeRouter -srcfolder "$STAGE" -format UDZO -quiet "$DMG"
test -s "$DMG"
