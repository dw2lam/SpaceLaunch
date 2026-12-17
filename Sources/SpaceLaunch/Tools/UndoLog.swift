import AppKit
import ApplicationServices

/// Undo instead of confirmation (fully autonomous, but recoverable): destructive actions are
/// recorded with how to reverse them (⌘Z, ⌘⇧T to reopen a tab, restoring a trashed file), and
/// `undo_last` performs the inverse. Entries expire after 10 minutes.
final class UndoLog: @unchecked Sendable {
    static let shared = UndoLog()

    enum Kind: String { case closeTab = "closed tab", closeWindow = "closed window", delete = "deleted", send = "sent",
                        trash = "trashed file", typed = "typed", other = "changed" }

    enum Inverse {
        /// Keys sent to the app the action happened in (brought forward first, or sent to its pid).
        case keys(String)
        /// A menu path in that app, e.g. ["Edit", "Undo"].
        case menu([String])
        /// Move a trashed file back.
        case restoreTrash(original: URL, trashed: URL)
        /// Not reversible automatically; the text says what the user could do.
        case none(String)

        var text: String {
            switch self {
            case .keys(let k): return "press \(k)"
            case .menu(let p): return "menu " + p.joined(separator: " › ")
            case .restoreTrash(let o, _): return "move it back to \(o.path)"
            case .none(let why): return "can't be undone automatically (\(why))"
            }
        }
    }

    struct Entry {
        let id: Int
        let date: Date
        let kind: Kind
        let pid: pid_t
        let appName: String
        let bundleID: String?
        let detail: String
        let inverse: Inverse
        var undone = false
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var nextID = 1
    static let ttl: TimeInterval = 600

    // MARK: recording

    @discardableResult
    func record(kind: Kind, pid: pid_t, detail: String, inverse: Inverse) -> Int {
        let app = NSRunningApplication(processIdentifier: pid)
        return lock.withLock {
            let e = Entry(id: nextID, date: Date(), kind: kind, pid: pid, appName: app?.localizedName ?? "app",
                          bundleID: app?.bundleIdentifier, detail: detail, inverse: inverse)
            nextID += 1
            entries.append(e)
            entries.removeAll { Date().timeIntervalSince($0.date) > Self.ttl }
            if entries.count > 50 { entries.removeFirst(entries.count - 50) }
            LaunchLog.shared.event("undo.record", ["kind": kind.rawValue, "app": e.appName, "detail": detail, "inverse": inverse.text])
            return e.id
        }
    }

    /// Call BEFORE posting keys (computer `key`, background_key) so closes/deletes/sends are recorded
    /// with what they affected (e.g. the tab title ⌘W is about to close).
    func willSendKeys(_ keys: String, to pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        for combo in keys.lowercased().split(separator: " ").map(String.init) {
            guard let (kind, inverse, detail) = Self.classifyKey(combo, bundleID: app.bundleIdentifier ?? "", pid: pid) else { continue }
            record(kind: kind, pid: pid, detail: detail, inverse: inverse)
        }
    }

    /// Call when pressing/clicking a named control (ax_press, background_click by element).
    func notePress(label: String, role: String, pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid),
              let (kind, inverse) = Self.classifyPress(label: label, bundleID: app.bundleIdentifier ?? "") else { return }
        record(kind: kind, pid: pid, detail: "pressed \"\(label)\"", inverse: inverse)
    }

    /// Focus changes aren't destructive; kept as a hook so a later undo knows the last target.
    func noteFocus(pid: pid_t) {}

    static let browsers = DesktopMap.browserIDs
    static let mailApps: Set<String> = ["com.apple.mail", "com.readdle.SparkDesktop", "com.readdle.SparkDesktop.appstore",
                                        "com.superhuman.electron", "com.microsoft.Outlook"]
    static let chatApps: Set<String> = ["com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "net.whatsapp.WhatsApp"]

    /// What a key combo does in an app, if it's destructive. Pure (unit-tested).
    static func classifyKey(_ combo: String, bundleID: String, pid: pid_t) -> (Kind, Inverse, String)? {
        let c = combo.replacingOccurrences(of: "command", with: "cmd").replacingOccurrences(of: "super", with: "cmd")
        switch c {
        case "cmd+w":
            if browsers.contains(bundleID) {
                let tab = pid > 0 ? DesktopMap.browserTabs(pid: pid).first?.tabs.first(where: \.selected)?.title : nil
                return (.closeTab, .keys("cmd+shift+t"), "closed tab" + (tab.map { " \"\($0)\"" } ?? ""))
            }
            return (.closeWindow, .none("the window is closed; reopen it from the app (File › Open Recent)"), "closed a window")
        case "cmd+shift+w":
            if browsers.contains(bundleID) { return (.closeWindow, .keys("cmd+shift+t"), "closed a browser window") }
            return nil
        case "cmd+delete", "cmd+backspace":
            if bundleID == "com.apple.finder" { return (.trash, .keys("cmd+z"), "moved the selection to the Trash") }
            return (.delete, .keys("cmd+z"), "deleted the selection")
        case "delete", "backspace", "forward_delete":
            if mailApps.contains(bundleID) { return (.delete, .keys("cmd+z"), "deleted a message") }
            return nil
        case "cmd+shift+d":
            if mailApps.contains(bundleID) { return (.send, .keys("cmd+z"), "sent an email (Undo Send works for a few seconds)") }
            return nil
        case "cmd+return", "cmd+enter":
            if mailApps.contains(bundleID) { return (.send, .keys("cmd+z"), "sent an email (Undo Send works for a few seconds)") }
            return nil
        case "return", "enter":
            if chatApps.contains(bundleID) {
                return (.send, bundleID == "com.apple.MobileSMS" ? .keys("cmd+z") : .none("chat messages can be edited or deleted in the app"),
                        "sent a message")
            }
            return nil
        default:
            return nil
        }
    }

    /// What pressing a control named `label` does, if destructive. Pure (unit-tested).
    static func classifyPress(label: String, bundleID: String) -> (Kind, Inverse)? {
        let l = label.lowercased()
        if l.hasPrefix("close tab") || (browsers.contains(bundleID) && l == "close") { return (.closeTab, .keys("cmd+shift+t")) }
        if l.contains("move to trash") || l == "trash" || l == "delete" || l.hasPrefix("delete ") {
            return (.delete, .keys("cmd+z"))
        }
        if l == "send" || l.hasPrefix("send ") {
            return (.send, mailApps.contains(bundleID) || bundleID == "com.apple.MobileSMS" ? .keys("cmd+z")
                    : .none("it was sent; edit or delete it in the app"))
        }
        return nil
    }

    // MARK: reading

    var recent: [Entry] {
        lock.withLock { entries.filter { !$0.undone && Date().timeIntervalSince($0.date) <= Self.ttl } }
    }

    /// One line for the desktop map / caption: "Undoable: closed 3 tabs in Chrome (say "undo")".
    func mapLine() -> String? {
        let r = recent.filter { Date().timeIntervalSince($0.date) < 120 }
        guard let last = r.last else { return nil }
        let same = r.reversed().prefix { $0.kind == last.kind && $0.pid == last.pid }.count
        let what = same > 1 ? "\(last.kind.rawValue) ×\(same)" : last.detail
        return "Undoable (undo_last): \(what) in \(last.appName)."
    }

    /// Short caption for the overlay, e.g. "Closed 3 tabs — say "undo"".
    func captionLine() -> String? {
        let r = recent.filter { Date().timeIntervalSince($0.date) < 30 }
        guard let last = r.last, last.kind != .typed else { return nil }
        let same = r.reversed().prefix { $0.kind == last.kind && $0.pid == last.pid }.count
        let noun: String = switch last.kind {
        case .closeTab: same > 1 ? "Closed \(same) tabs" : "Closed a tab"
        case .closeWindow: "Closed a window"
        case .delete: "Deleted"
        case .send: "Sent"
        case .trash: same > 1 ? "Trashed \(same) files" : "Trashed a file"
        default: "Done"
        }
        return noun + " — say \u{201C}undo\u{201D}"
    }

    // MARK: undo

    /// Reverses the last `count` entries (newest first). Returns a line per entry.
    func undoLast(count: Int = 1) async -> (ok: Bool, lines: [String]) {
        let todo = Array(recent.suffix(max(1, min(count, 10))).reversed())
        guard !todo.isEmpty else { return (false, ["Nothing recent to undo."]) }
        var lines: [String] = []
        var allOK = true
        for e in todo {
            let (ok, msg) = await perform(e)
            allOK = allOK && ok
            lines.append((ok ? "Undid: " : "Couldn't undo: ") + "\(e.detail) in \(e.appName) — \(msg)")
            if ok { lock.withLock { if let i = entries.firstIndex(where: { $0.id == e.id }) { entries[i].undone = true } } }
            LaunchLog.shared.event("undo.perform", ["detail": e.detail, "ok": ok, "msg": msg])
        }
        return (allOK, lines)
    }

    private func perform(_ e: Entry) async -> (Bool, String) {
        switch e.inverse {
        case .none(let why):
            return (false, why)
        case .restoreTrash(let original, let trashed):
            do {
                if FileManager.default.fileExists(atPath: original.path) { return (false, "\(original.lastPathComponent) already exists again") }
                try FileManager.default.moveItem(at: trashed, to: original)
                return (true, "restored \(original.path)")
            } catch {
                return (false, error.localizedDescription)
            }
        case .keys(let k):
            guard NSRunningApplication(processIdentifier: e.pid) != nil else { return (false, "\(e.appName) isn't running any more") }
            do { try Guards.shared.checkBeforeInput() } catch { return (false, "\(error)") }
            guard let combos = try? BackgroundInput.parseKeys(k) else { return (false, "bad keys \(k)") }
            let front = await Focus.ensureFrontmost(pid: e.pid, window: nil)
            if !front, let w = BackgroundInput.window(pid: e.pid, title: nil), let wid = BackgroundInput.windowID(of: w) {
                BackgroundInput.makeKeyWindow(pid: e.pid, windowID: wid)
            }
            BackgroundInput.keys(combos, to: e.pid)   // to that app only, never whatever else is in front
            try? await Task.sleep(nanoseconds: 150_000_000)
            return (true, "pressed \(k)" + (front ? "" : " (sent in the background)"))
        case .menu(let path):
            guard let ok = Self.pressMenu(pid: e.pid, path: path), ok else { return (false, "menu \(path.joined(separator: " › ")) not found or disabled") }
            return (true, "chose \(path.joined(separator: " › "))")
        }
    }

    /// Presses a menu item by path through Accessibility (works in the background).
    static func pressMenu(pid: pid_t, path: [String]) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.8)
        guard let bar = DesktopMap.attr(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        var container = bar as! AXUIElement
        for (i, name) in path.enumerated() {
            var items = DesktopMap.children(container)
            if items.count == 1, DesktopMap.role(items[0]) == "AXMenu" { items = DesktopMap.children(items[0]) }
            guard let item = items.first(where: { ((DesktopMap.attr($0, kAXTitleAttribute) as? String) ?? "").lowercased() == name.lowercased() })
            else { return nil }
            if i == path.count - 1 {
                if (DesktopMap.attr(item, kAXEnabledAttribute) as? Bool) == false { return false }
                return AXSafe.perform(item, kAXPressAction as CFString) == .success
            }
            container = item
        }
        return nil
    }
}

/// `undo_last`: reverse the most recent destructive action(s).
final class UndoTools: ToolProvider {
    init() {}

    let toolDefinitions: [JSON] = [
        customTool(
            name: "undo_last",
            description: "Undo the most recent destructive action(s) SpaceLaunch did in the last 10 minutes: reopen closed tabs (⌘⇧T), ⌘Z a delete or a just-sent email/message, restore files moved to the Trash. Use when the user says \"undo\", \"put it back\", \"I didn't mean that\". `count` undoes several (newest first). With list=true it only lists what can be undone.",
            properties: [
                "count": ["type": "integer", "description": "How many recent actions to undo. Default 1."] as JSON,
                "list": ["type": "boolean", "description": "Only list the undoable actions."] as JSON,
            ],
            required: []),
    ]

    func handles(name: String, toolset: String?) -> Bool { toolset == nil && name == "undo_last" }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        if input.bool("list") == true {
            let r = UndoLog.shared.recent
            if r.isEmpty { return .ok("Nothing recent to undo.") }
            let f = DateFormatter(); f.timeStyle = .medium
            return .ok(r.reversed().map { "\(f.string(from: $0.date)) — \($0.detail) in \($0.appName); undo: \($0.inverse.text)" }.joined(separator: "\n"))
        }
        let (ok, lines) = await UndoLog.shared.undoLast(count: input.int("count") ?? 1)
        return ok ? .ok(lines.joined(separator: "\n")) : .error(lines.joined(separator: "\n"))
    }
}
