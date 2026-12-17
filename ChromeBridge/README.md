# SpaceLaunch Bridge (Chrome extension)

Lets SpaceLaunch read and drive Chrome tabs directly instead of through screenshots: page text
with stable element refs, clicks and typing on page elements, smooth and slow continuous
scrolling, `<video>`/`<audio>` play/pause/seek, and reliable tab switching. Without it SpaceLaunch
still works by screen control; with it, web tasks are faster and more accurate.

## Set up (3 steps)

1. Open `chrome://extensions` in Chrome and turn on **Developer mode** (top right).
2. Click **Load unpacked** and choose `~/Developer/SpaceLaunch/ChromeBridge/extension`.
   It shows up as "SpaceLaunch Bridge" with the id `aneolllfaghkjfmkkeomhmffbkgiahdf`.
3. Keep SpaceLaunch running. That's it. The extension connects by itself; a red `!` on its
   toolbar icon means SpaceLaunch isn't running (it reconnects when SpaceLaunch starts).

The native-messaging host is already registered. If you move the repo or want to re-register,
run `ChromeBridge/install.sh` (it builds `host/build/spacelaunch-bridge-host` and writes
`~/Library/Application Support/Google/Chrome/NativeMessagingHosts/online.davidlam.spacelaunch.bridge.json`,
plus the same file for Brave/Edge/Chromium/Vivaldi if they are installed). `install.sh --uninstall` removes them.

## How it fits together

```
SpaceLaunch app ── BridgeServer (Core/BridgeServer.swift)
      │  unix socket ~/Library/Application Support/SpaceLaunch/bridge.sock
      │  (4-byte little-endian length + JSON, same as native messaging)
spacelaunch-bridge-host (Core/NativeHost.swift + host/main.swift), started by Chrome
      │  stdin/stdout native messaging
extension/background.js (MV3 service worker)
      │  chrome.tabs / chrome.scripting / chrome.debugger (CDP, only for trusted input)
extension/content.js (page agent: accessibility tree, refs, click, type, scroll, media)
```

Tools the agent gets (Tools/BrowserBridge.swift): `page_read`, `page_click`, `page_type`,
`page_scroll`, `page_media`, `tab_list`, `tab_activate`, `page_navigate`. When the extension
isn't connected they answer "Chrome bridge not connected" and the agent falls back to screen control.

Notes
- Page text comes back wrapped in `<page_content>` and is treated as untrusted.
- `page_click`/`page_type` use DOM events by default (no debugger banner). With `trusted: true`
  they use `chrome.debugger`, which makes Chrome show "SpaceLaunch Bridge started debugging this
  browser" for a moment. Autoplay-blocked `play` also retries through the debugger with a user gesture.
- Extensions can't touch `chrome://` pages or the Chrome Web Store; the tools say so.
- The extension id is fixed by the `key` in `extension/manifest.json`. The matching private key is
  in `keys/extension-key.pem` (git-ignored, never inside `extension/`); you only need it to pack a `.crx`.

## Tests

`scripts/selftest.sh browser` runs everything: framing, socket/host round trips, tool mapping,
manifest/id checks, `node --check` + `test/background.test.js` (mocked chrome APIs), and an
end-to-end run in a throwaway headless Chrome for Testing profile (never your Chrome).
