#!/bin/bash
# Builds build/DeskGuard.app.
#   ./build.sh            build
#   ./build.sh install    build, copy to /Applications, start it
#   SELFTEST=1 ./build.sh include the --selftest diagnostics (development only)
#
# Signs with SIGN_ID, else the first Apple Development / Developer ID identity in the keychain,
# else ad-hoc. A stable identity keeps the camera permission across rebuilds.
set -euo pipefail
cd "$(dirname "$0")"
source toolchain-fix/flags.sh

FLAGS=(-O -swift-version 5 -target arm64-apple-macos14.0)
if [[ "${SELFTEST:-}" == "1" && "${1:-}" == "install" ]]; then
  echo "Refusing to install a diagnostics build (SELFTEST=1). Run it from build/ instead." >&2
  exit 1
fi
if [[ "${SELFTEST:-}" == "1" ]]; then
  FLAGS+=(-D DESKGUARD_SELFTEST)
  echo "Including self-test diagnostics (do not install this build for daily use)"
fi

mkdir -p build
swiftc "${FLAGS[@]}" ${SWIFT_FIX_FLAGS[@]+"${SWIFT_FIX_FLAGS[@]}"} \
  -o build/DeskGuard Sources/DeskGuard/*.swift

APP=build/DeskGuard.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/DeskGuard "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

SIGN_ID="${SIGN_ID:-$(security find-identity -p codesigning -v \
  | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}')}"
# Hardened runtime blocks library injection, so no other process can borrow the camera permission.
codesign --force --options runtime --entitlements Resources/DeskGuard.entitlements \
  --sign "${SIGN_ID:--}" "$APP"
codesign --verify --strict "$APP"
[[ -n "$SIGN_ID" && "$SIGN_ID" != "-" ]] && SIGNED="developer identity" || SIGNED="ad-hoc"
echo "Built $APP (signed: $SIGNED, hardened runtime)"

if [[ "${1:-}" == "install" ]]; then
  pkill -x DeskGuard && sleep 1 || true
  rm -rf /Applications/DeskGuard.app
  cp -R "$APP" /Applications/
  open /Applications/DeskGuard.app
  echo "Installed to /Applications/DeskGuard.app"
fi
