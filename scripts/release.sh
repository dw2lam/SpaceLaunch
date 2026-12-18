#!/bin/zsh
# Usage: scripts/release.sh
# Builds a signed release of SpaceLaunch at the version in VERSION and zips it into
# dist/SpaceLaunch-<version>.zip (ditto keeps the code signature and extended attributes).
#
# Signing: make-app.sh uses your first "Apple Development" identity, or PILOT_SIGN_IDENTITY.
# An Apple Development signature runs on this Mac; for other Macs, sign with a
# "Developer ID Application" identity and notarize:
#   PILOT_SIGN_IDENTITY="Developer ID Application: …" scripts/release.sh
#   xcrun notarytool submit dist/SpaceLaunch-<v>.zip --keychain-profile <profile> --wait
#   xcrun stapler staple build/SpaceLaunch.app   (then zip again)
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="$(tr -d '[:space:]' < VERSION)"
OUT=dist
APP=build/release/SpaceLaunch.app
mkdir -p "$OUT" build/release
rm -rf "$APP"
APP="$APP" BUILD_NUMBER="${BUILD_NUMBER:-1}" ./make-app.sh release
codesign --verify --deep --strict "$APP"
V=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
[[ "$V" == "$VERSION" ]] || { echo "version mismatch: plist $V, VERSION $VERSION"; exit 1; }
ZIP="$OUT/SpaceLaunch-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
echo "Built $ZIP ($(du -h "$ZIP" | cut -f1))"
echo "sha256 $(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
codesign -dv "$APP" 2>&1 | grep -E "^Authority=" | head -1
