import AppKit
import ApplicationServices
import CoreGraphics

/// A live map of the desktop, attached to every request so the agent knows what's open and where:
///  - Now Playing (system-wide MediaRemote: Spotify, Music, a YouTube tab…), first
///  - displays: names, sizes, arrangement, which one has the notch and the pointer
///  - the frontmost app and window, its display, and whether keyboard focus is in a text field
///  - every app window, front to back: which display, this Space / another Space / minimized
///  - browser tabs (Chrome, Safari, Arc, Edge, Brave, …) per window, with the active one marked
/// Built from window-server info and Accessibility; no clicks, no screenshots, target < 150 ms.
enum DesktopMap {
    static func describe() -> String {
        var out: [String] = ["<desktop>"]
        let np = NowPlaying.shared
        np.start()   // idempotent
        var live = np.isLive
        if !live && !Thread.isMainThread && np.updates == 0 && np.lastError == nil {
            // First map after launch: the stream answers in ~0.2 s.
            for _ in 0..<10 where !np.isLive { usleep(50_000) }
            live = np.isLive
        }
        let nowPlaying = live ? np.latest : nil
        let screens = NSScreen.screens

        // Browser tabs (read once; also used to place Now Playing in a tab).
        let regular = Dictionary(NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        var tabLines: [String] = []
        var playingTab: String?
        let playingKey = nowPlaying.map { normalized($0.title) }
        for app in regular.values.sorted(by: { ($0.localizedName ?? "") < ($1.localizedName ?? "") })
        where browserIDs.contains(app.bundleIdentifier ?? "") {
            let tabs = browserTabs(pid: app.processIdentifier)
            guard !tabs.isEmpty else { continue }
            let isPlayer = nowPlaying.map { $0.bundleID == app.bundleIdentifier || $0.parentBundleID == app.bundleIdentifier
                || $0.pid == app.processIdentifier } ?? false
            tabLines.append("\(app.localizedName ?? "Browser") tabs:")
            for (wi, win) in tabs.enumerated() {
                let list = win.tabs.prefix(25).map { t -> String in
                    var s = (t.selected ? "▶ " : "") + "\"\(String(t.title.prefix(70)))\""
                    if isPlayer, let k = playingKey, !k.isEmpty, normalized(t.title).contains(k) {
                        s += " ♪"
                        if playingTab == nil { playingTab = "tab \"\(String(t.title.prefix(60)))\" in window \(wi + 1)" }
                    }
                    return s
                }
                tabLines.append("  window \(wi + 1) \"\(String(win.title.prefix(60)))\": " + list.joined(separator: ", ")
                                + (win.tabs.count > 25 ? " (+\(win.tabs.count - 25) more)" : ""))
            }
        }

        // Now Playing first.
        if let i = nowPlaying {
            out.append("Now Playing: " + NowPlaying.describe(i, where_: playingTab))
        } else if live {
            out.append("Now Playing: nothing (no app reports playing or paused media)")
        } else if !Thread.isMainThread {
            // Fallback: AppleScript players (never on the main thread: Apple events block).
            let media = MediaState.lines()
            if !media.isEmpty { out.append("Media players: " + media.joined(separator: "; ")) }
        }

        // Displays.
        let mouse = NSEvent.mouseLocation
        for (i, s) in screens.enumerated() {
            let f = s.frame
            var tags: [String] = []
            if i == 0 { tags.append("main") }
            if s.safeAreaInsets.top > 0 { tags.append("built-in, has the notch") }
            if f.contains(mouse) { tags.append("pointer is here") }
            if let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
               id == VirtualDisplay.currentDisplayID { tags.append("SpaceLaunch's hidden virtual display") }
            out.append("Display \(i + 1): \(s.localizedName) \(Int(f.width))x\(Int(f.height)) at (\(Int(f.minX)),\(Int(f.minY)))"
                       + (tags.isEmpty ? "" : " [\(tags.joined(separator: ", "))]"))
        }
        if screens.count > 1 { out.append("(Arrangement uses macOS coordinates: y grows upward.)") }

        // Frontmost app, its focused window + display, and keyboard focus.
        if let front = NSWorkspace.shared.frontmostApplication {
            out.append(frontLine(front, screens: screens))
        }

        // Windows, front to back (normal layer only).
        let opts: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        let info = (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
        var lines: [String] = []
        var perApp: [pid_t: Int] = [:]
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, let app = regular[pid],
                  app.bundleIdentifier != Bundle.main.bundleIdentifier,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (b["Width"] ?? 0) > 120, (b["Height"] ?? 0) > 80 else { continue }
            let title = (w[kCGWindowName as String] as? String) ?? ""
            let onscreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? false
            if title.isEmpty && !onscreen { continue }   // offscreen helper surfaces
            perApp[pid, default: 0] += 1
            if perApp[pid]! > 6 { continue }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            let where_ = onscreen ? "on screen, display \(displayIndex(quartzRect: rect, screens: screens))" : "another Space or minimized"
            lines.append("- \(app.localizedName ?? "?"): \"\(title.isEmpty ? "(untitled)" : String(title.prefix(90)))\" — \(where_)")
            if lines.count >= 30 { break }
        }
        if !lines.isEmpty {
            out.append("Windows, front to back:")
            out += lines
        }
        let windowless = regular.values.filter { perApp[$0.processIdentifier] == nil && !$0.isHidden }
            .compactMap(\.localizedName).sorted()
        if !windowless.isEmpty { out.append("Running with no open window: " + windowless.joined(separator: ", ")) }
        let hidden = regular.values.filter(\.isHidden).compactMap(\.localizedName).sorted()
        if !hidden.isEmpty { out.append("Hidden apps: " + hidden.joined(separator: ", ")) }

        out += tabLines
        if let undo = UndoLog.shared.mapLine() { out.append(undo) }
        out.append("Chrome bridge: \(BridgeServer.shared.summary)")
        out.append("Note: a paused player still has its track loaded: \"play\" resumes it. now_playing controls the Now Playing app directly (even in the background); media_key hits whichever player macOS last treated as now playing. To control a different player, go to it (focus_tab / focus_window) and use its own control (YouTube: the k key).")
        out.append("</desktop>")
        return out.joined(separator: "\n")
    }

    /// "Frontmost app: Chrome — window "YouTube" on display 1; keyboard focus: in a text field (AXTextField "Search")".
    static func frontLine(_ front: NSRunningApplication, screens: [NSScreen]) -> String {
        var s = "Frontmost app: \(front.localizedName ?? "?")"
        guard AXIsProcessTrusted() else { return s }
        let ax = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.15)
        if let w = attr(ax, kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() {
            let win = w as! AXUIElement
            let title = (attr(win, kAXTitleAttribute) as? String) ?? ""
            s += " — window \"\(title.isEmpty ? "(untitled)" : String(title.prefix(80)))\""
            if let f = Focus.frame(win) { s += " on display \(displayIndex(quartzRect: f, screens: screens))" }
        } else {
            s += " — no focused window"
        }
        s += "; keyboard focus: " + keyboardFocusText(ax)
        return s
    }

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"]

    /// Whether keyboard focus is in an editable text element of `appEl`.
    static func keyboardFocusText(_ appEl: AXUIElement) -> String {
        guard let f = attr(appEl, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else {
            return "unknown (no focused element reported)"
        }
        let el = f as! AXUIElement
        let r = role(el)
        let sub = (attr(el, kAXSubroleAttribute) as? String) ?? ""
        var editable = textRoles.contains(r) || sub == "AXSearchField" || sub == "AXSecureTextField"
        if !editable, r == "AXWebArea" || r == "AXGroup" {
            // contenteditable areas in web views (Gmail compose, Docs…).
            if let e = attr(el, "AXEditableAncestor"), CFGetTypeID(e) == AXUIElementGetTypeID() { editable = true }
        }
        let label = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute]
            .lazy.compactMap { attr(el, $0) as? String }.first { !$0.isEmpty } ?? ""
        let what = "\(r)\(label.isEmpty ? "" : " \"\(String(label.prefix(40)))\"")"
        return editable ? "in a text field (\(what)) — typing goes there" : "not in a text field (\(what))"
    }

    static let browserIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.apple.Safari", "company.thebrowser.Browser",
        "com.microsoft.edgemac", "com.brave.Browser", "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]

    static func displayIndex(quartzRect r: CGRect, screens: [NSScreen]) -> Int {
        // Quartz (top-left origin) → Cocoa (bottom-left origin of the main screen).
        let mainH = screens.first?.frame.height ?? 0
        let center = CGPoint(x: r.midX, y: mainH - r.midY)
        return (screens.firstIndex { $0.frame.contains(center) } ?? 0) + 1
    }

    static func normalized(_ s: String) -> String {
        s.lowercased().folding(options: [.diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: AX helpers

    static func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    static func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
    static func role(_ e: AXUIElement) -> String { (attr(e, kAXRoleAttribute) as? String) ?? "" }

    struct Tab { let title: String; let selected: Bool; let element: AXUIElement }
    struct BrowserWindow { let title: String; let element: AXUIElement; let tabs: [Tab] }

    /// Tabs per window, read from each window's tab strip (never descends into web pages).
    static func browserTabs(pid: pid_t) -> [BrowserWindow] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.6)
        // Chromium exposes its native tab strip without AXEnhancedUserInterface (which breaks
        // window managers' window moves); AXManualAccessibility is the harmless switch.
        AXSafe.set(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if enhancedPIDs.withLock({ $0.contains(pid) }) {
            AXSafe.set(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        var out = readTabs(app)
        if !out.isEmpty && out.allSatisfy({ $0.tabs.isEmpty }) && triedEnhanced.withLock({ $0.insert(pid).inserted }) {
            // Some Chromium builds only expose the tab strip with the enhanced-UI switch (tried once per pid).
            AXSafe.set(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            usleep(150_000)
            out = readTabs(app)
            if out.contains(where: { !$0.tabs.isEmpty }) { enhancedPIDs.withLock { _ = $0.insert(pid) } }
        }
        // A window with one tab often has no tab bar (Safari hides it): the window IS its one tab.
        return out.map { w in
            guard w.tabs.isEmpty, !w.title.isEmpty else { return w }
            return BrowserWindow(title: w.title, element: w.element, tabs: [Tab(title: w.title, selected: true, element: w.element)])
        }
    }
    private static let enhancedPIDs = DMLocked<Set<pid_t>>([])
    private static let triedEnhanced = DMLocked<Set<pid_t>>([])

    private static func readTabs(_ app: AXUIElement) -> [BrowserWindow] {
        let windows = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var out: [BrowserWindow] = []
        for w in windows.prefix(8) {
            let title = (attr(w, kAXTitleAttribute) as? String) ?? ""
            out.append(BrowserWindow(title: title, element: w, tabs: tabs(in: w)))
        }
        return out
    }

    static func tabs(in w: AXUIElement) -> [Tab] {
        var tabs: [Tab] = []
        var queue: [(AXUIElement, Int)] = [(w, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 500 {
            let (e, depth) = queue.removeFirst()
            visited += 1
            let r = role(e)
            if r == "AXWebArea" { continue }
            if r == "AXTabGroup" {
                for t in children(e) {
                    let tr = role(t)
                    guard tr == "AXRadioButton" || tr == "AXTab" else { continue }
                    let tt = (attr(t, kAXTitleAttribute) as? String) ?? (attr(t, kAXDescriptionAttribute) as? String) ?? ""
                    guard !tt.isEmpty else { continue }
                    tabs.append(Tab(title: tt, selected: isSelected(t), element: t))
                }
                if !tabs.isEmpty { break }
            }
            if depth < 9 { queue += children(e).map { ($0, depth + 1) } }
        }
        return tabs
    }

    static func isSelected(_ tab: AXUIElement) -> Bool {
        ((attr(tab, kAXValueAttribute) as? NSNumber)?.boolValue ?? false)
            || ((attr(tab, kAXSelectedAttribute) as? NSNumber)?.boolValue ?? false)
    }

    // MARK: focus_tab logic (pure parts are unit-tested)

    struct TabMatch { let pid: pid_t; let windowIndex: Int; let window: BrowserWindow; let tab: Tab; let score: Int }

    /// Ranks tabs for a query: exact title > title prefix > word match > substring; ties prefer the
    /// already-selected tab, then the front window.
    static func rankTabs(query: String, in windows: [(pid: pid_t, windows: [BrowserWindow])]) -> [TabMatch] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        let nq = normalized(query)
        guard !q.isEmpty else { return [] }
        var out: [TabMatch] = []
        for (pid, wins) in windows {
            for (wi, w) in wins.enumerated() {
                for t in w.tabs {
                    let tl = t.title.lowercased()
                    var score = 0
                    if tl == q { score = 400 }
                    else if tl.hasPrefix(q) { score = 300 }
                    else if !nq.isEmpty, (" " + normalized(t.title) + " ").contains(" " + nq + " ") { score = 200 }
                    else if tl.contains(q) || (!nq.isEmpty && normalized(t.title).contains(nq)) { score = 100 }
                    guard score > 0 else { continue }
                    if t.selected { score += 20 }
                    score -= min(wi, 10)
                    out.append(TabMatch(pid: pid, windowIndex: wi, window: w, tab: t, score: score))
                }
            }
        }
        return out.sorted { $0.score > $1.score }
    }

    /// Re-reads the window's tab strip: is a tab with this title the selected one now?
    static func verifySelected(title: String, in window: AXUIElement) -> Bool {
        let now = tabs(in: window)
        if let t = now.first(where: { $0.title == title }) { return t.selected }
        // Some browsers drop the tab list for a moment while switching: fall back to the window title.
        let wt = (attr(window, kAXTitleAttribute) as? String) ?? ""
        return !wt.isEmpty && (wt.hasPrefix(title) || title.hasPrefix(wt))
    }
}

/// focus_window / focus_tab: jump straight to a specific window or browser tab, on any display or
/// Space. Both VERIFY the result (macOS treats activation as a request) and error out otherwise.
final class FocusTools: ToolProvider {
    init() {}

    let toolDefinitions: [JSON] = [
        customTool(
            name: "focus_tab",
            description: "Switch a browser straight to the tab whose title contains `title` (case-insensitive) and bring that window to the front, wherever it is. Verified: returns an error if the tab or window didn't come forward. Faster and more reliable than clicking. The <desktop> map lists the open tabs (♪ = the tab playing media).",
            properties: [
                "title": ["type": "string", "description": "Part of the tab's title, e.g. \"YouTube\"."] as JSON,
                "app": ["type": "string", "description": "Browser name; default: search all running browsers."] as JSON,
            ],
            required: ["title"]),
        customTool(
            name: "focus_window",
            description: "Bring a specific window to the front: the window of `app` whose title contains `title` (or its main window). Un-minimizes it and switches to its Space or display. Verified: returns an error if it isn't frontmost afterwards.",
            properties: [
                "app": ["type": "string"] as JSON,
                "title": ["type": "string", "description": "Part of the window title (optional)."] as JSON,
            ],
            required: ["app"]),
        customTool(
            name: "desktop_map",
            description: "Refresh the <desktop> map: now playing, displays, frontmost window + keyboard focus, windows (which display / Space / minimized), browser tabs.",
            properties: [:],
            required: []),
    ]

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && ["focus_tab", "focus_window", "desktop_map"].contains(name)
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        switch name {
        case "desktop_map":
            return .ok(await Task.detached { DesktopMap.describe() }.value)
        case "focus_tab":
            return try await focusTab(input)
        case "focus_window":
            return try await focusWindow(input)
        default:
            throw ToolError("Unknown tool \(name)")
        }
    }

    private func focusTab(_ input: JSON) async throws -> ToolOutput {
        guard let q = input.string("title"), !q.trimmingCharacters(in: .whitespaces).isEmpty else { throw ToolError("Missing `title`.") }
        try Guards.shared.checkBeforeInput()
        let wanted = input.string("app")?.lowercased()
        let browsers = NSWorkspace.shared.runningApplications.filter {
            DesktopMap.browserIDs.contains($0.bundleIdentifier ?? "")
                && (wanted == nil || ($0.localizedName ?? "").lowercased().contains(wanted!))
        }
        let all = browsers.map { (pid: $0.processIdentifier, windows: DesktopMap.browserTabs(pid: $0.processIdentifier)) }
        guard let m = DesktopMap.rankTabs(query: q, in: all).first,
              let app = NSRunningApplication(processIdentifier: m.pid) else {
            return .error("No open browser tab has \"\(q)\" in its title.")
        }
        let name = app.localizedName ?? "the browser"
        let win = m.window.element
        for attempt in 0..<2 {
            AXSafe.set(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            if !DesktopMap.verifySelected(title: m.tab.title, in: win) {
                AXSafe.perform(m.tab.element, kAXPressAction as CFString)
            }
            let front = await Focus.ensureFrontmost(pid: m.pid, window: win)
            // Selected tab + its window in front.
            var selected = false, isMain = false
            for _ in 0..<6 {
                selected = DesktopMap.verifySelected(title: m.tab.title, in: win)
                isMain = Focus.isMain(win) || Self.focusedWindowIs(win, pid: m.pid)
                if selected && isMain { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if front && selected && isMain && Focus.isFrontmost(m.pid) {
                UndoLog.shared.noteFocus(pid: m.pid)
                return .ok("\(name) is frontmost on the tab \"\(m.tab.title)\" (window \(m.windowIndex + 1)). Verified.")
            }
            if attempt == 1 {
                let actual = NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app"
                var problems: [String] = []
                if !Focus.isFrontmost(m.pid) { problems.append("\(actual) is still frontmost, so keys would go there") }
                if !selected { problems.append("the tab \"\(m.tab.title)\" isn't selected") }
                if !isMain { problems.append("its window isn't the front window") }
                return .error("Tried to switch \(name) to \"\(m.tab.title)\" but " + problems.joined(separator: "; ")
                              + ". Click inside the browser window, or use background_key / now_playing which don't need focus.")
            }
        }
        return .error("focus_tab failed.")
    }

    private func focusWindow(_ input: JSON) async throws -> ToolOutput {
        guard let q = input.string("app"), let app = Self.runningApp(q) else {
            throw ToolError("\(input.string("app") ?? "That app") isn't running. Use open_app.")
        }
        try Guards.shared.checkBeforeInput()
        let t = input.string("title")?.lowercased()
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.6)
        let windows = (DesktopMap.attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let target = windows.first { w in
            guard let t else { return true }
            return ((DesktopMap.attr(w, kAXTitleAttribute) as? String) ?? "").lowercased().contains(t)
        }
        if target == nil && t != nil {
            return .error("\(app.localizedName ?? q) has no window titled like \"\(t!)\". Its windows: "
                          + windows.compactMap { DesktopMap.attr($0, kAXTitleAttribute) as? String }.map { "\"\($0)\"" }.joined(separator: ", "))
        }
        if let w = target { AXSafe.set(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
        let ok = await Focus.ensureFrontmost(pid: app.processIdentifier, window: target)
        let title = target.flatMap { DesktopMap.attr($0, kAXTitleAttribute) as? String } ?? ""
        guard ok else {
            let actual = NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app"
            return .error("\(app.localizedName ?? q) did not come to the front (\(actual) is still frontmost, so keys would go there). Click inside its window, or use background_key / background_click.")
        }
        UndoLog.shared.noteFocus(pid: app.processIdentifier)
        return .ok("\(app.localizedName ?? q) is frontmost" + (title.isEmpty ? "." : " with \"\(title)\".") + " Verified.")
    }

    static func focusedWindowIs(_ w: AXUIElement, pid: pid_t) -> Bool {
        let ax = AXUIElementCreateApplication(pid)
        guard let f = DesktopMap.attr(ax, kAXFocusedWindowAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return false }
        return CFEqual(f, w)
    }

    /// A running app by name or bundle id (resolving like open_app does).
    static func runningApp(_ q: String) -> NSRunningApplication? {
        if let a = SystemTools.findRunningApp(q) { return a }
        guard let url = SystemTools.resolveAppURL(q), let id = Bundle(url: url)?.bundleIdentifier else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).first
    }
}

/// All of the desktop agent's extra tools behind one provider (now_playing, background input,
/// virtual display, files, undo), so registering them is one line.
final class DesktopExtras: ToolProvider {
    let parts: [ToolProvider] = [NowPlayingTools(), BackgroundInputTools(), VirtualDisplayTools(), FileTools(), UndoTools()]
    init() {}
    lazy var toolDefinitions: [JSON] = parts.flatMap(\.toolDefinitions)
    func handles(name: String, toolset: String?) -> Bool { parts.contains { $0.handles(name: name, toolset: toolset) } }
    func run(name: String, input: JSON) async throws -> ToolOutput {
        guard let p = parts.first(where: { $0.handles(name: name, toolset: nil) }) else { throw ToolError("Unknown tool \(name)") }
        return try await p.run(name: name, input: input)
    }
}

/// A tiny lock-protected box.
final class DMLocked<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()
    init(_ v: T) { value = v }
    func withLock<R>(_ body: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
}
