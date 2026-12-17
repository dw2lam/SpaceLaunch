import AppKit
import Foundation

/// Text-only memory of recent requests (S5, Clicky's "history is text only"). Every new request
/// starts a fresh conversation (small prompt, fast first token) that opens with this recap
/// instead of carrying 15 minutes of screenshots. Within one task the conversation stays
/// append-only.
final class Recap: @unchecked Sendable {
    static let shared = Recap()

    struct Entry: Equatable {
        var request: String
        var outcome: String
        /// Apps / tabs / windows the task touched, most relevant first.
        var touched: [String]
        /// Short summaries of the last actions (for corrections: "what did you do wrong").
        var actions: [String]
        var at: Date
        var route: String
    }

    static let keep = 5
    /// Older entries are dropped: a recap from an hour ago misleads more than it helps.
    static let maxAge: TimeInterval = 30 * 60

    private let lock = NSLock()
    private var entries: [Entry] = []

    func add(_ e: Entry) {
        lock.withLock {
            entries.append(e)
            if entries.count > Self.keep { entries.removeFirst(entries.count - Self.keep) }
        }
    }

    func reset() { lock.withLock { entries.removeAll() } }

    var last: Entry? { lock.withLock { entries.last } }

    func recent(now: Date = Date()) -> [Entry] {
        lock.withLock { entries.filter { now.timeIntervalSince($0.at) < Self.maxAge } }
    }

    /// The `<recent_requests>` block for a new conversation, or "" when there's nothing recent.
    func text(now: Date = Date()) -> String {
        let r = recent(now: now)
        guard !r.isEmpty else { return "" }
        var lines = ["<recent_requests> (oldest first; use them to resolve \"it\", \"that\", \"the other one\", \"again\")"]
        for e in r {
            let ago = Int(now.timeIntervalSince(e.at))
            let when = ago < 60 ? "\(ago)s ago" : "\(ago / 60)m ago"
            var line = "- \(when): \"\(Self.clip(e.request, 160))\" → \(Self.clip(e.outcome, 140))"
            if !e.touched.isEmpty { line += " [touched: \(e.touched.prefix(4).joined(separator: "; "))]" }
            lines.append(line)
        }
        lines.append("</recent_requests>")
        return lines.joined(separator: "\n")
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let t = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return t.count <= n ? t : String(t.prefix(n - 1)) + "…"
    }

    /// Apps/tabs a task touched, from its tool calls (names and inputs), plus the frontmost app
    /// and window at the end.
    static func touched(from calls: [(name: String, input: JSON)], frontmost: String?) -> [String] {
        var out: [String] = []
        func add(_ s: String?) {
            guard let s, !s.isEmpty, !out.contains(s) else { return }
            out.append(s)
        }
        for c in calls.reversed() {
            switch c.name {
            case "open_app": add(c.input.string("name"))
            case "open_url":
                let host = URL(string: c.input.string("url") ?? "")?.host ?? c.input.string("url")
                add([c.input.string("app"), host].compactMap { $0 }.joined(separator: " "))
            case "focus_tab": add("tab \(c.input.string("title") ?? c.input.string("query") ?? c.input.string("id") ?? "")")
            case "focus_window": add("window \(c.input.string("title") ?? c.input.string("app") ?? "")")
            case "ax_snapshot": add(c.input.string("app"))
            case "menu_select": add(c.input.string("app"))
            default: break
            }
        }
        add(frontmost)
        return out
    }

    /// "Google Chrome — YouTube" for the frontmost app and its focused window, if readable.
    static func frontmostDescription() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let name = app.localizedName ?? app.bundleIdentifier ?? "?"
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let win = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }),
              let title = win[kCGWindowName as String] as? String, !title.isEmpty else { return name }
        return "\(name) — \(clip(title, 60))"
    }
}
