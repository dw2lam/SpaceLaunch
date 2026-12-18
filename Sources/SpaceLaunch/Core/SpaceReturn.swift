import AppKit
import CoreGraphics

/// The on/off shortcut. Two kinds:
/// - hold Space, then press a key (default: Space + \). Plain Space typing is unaffected;
/// - a modifier combo (⌃⌥S, ⌘⇧K …), which needs at least one of ⌘ ⌃ ⌥.
struct ToggleHotkey: Codable, Equatable {
    var holdSpace: Bool
    var keyCode: Int64
    /// CGEventFlags raw value, only ⌘ ⌃ ⌥ ⇧ bits. Unused when `holdSpace`.
    var modifiers: UInt64
    /// What the trigger key shows on its keycap ("\", "S", "Return").
    var keyLabel: String

    static let `default` = ToggleHotkey(holdSpace: true, keyCode: 42, modifiers: 0, keyLabel: "\\")
    static let modifierMask: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]

    /// Keycap labels in the order they are pressed.
    var keyLabels: [String] {
        if holdSpace { return ["Space", keyLabel] }
        let f = CGEventFlags(rawValue: modifiers)
        var out: [String] = []
        if f.contains(.maskControl) { out.append("⌃") }
        if f.contains(.maskAlternate) { out.append("⌥") }
        if f.contains(.maskShift) { out.append("⇧") }
        if f.contains(.maskCommand) { out.append("⌘") }
        return out + [keyLabel]
    }

    var display: String { keyLabels.joined(separator: " + ") }

    /// Which keycaps are down, given the live key state.
    func pressed(_ s: HotkeyKeyState) -> [Bool] {
        if holdSpace { return [s.space, s.trigger] }
        let f = CGEventFlags(rawValue: modifiers)
        var out: [Bool] = []
        if f.contains(.maskControl) { out.append(s.flags.contains(.maskControl)) }
        if f.contains(.maskAlternate) { out.append(s.flags.contains(.maskAlternate)) }
        if f.contains(.maskShift) { out.append(s.flags.contains(.maskShift)) }
        if f.contains(.maskCommand) { out.append(s.flags.contains(.maskCommand)) }
        return out + [s.trigger]
    }

    static func label(for keyCode: Int64, event: CGEvent?) -> String {
        let named: [Int64: String] = [
            36: "Return", 76: "Enter", 48: "Tab", 49: "Space", 51: "Delete", 117: "⌦", 53: "Esc",
            123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
            101: "F9", 109: "F10", 103: "F11", 111: "F12",
        ]
        if let n = named[keyCode] { return n }
        if let e = event, let ns = NSEvent(cgEvent: e), let c = ns.charactersIgnoringModifiers, !c.isEmpty,
           c.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            return c.uppercased()
        }
        return "Key \(keyCode)"
    }
}

/// Live key state for keycap displays.
struct HotkeyKeyState: Equatable {
    var space = false
    var trigger = false
    var flags: CGEventFlags = []
    static func == (a: HotkeyKeyState, b: HotkeyKeyState) -> Bool {
        a.space == b.space && a.trigger == b.trigger && a.flags.rawValue == b.flags.rawValue
    }
}

/// Watches the keyboard for the on/off shortcut (see `ToggleHotkey`).
///
/// Hold-Space mode: a keyboard event tap holds back a Space key-down for a moment. If the trigger
/// key comes while Space is held, both are swallowed and the toggle fires. Otherwise the Space is
/// replayed unchanged:
/// - another key while Space is held replays the Space first, so fast typing keeps its order;
/// - releasing Space replays the down and up;
/// - holding Space past 0.35 s with nothing else replays it (so holding Space still works).
/// Combo mode: the exact key + modifiers is swallowed and fires the toggle.
/// It can also record a new shortcut (`record`) and reports the live key state (`onKeys`).
/// Needs Accessibility (SpaceLaunch has it).
final class SpaceReturnHotkey {
    private static let replayTag: Int64 = 0x5350_4143   // "SPAC": events we replay, skip them
    private static let spaceKey: Int64 = 49
    private static let escKey: Int64 = 53

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let onToggle: () -> Void

    /// The shortcut in use. Main thread only.
    var hotkey: ToggleHotkey = Settings.shared.toggleHotkey
    /// When set, a press goes here instead of toggling (onboarding's test).
    var testHandler: (() -> Void)?
    /// Live key state (Space, trigger, modifiers) for keycap displays, on the main thread.
    var onKeys: ((HotkeyKeyState) -> Void)?
    /// Recording: the next shortcut pressed goes here (nil = cancelled with Esc).
    private var recorder: ((ToggleHotkey?) -> Void)?
    private var recordSpace = false
    private var swallowUps: Set<Int64> = []

    // Tap state (main run loop only).
    private var heldDown: CGEvent?
    private var consumedSpace = false
    private var holdTimer: Timer?
    private var keys = HotkeyKeyState()

    var isInstalled: Bool { tap != nil }

    init(onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
    }

    /// Returns false when the tap can't be created (no Accessibility yet). Safe to call again.
    @discardableResult
    func install() -> Bool {
        if tap != nil { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: CGEventMask(mask),
                                        callback: { _, type, event, refcon in
                                            guard let refcon else { return Unmanaged.passUnretained(event) }
                                            let me = Unmanaged<SpaceReturnHotkey>.fromOpaque(refcon).takeUnretainedValue()
                                            return me.handle(type: type, event: event)
                                        }, userInfo: refcon) else {
            LaunchLog.shared.event("spacereturn.unavailable")
            return false
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        LaunchLog.shared.event("spacereturn.installed", ["hotkey": hotkey.display])
        return true
    }

    /// Captures the next shortcut: hold Space + a key, or ⌘/⌃/⌥ (+⇧) + a key. Esc cancels.
    /// Every key is swallowed while recording, so nothing types into other apps.
    func record(_ done: @escaping (ToggleHotkey?) -> Void) {
        flushHeld()
        recordSpace = false
        recorder = done
    }

    func cancelRecording() {
        guard let r = recorder else { return }
        recorder = nil
        recordSpace = false
        DispatchQueue.main.async { r(nil) }
    }

    var isRecording: Bool { recorder != nil }

    private func publish(_ change: (inout HotkeyKeyState) -> Void) {
        var k = keys
        change(&k)
        guard k != keys else { return }
        keys = k
        if let cb = onKeys { DispatchQueue.main.async { cb(k) } }
    }

    private func fire() {
        if let t = testHandler {
            DispatchQueue.main.async { t() }
        } else {
            DispatchQueue.main.async { [onToggle] in onToggle() }
        }
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayTag {
            return Unmanaged.passUnretained(event)
        }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags.intersection(ToggleHotkey.modifierMask)

        if type == .flagsChanged {
            publish { $0.flags = flags }
            return Unmanaged.passUnretained(event)
        }

        // Live key state for keycaps (Space and the trigger key).
        if key == Self.spaceKey { publish { $0.space = (type == .keyDown) } }
        if key == hotkey.keyCode { publish { $0.trigger = (type == .keyDown) } }

        if recorder != nil { return handleRecording(type: type, key: key, flags: flags, event: event) }
        if type == .keyUp && swallowUps.contains(key) {
            swallowUps.remove(key)
            return nil
        }

        if !hotkey.holdSpace {
            if type == .keyDown && key == hotkey.keyCode && flags.rawValue == hotkey.modifiers {
                if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { fire() }
                swallowUps.insert(key)
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown && key == Self.spaceKey {
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                // Auto-repeat: if we're still holding the first press, keep swallowing.
                return (heldDown != nil || consumedSpace) ? nil : Unmanaged.passUnretained(event)
            }
            guard flags.isEmpty, heldDown == nil else { flushHeld(); return Unmanaged.passUnretained(event) }
            heldDown = event.copy()
            consumedSpace = false
            holdTimer?.invalidate()
            holdTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in self?.flushHeld() }
            return nil
        }

        if type == .keyDown && key == hotkey.keyCode && (heldDown != nil || consumedSpace) {
            heldDown = nil
            holdTimer?.invalidate()
            consumedSpace = true   // swallow the matching Space key-up too
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { fire() }
            return nil
        }

        if type == .keyUp && key == Self.spaceKey {
            if consumedSpace { consumedSpace = false; return nil }
            if heldDown != nil { return replayHeld(thenRepost: event) }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyUp && key == hotkey.keyCode && consumedSpace {
            return nil
        }

        if heldDown != nil {
            // Typing: put the Space back in front of this key, in order.
            return replayHeld(thenRepost: event)
        }
        return Unmanaged.passUnretained(event)
    }

    private func handleRecording(type: CGEventType, key: Int64, flags: CGEventFlags, event: CGEvent) -> Unmanaged<CGEvent>? {
        if key == Self.spaceKey {
            if type == .keyDown, flags.isEmpty { recordSpace = true }
            if type == .keyUp { recordSpace = false }
            return nil
        }
        guard type == .keyDown else { return nil }
        if key == Self.escKey && flags.isEmpty && !recordSpace {
            cancelRecording()
            return nil
        }
        let label = ToggleHotkey.label(for: key, event: event)
        var result: ToggleHotkey?
        if recordSpace {
            result = ToggleHotkey(holdSpace: true, keyCode: key, modifiers: 0, keyLabel: label)
            consumedSpace = true          // swallow the Space key-up after recording
        } else if !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty {
            result = ToggleHotkey(holdSpace: false, keyCode: key, modifiers: flags.rawValue, keyLabel: label)
        }
        guard let r = result, let done = recorder else { return nil }   // plain key: keep waiting
        recorder = nil
        recordSpace = false
        swallowUps.insert(key)
        hotkey = r
        keys = HotkeyKeyState(space: keys.space, trigger: true, flags: flags)
        DispatchQueue.main.async { done(r) }
        return nil
    }

    /// Posts the held Space and then a copy of `event`, so they arrive in the order typed.
    private func replayHeld(thenRepost event: CGEvent) -> Unmanaged<CGEvent>? {
        flushHeld()
        guard let copy = event.copy() else { return Unmanaged.passUnretained(event) }
        copy.setIntegerValueField(.eventSourceUserData, value: Self.replayTag)
        copy.post(tap: .cgSessionEventTap)
        return nil
    }

    /// Replays a held Space key-down.
    private func flushHeld() {
        holdTimer?.invalidate()
        guard let down = heldDown else { return }
        heldDown = nil
        down.setIntegerValueField(.eventSourceUserData, value: Self.replayTag)
        down.post(tap: .cgSessionEventTap)
    }
}
