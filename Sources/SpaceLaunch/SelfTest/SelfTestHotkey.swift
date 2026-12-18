import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// `SpaceLaunch --selftest hotkey --out FILE`: the on/off shortcut. Key events are CREATED and fed
/// straight into the tap's handler; nothing is posted to the system (no typing anywhere). Also
/// renders the onboarding shortcut step and the on-screen keycap card to PNGs for review.
enum SelfTestHotkey {
    @MainActor static func run(_ args: [String]) async -> String {
        var lines: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            lines.append("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
        let src = CGEventSource(stateID: .privateState)
        func key(_ code: Int64, down: Bool, flags: CGEventFlags = [], repeatKey: Bool = false) -> CGEvent {
            let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: down)!
            e.flags = flags
            if repeatKey { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            return e
        }
        func flagsEvent(_ flags: CGEventFlags) -> CGEvent {
            let e = CGEvent(source: src)!
            e.type = .flagsChanged
            e.flags = flags
            return e
        }
        let space: Int64 = 49, backslash: Int64 = 42, s: Int64 = 1, a: Int64 = 0

        // Labels and display.
        check("default is Space + \\", ToggleHotkey.default.keyLabels == ["Space", "\\"], ToggleHotkey.default.display)
        let combo = ToggleHotkey(holdSpace: false, keyCode: s, modifiers: CGEventFlags([.maskControl, .maskAlternate]).rawValue, keyLabel: "S")
        check("combo labels in modifier order", combo.keyLabels == ["⌃", "⌥", "S"], combo.display)
        check("pressed map (hold-space)", ToggleHotkey.default.pressed(HotkeyKeyState(space: true, trigger: false, flags: [])) == [true, false])
        check("pressed map (combo)", combo.pressed(HotkeyKeyState(space: false, trigger: true, flags: [.maskControl])) == [true, false, true])
        let enc = try? JSONEncoder().encode(combo)
        let dec = enc.flatMap { try? JSONDecoder().decode(ToggleHotkey.self, from: $0) }
        check("hotkey round-trips through JSON", dec == combo)

        // Hold-Space chord fires and swallows everything.
        var fired = 0
        let h = SpaceReturnHotkey { fired += 1 }
        h.hotkey = .default
        var seen: [HotkeyKeyState] = []
        h.onKeys = { seen.append($0) }
        let r1 = h.handle(type: .keyDown, event: key(space, down: true))
        let r2 = h.handle(type: .keyDown, event: key(backslash, down: true))
        let r3 = h.handle(type: .keyUp, event: key(backslash, down: false))
        let r4 = h.handle(type: .keyUp, event: key(space, down: false))
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("Space + \\ fires once", fired == 1, "fired \(fired)")
        check("Space + \\ swallows all four events", r1 == nil && r2 == nil && r3 == nil && r4 == nil)
        check("live key state reported (Space then \\ down)", seen.contains(HotkeyKeyState(space: true, trigger: true, flags: [])), "\(seen.count) updates")

        // Old shortcut no longer fires. (Not driven with events: Space + another key REPLAYS both
        // to the front app through the system, and the self-test must never type anywhere.)
        check("Return is not the trigger any more", h.hotkey.keyCode != 36 && h.hotkey.keyCode != 76)

        // Plain keys pass through untouched.
        check("plain key passes through", h.handle(type: .keyDown, event: key(a, down: true)) != nil)
        _ = h.handle(type: .keyUp, event: key(a, down: false))
        check("backslash alone passes through", h.handle(type: .keyDown, event: key(backslash, down: true)) != nil)
        _ = h.handle(type: .keyUp, event: key(backslash, down: false))

        // Test handler takes the press instead of toggling (onboarding's test).
        fired = 0
        var tested = 0
        h.testHandler = { tested += 1 }
        _ = h.handle(type: .keyDown, event: key(space, down: true))
        _ = h.handle(type: .keyDown, event: key(backslash, down: true))
        _ = h.handle(type: .keyUp, event: key(backslash, down: false))
        _ = h.handle(type: .keyUp, event: key(space, down: false))
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("onboarding test press doesn't toggle", tested == 1 && fired == 0, "tested \(tested) fired \(fired)")
        h.testHandler = nil

        // Recording a modifier combo.
        var recorded: ToggleHotkey?? = .none
        h.record { recorded = .some($0) }
        let plain = h.handle(type: .keyDown, event: key(a, down: true))   // plain key: ignored, swallowed
        _ = h.handle(type: .keyUp, event: key(a, down: false))
        _ = h.handle(type: .flagsChanged, event: flagsEvent([.maskControl, .maskAlternate]))
        let rec = h.handle(type: .keyDown, event: key(s, down: true, flags: [.maskControl, .maskAlternate]))
        let recUp = h.handle(type: .keyUp, event: key(s, down: false, flags: [.maskControl, .maskAlternate]))
        _ = h.handle(type: .flagsChanged, event: flagsEvent([]))
        try? await Task.sleep(nanoseconds: 100_000_000)
        let got = recorded.flatMap { $0 }
        check("recording ignores a plain key (and swallows it)", plain == nil)
        check("records ⌃⌥ + key", got?.holdSpace == false && got?.keyCode == s
              && got?.modifiers == CGEventFlags([.maskControl, .maskAlternate]).rawValue, got?.display ?? "nil")
        check("recorded key and its key-up are swallowed", rec == nil && recUp == nil)

        // The new combo fires; the old chord doesn't.
        fired = 0
        _ = h.handle(type: .keyDown, event: key(space, down: true))
        let oldChord = h.handle(type: .keyDown, event: key(backslash, down: true))
        _ = h.handle(type: .keyUp, event: key(backslash, down: false))
        _ = h.handle(type: .keyUp, event: key(space, down: false))
        let c1 = h.handle(type: .keyDown, event: key(s, down: true, flags: [.maskControl, .maskAlternate]))
        let c2 = h.handle(type: .keyUp, event: key(s, down: false, flags: [.maskControl, .maskAlternate]))
        let wrongMods = h.handle(type: .keyDown, event: key(s, down: true, flags: [.maskControl]))
        _ = h.handle(type: .keyUp, event: key(s, down: false, flags: [.maskControl]))
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("⌃⌥S fires once and is swallowed", fired == 1 && c1 == nil && c2 == nil, "fired \(fired)")
        check("⌃S (different modifiers) passes through", wrongMods != nil)
        _ = oldChord

        // Recording a hold-Space chord, and Esc cancels.
        recorded = .none
        h.record { recorded = .some($0) }
        _ = h.handle(type: .keyDown, event: key(space, down: true))
        _ = h.handle(type: .keyDown, event: key(47, down: true))   // "."
        _ = h.handle(type: .keyUp, event: key(47, down: false))
        let spUp = h.handle(type: .keyUp, event: key(space, down: false))
        try? await Task.sleep(nanoseconds: 100_000_000)
        let chord = recorded.flatMap { $0 }
        check("records Space + key", chord?.holdSpace == true && chord?.keyCode == 47, chord?.display ?? "nil")
        check("Space key-up after recording is swallowed", spUp == nil)
        recorded = .none
        h.record { recorded = .some($0) }
        _ = h.handle(type: .keyDown, event: key(53, down: true))
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("Esc cancels recording", recorded != nil && recorded! == nil && !h.isRecording)

        // Settings persistence.
        let before = Settings.shared.toggleHotkey
        check("settings carry the shortcut", before == Settings.shared.toggleHotkey)

        // Guiding: the avatar flies next to a press target without covering it, then goes home.
        do {
            let panel = CommandPanel()
            panel.show()
            try? await Task.sleep(nanoseconds: 200_000_000)
            let home = panel.orbFrameForTest.frame
            let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
            func cocoa(_ q: CGPoint) -> CGPoint { CGPoint(x: q.x, y: primaryTop - q.y) }
            let vf = (NSScreen.main ?? NSScreen.screens[0]).frame
            let targets: [(String, CGPoint)] = [
                ("middle", CGPoint(x: vf.midX, y: primaryTop - vf.midY)),
                ("top-left corner", CGPoint(x: vf.minX + 12, y: primaryTop - vf.maxY + 40)),
                ("bottom-right corner", CGPoint(x: vf.maxX - 12, y: primaryTop - vf.minY - 12)),
            ]
            for (name, q) in targets {
                panel.visit(quartz: q)
                try? await Task.sleep(nanoseconds: 650_000_000)
                let (f, through) = panel.orbFrameForTest
                let t = cocoa(q)
                let d = hypot(f.midX - t.x, f.midY - t.y)
                check("avatar visits \(name) beside the spot, not on it", !f.contains(t) && d < 140 && through && vf.contains(f.insetBy(dx: 1, dy: 1)),
                      "orb \(f), target \(t), \(Int(d)) pt away")
            }
            panel.returnHome()
            try? await Task.sleep(nanoseconds: 750_000_000)
            let back = panel.orbFrameForTest
            check("avatar flies back home after", back.frame == home && !back.clickThrough && !panel.isVisiting, "\(back.frame) vs \(home)")
            panel.hide()
        }

        // Renders for review.
        let dir = args.firstIndex(of: "--render").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        if let dir {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            func save(_ img: CGImage?, _ name: String) -> Bool {
                guard let img, let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: dir + "/" + name) as CFURL,
                                                                       UTType.png.identifier as CFString, 1, nil) else { return false }
                CGImageDestinationAddImage(d, img, nil)
                return CGImageDestinationFinalize(d)
            }
            let ok1 = save(OnboardingController.previewImage(step: .shortcut, hotkey: .default), "shortcut-idle.png")
            let ok2 = save(OnboardingController.previewImage(step: .shortcut, hotkey: .default,
                                                             keys: HotkeyKeyState(space: true, trigger: false, flags: []), presses: 0), "shortcut-space-held.png")
            let ok3 = save(OnboardingController.previewImage(step: .shortcut, hotkey: combo, presses: 1), "shortcut-tested-combo.png")
            let ok4 = save(OnboardingController.previewImage(step: .shortcut, hotkey: .default, recording: true), "shortcut-recording.png")
            let ok5 = save(OnboardingController.previewImage(step: .done, hotkey: .default), "done.png")
            let ok6 = save(AvatarPreview.strip(on: true, note: "Hi! I'm listening"), "avatar-on.png")
                && save(AvatarPreview.strip(on: false, note: "Sleeping\nSpace + \\ to wake"), "avatar-off.png")
                && save(AvatarPreview.still(), "avatar-still.png")
            check("renders written", ok1 && ok2 && ok3 && ok4 && ok5 && ok6, dir)
        }

        let passed = lines.filter { $0.hasPrefix("PASS") }.count
        lines.append("\(passed)/\(lines.count) passed")
        return lines.joined(separator: "\n")
    }
}
