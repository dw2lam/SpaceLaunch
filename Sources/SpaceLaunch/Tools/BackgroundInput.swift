import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin

/// Input for apps that are NOT frontmost, without moving the user's pointer or stealing focus.
///  - Phase 1 (public API): AX actions on elements; `CGEvent.postToPid` for keys and typing.
///  - Phase 2 (private SkyLight, via dlsym): `SLEventPostToPid` for clicks (Chromium only accepts
///    clicks that come through this channel, plus an off-screen "primer" click for its
///    user-activation gate), and yabai's `SLPSPostEventRecordTo` records to make a window key
///    inside its app without raising it or activating the app (AppKit routes keys to the key window).
enum BackgroundInput {
    // MARK: SkyLight (private)

    private static let skyLight: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private typealias PostToPidFn = @convention(c) (pid_t, CGEvent) -> Void
    private typealias PostRecordFn = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>) -> Int32
    private typealias GetPSNFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> OSStatus
    private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private static let slPostToPid: PostToPidFn? = sym("SLEventPostToPid", in: skyLight)
    private static let slpsPostEventRecordTo: PostRecordFn? = sym("SLPSPostEventRecordTo", in: skyLight)
    private static let getProcessForPID: GetPSNFn? = sym("GetProcessForPID", in: UnsafeMutableRawPointer(bitPattern: -2))   // RTLD_DEFAULT
    private static let axGetWindow: AXGetWindowFn? = sym("_AXUIElementGetWindow", in: UnsafeMutableRawPointer(bitPattern: -2))

    private static func sym<T>(_ name: String, in handle: UnsafeMutableRawPointer?) -> T? {
        guard let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    /// Which private pieces resolved on this macOS.
    static var capabilities: [String: Bool] {
        ["SLEventPostToPid": slPostToPid != nil, "SLPSPostEventRecordTo": slpsPostEventRecordTo != nil,
         "GetProcessForPID": getProcessForPID != nil, "_AXUIElementGetWindow": axGetWindow != nil]
    }

    enum Route: String { case skylight, publicAPI = "public" }

    /// Posts one event to a process. SkyLight when available (Chromium trusts it), else the public API.
    static func post(_ e: CGEvent, to pid: pid_t, route: Route? = nil) -> Route {
        e.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
        Guards.shared.noteSyntheticEvent()
        let useSky = (route ?? .skylight) == .skylight && slPostToPid != nil
        if useSky { slPostToPid!(pid, e); return .skylight }
        e.postToPid(pid)
        return .publicAPI
    }

    /// CGWindowID for an AX window element (private `_AXUIElementGetWindow`), else nil.
    static func windowID(of w: AXUIElement) -> CGWindowID? {
        guard let f = axGetWindow else { return nil }
        var id: CGWindowID = 0
        return f(w, &id) == .success && id != 0 ? id : nil
    }

    /// Makes `windowID` the key window inside its app WITHOUT raising it or activating the app
    /// (yabai's synthesized event records). Keys posted to the pid then reach that window.
    @discardableResult
    static func makeKeyWindow(pid: pid_t, windowID: CGWindowID) -> Bool {
        guard let post = slpsPostEventRecordTo, let getPSN = getProcessForPID else { return false }
        var psn = [UInt32](repeating: 0, count: 2)   // ProcessSerialNumber {high, low}
        let st = psn.withUnsafeMutableBytes { getPSN(pid, $0.baseAddress!) }
        guard st == noErr else { return false }
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x3a] = 0x10
        withUnsafeBytes(of: windowID.littleEndian) { for (i, b) in $0.enumerated() { bytes[0x3c + i] = b } }
        for off in [0x14, 0x1c, 0x24, 0x2c] {
            bytes[off] = 0x80; bytes[off + 1] = 0x84; bytes[off + 2] = 0x2e; bytes[off + 3] = 0xc1
        }
        var ok = true
        for kind: UInt8 in [0x01, 0x02] {
            bytes[0x08] = kind
            let r = psn.withUnsafeMutableBytes { p in bytes.withUnsafeMutableBufferPointer { post(p.baseAddress!, $0.baseAddress!) } }
            ok = ok && r == 0
        }
        return ok
    }

    // MARK: mouse

    /// Clicks at a GLOBAL point (top-left origin, points) inside a window of `pid`, without moving
    /// the pointer. `primer` sends Chromium's user-activation decoy click at (-1,-1) first.
    @discardableResult
    static func click(pid: pid_t, at p: CGPoint, windowID: CGWindowID?, button: CGMouseButton = .left, count: Int = 1,
                      primer: Bool = false, route: Route? = nil) -> Route {
        // Recipe (cua-driver, verified on macOS 27): tell the target's AppKit it is active (focus
        // record to that process only; WindowServer's front app is untouched), then post a
        // mouseMoved primer and the down/up pairs, each stamped with the window-local point
        // (CGEventSetWindowLocation), the window-routing fields (51/91/92), the target pid (40) and
        // one click-group id (58). AppKit hit-tests the window-local stamp: without it the click
        // never reaches the control. Afterwards the target is told it's inactive again.
        let src = CGEventSource(stateID: .privateState)
        let (downT, upT): (CGEventType, CGEventType) = switch button {
        case .right: (.rightMouseDown, .rightMouseUp)
        case .center: (.otherMouseDown, .otherMouseUp)
        default: (.leftMouseDown, .leftMouseUp)
        }
        let buttonNumber: Int64 = switch button { case .right: 1; case .center: 2; default: 0 }
        let origin = windowID.flatMap(windowOrigin)
        let activated = windowID.map { postFocusRecord(pid: pid, windowID: $0, activate: true) } ?? false
        if activated { usleep(50_000) }
        let group = Int64.random(in: 1...Int64(Int32.max))
        var used: Route = .publicAPI
        func send(_ type: CGEventType, _ at: CGPoint, clickState: Int64, subtype: Int64, buttonNo: Int64) {
            guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: at, mouseButton: button) else { return }
            e.setIntegerValueField(.mouseEventClickState, value: clickState)
            if let origin, let setLoc = cgEventSetWindowLocation {
                let local = at.x < 0 ? at : CGPoint(x: at.x - origin.x, y: at.y - origin.y)
                setLoc(e, local.x, local.y)
            }
            if let windowID {
                setField(e, 1, clickState)
                setField(e, 3, buttonNo)
                setField(e, 7, subtype)
                setField(e, 51, Int64(windowID))
                setField(e, 58, group)
                setField(e, 91, Int64(windowID))
                setField(e, 92, Int64(windowID))
            }
            setField(e, 40, Int64(pid))
            used = post(e, to: pid, route: route)
        }
        send(.mouseMoved, p, clickState: 0, subtype: 0, buttonNo: 0)
        usleep(15_000)
        if primer {
            send(downT, CGPoint(x: -1, y: -1), clickState: 1, subtype: 3, buttonNo: buttonNumber)
            send(upT, CGPoint(x: -1, y: -1), clickState: 1, subtype: 3, buttonNo: buttonNumber)
            usleep(100_000)
        }
        for n in 1...max(1, min(count, 3)) {
            send(downT, p, clickState: Int64(n), subtype: primer ? 3 : 0, buttonNo: buttonNumber)
            usleep(primer ? 1_000 : 30_000)
            send(upT, p, clickState: Int64(n), subtype: primer ? 3 : 0, buttonNo: buttonNumber)
            if n < count { usleep(80_000) }
        }
        if activated, let windowID, !Focus.isFrontmost(pid) {
            // Hand AppKit's "active" belief back so the app doesn't think it's in front.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { _ = postFocusRecord(pid: pid, windowID: windowID, activate: false) }
        }
        return used
    }

    private typealias SetWindowLocationFn = @convention(c) (CGEvent, Double, Double) -> Void
    private typealias SetIntFieldFn = @convention(c) (CGEvent, UInt32, Int64) -> Void
    private static let cgEventSetWindowLocation: SetWindowLocationFn? = sym("CGEventSetWindowLocation", in: skyLight)
        ?? sym("CGEventSetWindowLocation", in: UnsafeMutableRawPointer(bitPattern: -2))
    private static let slSetIntField: SetIntFieldFn? = sym("SLEventSetIntegerValueField", in: skyLight)

    private static func setField(_ e: CGEvent, _ field: UInt32, _ v: Int64) {
        if let f = slSetIntField { f(e, field, v) }
        else if let cf = CGEventField(rawValue: field) { e.setIntegerValueField(cf, value: v) }
    }

    /// Top-left of a window in global points (window-server bounds).
    static func windowOrigin(_ wid: CGWindowID) -> CGPoint? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]],
              let b = list.first?[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        return CGPoint(x: b["X"] ?? 0, y: b["Y"] ?? 0)
    }

    /// AppKit's application-activated / -deactivated record (type 0x0d, subtype at 0x8a), posted to
    /// ONE process: it changes what that app believes (NSApp.isActive), not which app is in front.
    @discardableResult
    static func postFocusRecord(pid: pid_t, windowID: CGWindowID, activate: Bool) -> Bool {
        guard let post = slpsPostEventRecordTo, let getPSN = getProcessForPID else { return false }
        var psn = [UInt32](repeating: 0, count: 2)
        guard psn.withUnsafeMutableBytes({ getPSN(pid, $0.baseAddress!) }) == noErr else { return false }
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x08] = 0x0d
        bytes[0x8a] = activate ? 0x01 : 0x02
        withUnsafeBytes(of: windowID.littleEndian) { for (i, b) in $0.enumerated() { bytes[0x3c + i] = b } }
        let r = psn.withUnsafeMutableBytes { p in bytes.withUnsafeMutableBufferPointer { post(p.baseAddress!, $0.baseAddress!) } }
        return r == 0
    }

    // MARK: keyboard

    struct Combo: Equatable { let code: CGKeyCode; let flags: CGEventFlags }

    static let keyCodes: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G,
        "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N,
        "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U,
        "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6,
        "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "return": kVK_Return, "enter": kVK_Return, "kp_enter": kVK_ANSI_KeypadEnter, "tab": kVK_Tab, "space": kVK_Space,
        "escape": kVK_Escape, "esc": kVK_Escape, "delete": kVK_Delete, "backspace": kVK_Delete, "forward_delete": kVK_ForwardDelete,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "page_up": kVK_PageUp, "pagedown": kVK_PageDown, "page_down": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8,
        "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        "-": kVK_ANSI_Minus, "minus": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "equal": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, "comma": kVK_ANSI_Comma,
        ".": kVK_ANSI_Period, "period": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "slash": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash,
        "`": kVK_ANSI_Grave,
    ]

    /// Parses "cmd+shift+t", "Return", "ctrl+a backspace" (space-separated sequence).
    static func parseKeys(_ text: String) throws -> [Combo] {
        var out: [Combo] = []
        for raw in text.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
            let parts = raw.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            var flags: CGEventFlags = []
            var key: String?
            for (i, p) in parts.enumerated() {
                let isLast = i == parts.count - 1
                let mods: [String: CGEventFlags] = ["cmd": .maskCommand, "command": .maskCommand, "super": .maskCommand,
                                                    "meta": .maskCommand, "shift": .maskShift, "alt": .maskAlternate,
                                                    "option": .maskAlternate, "opt": .maskAlternate, "ctrl": .maskControl,
                                                    "control": .maskControl, "fn": .maskSecondaryFn]
                if !isLast, let m = mods[p] { flags.insert(m); continue }
                key = p.isEmpty ? "+" : p   // "cmd++"
            }
            if key == "+" { key = "="; flags.insert(.maskShift) }
            guard let k = key, let code = keyCodes[k] else { throw ToolError("Unknown key \"\(raw)\".") }
            if ["up", "down", "left", "right", "home", "end", "pageup", "pagedown", "page_up", "page_down", "forward_delete"].contains(k) {
                flags.insert(.maskSecondaryFn)
                if ["up", "down", "left", "right"].contains(k) { flags.insert(.maskNumericPad) }
            }
            out.append(Combo(code: CGKeyCode(code), flags: flags))
        }
        if out.isEmpty { throw ToolError("No keys given.") }
        return out
    }

    /// Sends key combos to `pid` only (never to whatever is frontmost).
    static func keys(_ combos: [Combo], to pid: pid_t) {
        let src = CGEventSource(stateID: .privateState)
        for c in combos {
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: c.code, keyDown: down) else { continue }
                e.flags = c.flags
                _ = post(e, to: pid, route: .publicAPI)
                usleep(4_000)
            }
            usleep(12_000)
        }
    }

    /// Types text into `pid` as unicode key events (chunks of ≤ 16 UTF-16 units).
    static func type(_ text: String, to pid: pid_t) {
        let src = CGEventSource(stateID: .privateState)
        var units = Array(text.utf16)
        while !units.isEmpty {
            // Newlines as Return so multi-line fields and chats behave.
            if units[0] == 10 || units[0] == 13 {
                keys([Combo(code: CGKeyCode(kVK_Return), flags: [])], to: pid)
                units.removeFirst()
                continue
            }
            var n = 0
            while n < units.count, n < 16, units[n] != 10, units[n] != 13 { n += 1 }
            // Don't split a surrogate pair.
            if n < units.count, n > 0, UTF16.isLeadSurrogate(units[n - 1]) { n -= 1 }
            let chunk = Array(units.prefix(n))
            units.removeFirst(n)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                chunk.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                _ = post(e, to: pid, route: .publicAPI)
            }
            usleep(6_000)
        }
    }

    // MARK: AX element search (works for background and occluded windows)

    struct Found { let element: AXUIElement; let label: String; let role: String; let frame: CGRect?; let actions: [String] }

    /// Finds the best element in the app whose title/description/help/identifier/value matches `query`.
    static func findElement(pid: pid_t, query: String, window: AXUIElement? = nil, limit: Int = 4000) -> Found? {
        let q = query.lowercased()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let roots: [AXUIElement] = window.map { [$0] } ?? ((DesktopMap.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [])
        var best: (Found, Int)?
        var queue = roots.map { ($0, 0) }
        var seen = 0
        while !queue.isEmpty, seen < limit {
            let (e, depth) = queue.removeFirst()
            seen += 1
            let role = DesktopMap.role(e)
            let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, "AXIdentifier", kAXValueAttribute]
                .compactMap { DesktopMap.attr(e, $0) as? String }.filter { !$0.isEmpty }
            if let l = labels.first(where: { $0.lowercased().contains(q) }) {
                var names: CFArray?
                AXUIElementCopyActionNames(e, &names)
                let actions = (names as? [String]) ?? []
                var score = l.lowercased() == q ? 100 : (l.lowercased().hasPrefix(q) ? 60 : 30)
                if actions.contains(kAXPressAction) { score += 25 }
                if ["AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXTab", "AXPopUpButton"].contains(role) { score += 15 }
                score -= depth / 4
                if best == nil || score > best!.1 {
                    best = (Found(element: e, label: l, role: role, frame: Focus.frame(e), actions: actions), score)
                }
            }
            if depth < 40 { queue += DesktopMap.children(e).map { ($0, depth + 1) } }
        }
        return best?.0
    }

    /// Chrome-family browsers and Electron apps (their renderers need the primer click).
    static func isChromium(_ app: NSRunningApplication) -> Bool {
        let ids: Set<String> = ["com.google.Chrome", "com.google.Chrome.canary", "com.microsoft.edgemac", "com.brave.Browser",
                                "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera"]
        if ids.contains(app.bundleIdentifier ?? "") { return true }
        guard let u = app.bundleURL else { return false }
        return FileManager.default.fileExists(atPath: u.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
    }

    /// The app's window whose title contains `title` (or its main/first window).
    static func window(pid: pid_t, title: String?) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let wins = (DesktopMap.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        if let t = title?.lowercased(), !t.isEmpty {
            return wins.first { ((DesktopMap.attr($0, kAXTitleAttribute) as? String) ?? "").lowercased().contains(t) }
        }
        return Focus.mainWindow(app) ?? wins.first
    }
}

/// background_click / background_key / background_type: act on an app that is NOT frontmost,
/// without moving the pointer or changing focus. The user can keep working meanwhile.
final class BackgroundInputTools: ToolProvider {
    init() {}

    let toolDefinitions: [JSON] = [
        customTool(
            name: "background_click",
            description: "Click in an app WITHOUT bringing it forward or moving the user's pointer (it can stay behind other windows, on another display, or on the virtual display). Target either `element` (text of a button/link/field: its title, description, tooltip or identifier; pressed through Accessibility) or `x`,`y` in points relative to the window's top-left corner (as in a capture_window image). Chromium/Electron get a trusted click.",
            properties: [
                "app": ["type": "string", "description": "App name or bundle id."] as JSON,
                "element": ["type": "string", "description": "Text identifying the element to press."] as JSON,
                "x": ["type": "number", "description": "Window-relative x in points."] as JSON,
                "y": ["type": "number", "description": "Window-relative y in points."] as JSON,
                "window": ["type": "string", "description": "Part of the window title (default: the app's main window)."] as JSON,
                "button": ["type": "string", "enum": ["left", "right"]] as JSON,
                "count": ["type": "integer", "description": "1 = click, 2 = double-click."] as JSON,
            ],
            required: ["app"]),
        customTool(
            name: "background_key",
            description: "Press keys in an app WITHOUT bringing it forward, e.g. \"cmd+r\", \"space\", \"k\", \"cmd+shift+t\" (space-separated for a sequence). Goes only to that app's key window, never to the frontmost app.",
            properties: [
                "app": ["type": "string"] as JSON,
                "keys": ["type": "string"] as JSON,
                "window": ["type": "string", "description": "Part of the window title to receive the keys (made key without raising it)."] as JSON,
            ],
            required: ["app", "keys"]),
        customTool(
            name: "background_type",
            description: "Type text into an app WITHOUT bringing it forward: it goes to the focused field of that app's key window (or `element`, focused first through Accessibility). Newlines press Return.",
            properties: [
                "app": ["type": "string"] as JSON,
                "text": ["type": "string"] as JSON,
                "element": ["type": "string", "description": "Optional text field to focus first (its label, placeholder or identifier)."] as JSON,
                "window": ["type": "string"] as JSON,
            ],
            required: ["app", "text"]),
    ]

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && ["background_click", "background_key", "background_type"].contains(name)
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        guard let q = input.string("app"), let app = FocusTools.runningApp(q) else {
            throw ToolError("\(input.string("app") ?? "That app") isn't running. Open it first (open_app; it can be sent to the virtual display).")
        }
        try Guards.shared.checkBeforeInput()
        let pid = app.processIdentifier
        let name_ = app.localizedName ?? q
        let win = BackgroundInput.window(pid: pid, title: input.string("window"))
        if input.string("window") != nil && win == nil { throw ToolError("\(name_) has no window titled like \"\(input.string("window")!)\".") }
        let wid = win.flatMap(BackgroundInput.windowID)
        let note = Focus.isFrontmost(pid) ? "" : " (in the background; \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app") stays frontmost)"
        switch name {
        case "background_click":
            if let el = input.string("element"), !el.isEmpty {
                guard let f = BackgroundInput.findElement(pid: pid, query: el, window: win) else {
                    throw ToolError("No element matching \"\(el)\" in \(name_). Try ax_snapshot or capture_window, or x/y.")
                }
                if input.string("button") != "right", (input.int("count") ?? 1) == 1, f.actions.contains(kAXPressAction),
                   AXSafe.perform(f.element, kAXPressAction as CFString) == .success {
                    UndoLog.shared.notePress(label: f.label, role: f.role, pid: pid)
                    return .ok("Pressed \(f.role) \"\(f.label)\" in \(name_) via Accessibility\(note).")
                }
                guard let fr = f.frame, fr.width > 0 else { throw ToolError("\"\(f.label)\" has no on-screen frame and no press action.") }
                let used = BackgroundInput.click(pid: pid, at: CGPoint(x: fr.midX, y: fr.midY), windowID: wid,
                                                 button: input.string("button") == "right" ? .right : .left,
                                                 count: input.int("count") ?? 1, primer: BackgroundInput.isChromium(app))
                UndoLog.shared.notePress(label: f.label, role: f.role, pid: pid)
                return .ok("Clicked \(f.role) \"\(f.label)\" in \(name_) at its center (\(used.rawValue) event)\(note).")
            }
            guard let x = input.double("x"), let y = input.double("y") else { throw ToolError("Give `element`, or `x` and `y`.") }
            guard let w = win, let wf = Focus.frame(w) else { throw ToolError("\(name_) has no window to click in.") }
            guard x >= 0, y >= 0, x <= wf.width, y <= wf.height else {
                throw ToolError("(\(Int(x)),\(Int(y))) is outside the window (\(Int(wf.width))x\(Int(wf.height)) points).")
            }
            let used = BackgroundInput.click(pid: pid, at: CGPoint(x: wf.minX + x, y: wf.minY + y), windowID: wid,
                                             button: input.string("button") == "right" ? .right : .left,
                                             count: input.int("count") ?? 1, primer: BackgroundInput.isChromium(app))
            return .ok("Clicked \(name_) at (\(Int(x)),\(Int(y))) in its window (\(used.rawValue) event)\(note). Check the effect with capture_window.")
        case "background_key":
            let combos = try BackgroundInput.parseKeys(input.string("keys") ?? "")
            if let wid { BackgroundInput.makeKeyWindow(pid: pid, windowID: wid) }
            UndoLog.shared.willSendKeys(input.string("keys") ?? "", to: pid)
            BackgroundInput.keys(combos, to: pid)
            return .ok("Sent \(input.string("keys") ?? "") to \(name_)\(note).")
        case "background_type":
            guard let text = input.string("text") else { throw ToolError("Missing `text`.") }
            if let el = input.string("element"), !el.isEmpty {
                guard let f = BackgroundInput.findElement(pid: pid, query: el, window: win) else {
                    throw ToolError("No field matching \"\(el)\" in \(name_).")
                }
                AXSafe.set(f.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            if let wid { BackgroundInput.makeKeyWindow(pid: pid, windowID: wid) }
            BackgroundInput.type(text, to: pid)
            UndoLog.shared.record(kind: .typed, pid: pid, detail: "typed \(text.count) characters", inverse: .keys("cmd+z"))
            return .ok("Typed \(text.count) characters into \(name_)\(note).")
        default:
            throw ToolError("Unknown tool \(name)")
        }
    }
}
