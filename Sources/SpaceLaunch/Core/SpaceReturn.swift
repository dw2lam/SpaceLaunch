import AppKit
import CoreGraphics

/// Space + \: hold Space and press backslash to switch SpaceLaunch on or off. (It was Space +
/// Return, but that fired by accident while typing a space and then pressing Return.)
///
/// A keyboard event tap holds back a Space key-down for a moment. If backslash comes while Space is
/// held, both are swallowed and the toggle fires. Otherwise the Space is replayed unchanged:
/// - another key while Space is held replays the Space first, so fast typing keeps its order;
/// - releasing Space replays the down and up;
/// - holding Space past 0.35 s with nothing else replays it (so holding Space still works).
/// Needs Accessibility (SpaceLaunch has it).
final class SpaceReturnHotkey {
    private static let replayTag: Int64 = 0x5350_4143   // "SPAC": events we replay, skip them
    private static let spaceKey: Int64 = 49
    private static let returnKeys: Set<Int64> = [42]  // kVK_ANSI_Backslash (the trigger key)

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let onToggle: () -> Void

    // Tap state (main run loop only).
    private var heldDown: CGEvent?
    private var heldAt: CFTimeInterval = 0
    private var consumedSpace = false
    private var holdTimer: Timer?

    init(onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
    }

    /// Returns false when the tap can't be created (no Accessibility yet). Safe to call again.
    @discardableResult
    func install() -> Bool {
        if tap != nil { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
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
        LaunchLog.shared.event("spacereturn.installed")
        return true
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayTag {
            return Unmanaged.passUnretained(event)
        }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])

        if type == .keyDown && key == Self.spaceKey {
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                // Auto-repeat: if we're still holding the first press, keep swallowing.
                return (heldDown != nil || consumedSpace) ? nil : Unmanaged.passUnretained(event)
            }
            guard flags.isEmpty, heldDown == nil else { flushHeld(); return Unmanaged.passUnretained(event) }
            heldDown = event.copy()
            heldAt = CACurrentMediaTime()
            consumedSpace = false
            holdTimer?.invalidate()
            holdTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in self?.flushHeld() }
            return nil
        }

        if type == .keyDown && Self.returnKeys.contains(key) && (heldDown != nil || consumedSpace) {
            heldDown = nil
            holdTimer?.invalidate()
            consumedSpace = true   // swallow the matching Space key-up too
            DispatchQueue.main.async { [onToggle] in onToggle() }
            return nil
        }

        if type == .keyUp && key == Self.spaceKey {
            if consumedSpace { consumedSpace = false; return nil }
            if heldDown != nil { return replayHeld(thenRepost: event) }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyUp && Self.returnKeys.contains(key) && consumedSpace {
            return nil
        }

        if heldDown != nil {
            // Typing: put the Space back in front of this key, in order.
            return replayHeld(thenRepost: event)
        }
        return Unmanaged.passUnretained(event)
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
