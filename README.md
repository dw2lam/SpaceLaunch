# SpaceLaunch

A voice computer-use agent for macOS, powered by Claude, in the style of OpenAI's Skydive. SpaceLaunch lives under the notch as a soft coral avatar and listens all the time. You say what you want, and it drives your Mac's apps with the mouse, keyboard and Accessibility API until the task is done. It never asks for confirmation.

**Space + \\** turns it on or off.

## What it can do

- **Use any app like a person.** It reads the UI as text through the Accessibility API, clicks controls by id, and types into the focused field. Typing tries an Accessibility insert first, then keystrokes, then paste for long text. It also uses menus and shortcuts. When an app has no accessibility tree, it falls back to screenshots, set-of-marks tags, OCR and real clicks.
- **Know what's open.** Every request carries a desktop map:
  - Now Playing
  - the front app and keyboard focus
  - displays, windows and Spaces
  - browser tabs

  So "pause the music" pauses the right player, even if it's a YouTube tab in the background.
- **Work in the background.** It can click, type and press keys in an app without bringing it forward, park windows on a virtual display, and pause or skip media through Now Playing.
- **Chrome pages.** An optional extension (`ChromeBridge/`) lets it read whole pages, click, type, scroll and control video inside Chrome without screenshots.
- **Scroll smoothly**, including a slow, continuous reading scroll ("scroll slowly down the page") that stops at the end of the page or when you touch the mouse.
- **Learn by watching.** Say "watch me", do the task once, and it saves a skill it can replay in a second.
- **Schedule tasks** ("every weekday at 9…", "in 10 minutes…").
- **Use MCP servers** listed in `mcp.json`.
- **Point and explain.** "Where is the export button?" draws a pointer on screen instead of clicking.
- **Undo.** Closing, deleting and sending are recorded, so "undo" puts things back.

## Voice

- Speech-to-text runs on-device with Apple's SpeechAnalyzer, primed with the names of your apps.
- **Echo guard:** SpaceLaunch captures the Mac's own audio output and ignores speech that came from the speakers. It checks both the loudness envelope and a second on-device transcript of the output. Headphones are still the most reliable option.
- **Endpointing:** sentences that end in a dangling word wait longer before they're sent. An on-device Apple Foundation Model judges sentences that are unclear.
- Replies are short captions under the avatar, 8 words or fewer, and never spoken.

## Speed

Claude reads screenshots per request rather than a live video stream, so the speed comes from the harness:

- **Accessibility first.** Actions run on element ids, and ids stay stable across snapshots.
- **Early start.** Tool calls run while the response is still streaming.
- **Settle detection.** Every action reports its effect ("value changed", "nothing changed"), so there are fewer verification screenshots.
- **Caching.** Prompt caching plus warm connections.
- **Tiers.** Haiku 5.5 is the default. A stuck task escalates to Sonnet 5.5, then Opus 5.5.
- **Router.** An on-device router answers trivial requests without a model round trip.

## Safety (fully autonomous, by choice)

- **Esc Esc**, saying "stop", or **Space + \\** stops a task.
- Touching the mouse or keyboard pauses it.
- No input is sent while the screen is locked, or while a system password or security dialog is on screen.
- Keys only go to the app being worked on.
- Every action is logged to `~/Library/Application Support/SpaceLaunch/log.jsonl`.

## Build and run

```sh
./make-app.sh release        # signed with your Apple Development identity, so permission grants survive rebuilds
open build/SpaceLaunch.app
```

On first launch, grant **Accessibility**, **Screen Recording**, **Microphone** and **Speech Recognition**. Onboarding walks you through each one.

**Sign in:** use "Sign in with Claude", which runs `ant auth login` (a Claude Console account). An API key also works.

**Chrome extension (optional):** open `chrome://extensions`, turn on Developer mode, click "Load unpacked" and choose `ChromeBridge/extension`. See `ChromeBridge/README.md`.

## Tests

```sh
scripts/selftest.sh brain | browser | memory | perception | desktop | driver
```

Each area builds a separate test copy (`build/test/SpaceLaunch.app`) and runs its checks inside the signed app. The on-screen sections need an unlocked screen and drive only their own test windows.

Headless tasks and the benchmark:

```sh
open -W -n build/SpaceLaunch.app --args --task "Open TextEdit and type hi" --tier fast --out /tmp/r.json
scripts/bench.sh fast balanced
```

## Third-party

`Resources/mediaremote-adapter` is [ungive/mediaremote-adapter](https://github.com/ungive/mediaremote-adapter), BSD-3-Clause.
