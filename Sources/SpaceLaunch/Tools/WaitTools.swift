import AppKit
import ApplicationServices

/// `wait_for` (A4): wait for something real instead of sleeping blindly — text or a control to
/// appear (or go away) in an app's window, the screen to finish loading, or a short fixed pause.
final class WaitTools: ToolProvider {
    private let driver: ComputerDriver
    init(driver: ComputerDriver) { self.driver = driver }

    static let maxSeconds = 10.0

    let toolDefinitions: [JSON] = [
        customTool(
            name: "wait_for",
            description: "Wait for something to happen, up to 10 s, then return as soon as it does. Actions already wait for the screen to settle, so use this only for real loads: text appearing (\"wait until the video title shows\"), a button or field appearing/disappearing, a page or app finishing loading. With text/element it polls the app's accessibility tree; with neither it waits until the screen stops changing; with only seconds it just pauses.",
            properties: [
                "text": ["type": "string", "description": "Wait until this text is visible in the app's window (case-insensitive substring of any label or value)."] as JSON,
                "element": ["type": "string", "description": "Wait until a control matching these words exists, e.g. \"button Play\", \"text field Search\", \"AXLink Sign in\" (all words must match its role/label)."] as JSON,
                "gone": ["type": "boolean", "description": "Wait until the text/element DISAPPEARS instead (a spinner, \"Loading…\", a dialog)."] as JSON,
                "app": ["type": "string", "description": "App name to watch. Default: the frontmost app."] as JSON,
                "seconds": ["type": "number", "description": "Timeout (with text/element/settle) or the pause length (alone). Max 10, default 8."] as JSON,
            ],
            required: []),
    ]

    func handles(name: String, toolset: String?) -> Bool { toolset == nil && name == "wait_for" }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        let seconds = min(Self.maxSeconds, max(0, input.double("seconds") ?? 8))
        let text = input.string("text")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let element = input.string("element")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let gone = input.bool("gone") ?? false
        let t0 = Mono.now
        func elapsed() -> String { String(format: "%.1f s", Double(Mono.since(t0)) / 1e9) }

        if text == nil && element == nil {
            if input["seconds"] != nil {
                // Plain pause.
                let deadline = t0 + UInt64(seconds * 1e9)
                while Mono.now < deadline {
                    if Guards.shared.isStopped { throw ToolError("Stopped by the user. Do not continue the task.") }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return .ok("Waited \(elapsed()).")
            }
            // Until the screen settles (a page/app load).
            let probe = Settle.begin(driver: driver)
            let r = await Settle.until(probe, navigation: true, timeout: input["seconds"] == nil ? Self.maxSeconds : seconds)
            return .ok(r.timedOut ? "The screen was still changing after \(elapsed()) (an animation or video may be playing)." : "The screen settled after \(elapsed()).")
        }

        let pid = try resolvePID(input.string("app"))
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "the app"
        let query = WaitQuery(text: text, element: element)
        let appEl = AXUIElementCreateApplication(pid)
        // Chromium/Electron only build their web AX tree once asked.
        AXSafe.set(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let deadline = t0 + UInt64(seconds * 1e9)
        var scanned = 0
        while true {
            if Guards.shared.isStopped { throw ToolError("Stopped by the user. Do not continue the task.") }
            let (found, n) = await Task.detached { Self.search(appEl, query) }.value
            scanned = n
            if found != nil && !gone {
                return .ok("Found \(found!) in \(appName) after \(elapsed()).")
            }
            if found == nil && gone {
                return .ok("Gone from \(appName) after \(elapsed()).")
            }
            if Mono.now >= deadline { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let what = text.map { "text \"\($0)\"" } ?? "element \"\(element!)\""
        throw ToolError(gone ? "Timed out after \(elapsed()): \(what) is still in \(appName)."
                             : "Timed out after \(elapsed()): \(what) never appeared in \(appName) (\(scanned) elements searched). Look at the screen to see what happened.")
    }

    private func resolvePID(_ name: String?) throws -> pid_t {
        guard let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            guard let p = NSWorkspace.shared.frontmostApplication?.processIdentifier else { throw ToolError("No frontmost app.") }
            return p
        }
        let n = name.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let a = apps.first(where: { $0.localizedName?.lowercased() == n || $0.bundleIdentifier?.lowercased() == n })
            ?? apps.first(where: { ($0.localizedName?.lowercased() ?? "").contains(n) }) {
            return a.processIdentifier
        }
        throw ToolError("\(name) isn't running.")
    }

    struct WaitQuery {
        var text: String?
        var element: String?

        /// Matches one element's role/label strings. Returns a short description on a match.
        func match(role: String, strings: [String]) -> String? {
            if let t = text?.lowercased() {
                if let s = strings.first(where: { $0.lowercased().contains(t) }) { return "\"\(s.prefix(60))\"" }
                return nil
            }
            guard let e = element?.lowercased() else { return nil }
            let roleWords = role.lowercased().replacingOccurrences(of: "ax", with: "")
            let hay = ([role.lowercased(), roleWords, Self.friendly(role)] + strings.map { $0.lowercased() }).joined(separator: " ")
            let words = e.split(whereSeparator: { $0 == " " }).map(String.init)
            guard !words.isEmpty, words.allSatisfy({ hay.contains($0) }) else { return nil }
            return "\(role) \"\((strings.first ?? "").prefix(60))\""
        }

        static func friendly(_ role: String) -> String {
            switch role {
            case "AXButton": return "button"
            case "AXTextField": return "text field textfield input"
            case "AXTextArea": return "text area textarea input"
            case "AXLink": return "link"
            case "AXCheckBox": return "checkbox check box"
            case "AXPopUpButton": return "popup pop-up menu button"
            case "AXStaticText": return "text label"
            case "AXImage": return "image"
            case "AXRadioButton": return "radio button"
            case "AXTab", "AXTabGroup": return "tab"
            case "AXMenuItem": return "menu item"
            case "AXSlider": return "slider"
            default: return ""
            }
        }
    }

    static let searchAttributes = [kAXRoleAttribute, kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute,
                                   kAXHelpAttribute, kAXPlaceholderValueAttribute, "AXIdentifier", kAXChildrenAttribute] as [CFString]

    /// Breadth-first search of the app's windows (bounded: 6000 elements, 1.5 s).
    static func search(_ app: AXUIElement, _ q: WaitQuery) -> (String?, Int) {
        AXUIElementSetMessagingTimeout(app, 0.5)
        var queue: [AXUIElement] = []
        if let w = AXRead.element(app, kAXFocusedWindowAttribute) { queue.append(w) }
        if let ws: [AXUIElement] = AXRead.value(app, kAXWindowsAttribute) {
            for w in ws where !queue.contains(where: { CFEqual($0, w) }) { queue.append(w) }
        }
        var i = 0
        let start = Mono.now
        while i < queue.count, i < 6000, Mono.since(start) < 1_500_000_000 {
            let el = queue[i]; i += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, searchAttributes as CFArray, [], &values) == .success,
                  let arr = values as? [Any], arr.count == searchAttributes.count else { continue }
            let role = arr[0] as? String ?? ""
            var strings: [String] = []
            for k in 1...6 {
                if let s = arr[k] as? String, !s.isEmpty { strings.append(s) }
            }
            if let m = q.match(role: role, strings: strings) { return (m, i) }
            if let kids = arr[7] as? [AXUIElement] { queue.append(contentsOf: kids) }
        }
        return (nil, i)
    }
}

/// `window_screenshot` (P5): the front window by itself at higher detail than a full-display
/// screenshot (small icons and text become legible). Coordinates stay in screenshot space.
final class WindowShotTools: ToolProvider {
    private let driver: ComputerDriver
    init(driver: ComputerDriver) { self.driver = driver }

    let toolDefinitions: [JSON] = [
        customTool(
            name: "window_screenshot",
            description: "Capture one app's front window by itself (even if other windows cover it) at up to 2x the detail of a normal screenshot, to read small icons, toolbar buttons and fine text. Like zoom, keep using normal screenshot coordinates for clicks: the result tells you which screenshot region the window covers and the scale to convert.",
            properties: [
                "app": ["type": "string", "description": "App name. Default: the frontmost app."] as JSON,
                "detail": ["type": "string", "enum": ["high", "max"], "description": "high (default, long edge up to 1920 px) or max (up to the model limit, 2576 px; costs more tokens)."] as JSON,
            ],
            required: []),
    ]

    func handles(name: String, toolset: String?) -> Bool { toolset == nil && name == "window_screenshot" }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        var pid: pid_t?
        if let n = input.string("app")?.lowercased(), !n.isEmpty {
            let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            guard let a = apps.first(where: { $0.localizedName?.lowercased() == n }) ?? apps.first(where: { ($0.localizedName?.lowercased() ?? "").contains(n) })
            else { throw ToolError("\(input.string("app")!) isn't running.") }
            pid = a.processIdentifier
        }
        let cap = try await driver.captureWindow(pid: pid, maxLongEdge: input.string("detail") == "max" ? ComputerDriver.modelMaxLongEdge : 1920)
        return .image(cap.jpeg, note: Self.note(cap, driver: driver))
    }

    /// Explains how the window image maps to screenshot coordinates.
    static func note(_ cap: ComputerDriver.WindowCapture, driver: ComputerDriver) -> String {
        let name = "\(cap.app.isEmpty ? "App" : cap.app) window\(cap.title.isEmpty ? "" : " \"\(cap.title.prefix(60))\"")"
        let size = "\(Int(cap.imageSize.width))x\(Int(cap.imageSize.height)) px"
        guard let r = driver.globalRectToScreenshot(cap.frame) else {
            return "\(name), \(size). It is on another display than the screenshots, so its pixels can't be clicked by coordinate; use ax_snapshot/ax_press or bring it to the screenshot display."
        }
        let t = driver.windowToScreenshot(cap)
        return "\(name), \(size). It covers screenshot region [\(Int(r.minX)), \(Int(r.minY)), \(Int(r.maxX)), \(Int(r.maxY))]. "
            + "To click something you see at (ix, iy) in this image, use screenshot coordinates x = \(fmt(t.ox)) + ix × \(fmt3(t.kx)), y = \(fmt(t.oy)) + iy × \(fmt3(t.ky))."
    }

    private static func fmt(_ v: CGFloat) -> String { String(Int(v.rounded())) }
    private static func fmt3(_ v: CGFloat) -> String { String(format: "%.3f", Double(v)) }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
