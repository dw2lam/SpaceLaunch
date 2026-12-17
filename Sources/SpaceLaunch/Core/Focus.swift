import AppKit
import ApplicationServices

/// Making an app really frontmost (macOS treats activation as a request, and often refuses it
/// from a background app like SpaceLaunch), and checking it before keystrokes.
enum Focus {
    /// The app the agent last brought forward on purpose (open_app, focus_tab, focus_window, a click
    /// in its window). Keys and typing check against it.
    nonisolated(unsafe) static var intendedPID: pid_t?

    /// Brings `pid` (optionally a specific window) to the front and VERIFIES it. Tries, in order:
    /// cooperative activation, AX frontmost, AX raise of the window, and finally a real click on the
    /// window's title bar. Returns true only if NSWorkspace reports it frontmost afterwards.
    @MainActor
    static func ensureFrontmost(pid: pid_t, window: AXUIElement? = nil) async -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        intendedPID = pid
        if app.isHidden { app.unhide() }
        let axApp = AXUIElementCreateApplication(pid)
        let steps: [@MainActor () -> Void] = [
            {
                NSApp.yieldActivation(to: app)
                app.activate(from: NSRunningApplication.current, options: [.activateAllWindows])
                _ = app.activate(options: [.activateAllWindows])
            },
            { AXSafe.set(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue) },
            {
                let w = window ?? mainWindow(axApp)
                if let w {
                    AXSafe.set(w, kAXMainAttribute as CFString, kCFBooleanTrue)
                    AXSafe.perform(w, kAXRaiseAction as CFString)
                }
                AXSafe.set(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            },
            { clickTitleBar(window ?? mainWindow(axApp)) },
        ]
        for step in steps {
            if isFrontmost(pid) && (window == nil || isMain(window!)) { return true }
            step()
            for _ in 0..<8 {   // up to ~400 ms
                try? await Task.sleep(nanoseconds: 50_000_000)
                if isFrontmost(pid) { break }
            }
        }
        let ok = isFrontmost(pid)
        LaunchLog.shared.event("focus", ["app": app.localizedName ?? "\(pid)", "ok": ok])
        return ok
    }

    static func isFrontmost(_ pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// Error text if keys would go to a different app than the one the agent targeted, else nil.
    static func keystrokeMismatch() -> String? {
        guard let want = intendedPID, NSRunningApplication(processIdentifier: want) != nil,
              let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != want else { return nil }
        let wantName = NSRunningApplication(processIdentifier: want)?.localizedName ?? "the target app"
        return "Keys would go to \(front.localizedName ?? "another app"), not \(wantName). Bring \(wantName) forward first (focus_window / open_app), or click inside its window."
    }

    static func mainWindow(_ axApp: AXUIElement) -> AXUIElement? {
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, attr as CFString, &v) == .success, let v { return (v as! AXUIElement) }
        }
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &v) == .success,
           let list = v as? [AXUIElement], let first = list.first { return first }
        return nil
    }

    static func isMain(_ w: AXUIElement) -> Bool {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(w, kAXMainAttribute as CFString, &v) == .success && (v as? Bool) == true
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &s) == .success else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    /// A real (tagged) click in the middle of the window's title bar: always activates.
    private static func clickTitleBar(_ w: AXUIElement?) {
        guard let w, let f = frame(w), f.width > 80 else { return }
        guard (try? Guards.shared.checkBeforeInput()) != nil else { return }
        let p = CGPoint(x: f.midX, y: f.minY + 12)
        let src = CGEventSource(stateID: .hidSystemState)
        let saved = CGEvent(source: nil)?.location
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
            e?.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
            e?.post(tap: .cghidEventTap)
        }
        if let saved {
            let m = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: saved, mouseButton: .left)
            m?.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
            m?.post(tap: .cghidEventTap)
        }
    }
}
