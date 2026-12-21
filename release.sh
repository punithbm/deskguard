#!/bin/bash
# Builds a distributable DMG: build/DeskGuard-<version>.dmg
# Signed ad-hoc on purpose: a personal Apple Development certificate is not for distribution
# and would put its owner's name in the download. Without a Developer ID and notarization,
# users approve the app once in System Settings > Privacy & Security > Open Anyway.
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
SELFTEST= SIGN_ID="-" ./build.sh   # never ship the diagnostics build

STAGE=build/dmg
DMG="build/DeskGuard-$VERSION.dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R build/DeskGuard.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/READ ME FIRST.txt" <<'TXT'
DeskGuard

1. Drag DeskGuard into Applications.
2. Open it. macOS says it cannot verify the developer (the app is not notarized).
   Click Done, then open System Settings > Privacy & Security, scroll down and
   click "Open Anyway" next to DeskGuard. You only do this once.
3. DeskGuard appears in the menu bar (eye icon) and opens its Settings.
   Set up phone alerts with the free ntfy app, then turn on "Open at login".
   ntfy for iPhone: https://apps.apple.com/app/ntfy/id1625396347
   ntfy for Android: https://play.google.com/store/apps/details?id=io.heckel.ntfy
   Photos of whoever sits down are off by default: turn on "Attach photo to alerts"
   in the menu if you want them (alerts are not end-to-end encrypted).

Source, security notes and build instructions: https://github.com/punithbm/deskguard
TXT

hdiutil create -quiet -volname "DeskGuard" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"
shasum -a 256 "$DMG" | tee "$DMG.sha256"
echo "Release: $DMG"
