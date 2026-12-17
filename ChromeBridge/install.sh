#!/bin/zsh
# Builds the SpaceLaunch Bridge native-messaging host and registers it with Chrome (and other
# Chromium browsers that are installed), so the extension in ChromeBridge/extension can reach the
# SpaceLaunch app.
#
#   ChromeBridge/install.sh                 build host + write manifests for installed browsers
#   ChromeBridge/install.sh --dir DIR       write the manifest into DIR/NativeMessagingHosts only
#                                           (e.g. a throwaway --user-data-dir for testing)
#   ChromeBridge/install.sh --uninstall     remove the manifests
#
# Loading the extension itself is a manual step in Chrome; see ChromeBridge/README.md.
set -euo pipefail
cd "$(dirname "$0")"
HERE=$PWD
ROOT=${HERE:h}
HOST_NAME=online.davidlam.spacelaunch.bridge
HOST_BIN=$HERE/host/build/spacelaunch-bridge-host

DIRS=()
UNINSTALL=0
while (( $# )); do
  case $1 in
    --dir) DIRS+=("$2"); shift 2 ;;
    --uninstall) UNINSTALL=1; shift ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
done
if (( ${#DIRS} == 0 )); then
  AS="$HOME/Library/Application Support"
  for b in "Google/Chrome" "Google/Chrome Beta" "Google/Chrome Canary" "Google/Chrome Dev" "Chromium" \
           "BraveSoftware/Brave-Browser" "Microsoft Edge" "Vivaldi"; do
    [[ -d "$AS/$b" ]] && DIRS+=("$AS/$b")
  done
fi

if (( UNINSTALL )); then
  for d in $DIRS; do rm -f "$d/NativeMessagingHosts/$HOST_NAME.json" && echo "removed $d/NativeMessagingHosts/$HOST_NAME.json"; done
  exit 0
fi

# 1. Build the host (shares Core/NativeHost.swift with the app).
mkdir -p host/build
swiftc -O -swift-version 5 -o "$HOST_BIN" "$ROOT/Sources/SpaceLaunch/Core/NativeHost.swift" host/main.swift
IDENTITY="${PILOT_SIGN_IDENTITY:-$(security find-identity -p codesigning -v 2>/dev/null | grep -m1 'Apple Development' | sed -E 's/.*"(.*)"/\1/' || true)}"
if [[ -n "$IDENTITY" ]]; then
  codesign --force --options runtime --sign "$IDENTITY" "$HOST_BIN" 2>/dev/null || codesign --force --sign - "$HOST_BIN"
else
  codesign --force --sign - "$HOST_BIN"
fi
echo "Built $HOST_BIN"

# 2. Extension id from the manifest's "key" (SHA-256 of the DER public key, 32 hex digits → a-p).
KEY=$(sed -nE 's/.*"key": *"([^"]+)".*/\1/p' extension/manifest.json)
EXT_ID=$(print -rn -- "$KEY" | base64 -D | openssl dgst -sha256 -binary | xxd -p -c 64 | head -c 32 | tr '0-9a-f' 'a-p')
[[ ${#EXT_ID} == 32 ]] || { echo "couldn't compute the extension id"; exit 1; }
echo "Extension id: $EXT_ID"

# 3. Host manifests.
for d in $DIRS; do
  mkdir -p "$d/NativeMessagingHosts"
  cat > "$d/NativeMessagingHosts/$HOST_NAME.json" <<JSON
{
  "allowed_origins" : [
    "chrome-extension://$EXT_ID/"
  ],
  "description" : "SpaceLaunch Bridge native host (relays to the SpaceLaunch app)",
  "name" : "$HOST_NAME",
  "path" : "$HOST_BIN",
  "type" : "stdio"
}
JSON
  echo "Registered host in $d/NativeMessagingHosts/$HOST_NAME.json"
done
echo "Next: load $HERE/extension in chrome://extensions (Developer mode → Load unpacked). See README.md."
