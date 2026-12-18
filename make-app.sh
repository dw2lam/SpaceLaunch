#!/bin/zsh
# Builds SpaceLaunch.app into ./build, signed with a stable Apple Development identity so
# Screen Recording / Accessibility / Microphone grants survive rebuilds (ad-hoc
# signing changes the cdhash every build and silently drops TCC grants).
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
swift build -c "$CONFIG"

APP="${APP:-build/SpaceLaunch.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/SpaceLaunch" "$APP/Contents/MacOS/SpaceLaunch"

# App icon: rendered from the same PlushBlob view the avatar uses.
rm -rf build/AppIcon.iconset
".build/$CONFIG/SpaceLaunch" --render-icon build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>SpaceLaunch</string>
    <key>CFBundleDisplayName</key><string>SpaceLaunch</string>
    <key>CFBundleIdentifier</key><string>online.davidlam.spacelaunch</string>
    <key>CFBundleExecutable</key><string>SpaceLaunch</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>SpaceLaunch listens for your voice commands.</string>
    <key>NSSpeechRecognitionUsageDescription</key><string>SpaceLaunch transcribes your voice commands on-device.</string>
    <key>NSAppleEventsUsageDescription</key><string>SpaceLaunch runs AppleScript to control apps for you.</string>
    <key>NSHumanReadableCopyright</key><string>© 2026 David Lam</string>
</dict>
</plist>
PLIST
VERSION="$(tr -d '[:space:]' < VERSION 2>/dev/null || echo 0.0.0)"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}" "$APP/Contents/Info.plist"

IDENTITY="${PILOT_SIGN_IDENTITY:-$(security find-identity -p codesigning -v | grep -m1 'Apple Development' | sed -E 's/.*"(.*)"/\1/')}"
# Now Playing helper (mediaremote-adapter, BSD-3-Clause).
rsync -a --exclude source --exclude build.sh Resources/mediaremote-adapter "$APP/Contents/Resources/"

if [[ -n "$IDENTITY" ]]; then
  # Chrome bridge native-messaging host, bundled so its manifest can follow the app.
  mkdir -p "$APP/Contents/Helpers"
  swiftc -O -swift-version 5 -o "$APP/Contents/Helpers/spacelaunch-bridge-host" Sources/SpaceLaunch/Core/NativeHost.swift ChromeBridge/host/main.swift
  codesign --force --options runtime --sign "$IDENTITY" "$APP/Contents/Helpers/spacelaunch-bridge-host"
  codesign --force --options runtime --entitlements SpaceLaunch.entitlements --sign "$IDENTITY" "$APP"
  echo "Signed with: $IDENTITY"
else
  codesign --force --sign - "$APP"
  echo "WARNING: ad-hoc signed; permission grants will reset on every rebuild"
fi
echo "Built $APP"
