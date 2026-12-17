import AppKit
import Foundation

/// Per-app notes ("skills", M1): ~/Library/Application Support/SpaceLaunch/apps/<bundle-id>.md.
/// Shortcuts, icon meanings and pitfalls learned in earlier tasks. Injected into the conversation
/// (inside a user turn, so the cached system/tools prefix stays byte-stable) when the app is
/// frontmost at the start of a request or the agent brings it forward. After a hard task (5+
/// turns), a cheap Haiku call distills "what would have made this 2 turns" into the file.
final class AppNotes: @unchecked Sendable {
    static let shared = AppNotes()

    /// Overridable for self-tests.
    var directory: URL = AppPaths.support.appendingPathComponent("apps", isDirectory: true)
    /// Cap per file, in lines (oldest learned lines drop first).
    static let maxLines = 40
    static let distillMinTurns = 5

    private let lock = NSLock()

    func url(for bundleID: String) -> URL {
        let safe = bundleID.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        return directory.appendingPathComponent("\(safe).md")
    }

    func notes(for bundleID: String) -> String? {
        lock.withLock {
            guard let s = try? String(contentsOf: url(for: bundleID), encoding: .utf8) else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
    }

    /// The block injected into a user turn, or nil when there are no notes for the app.
    func block(for bundleID: String, appName: String?) -> String? {
        guard let n = notes(for: bundleID) else { return nil }
        return "<app_notes app=\"\(appName ?? bundleID)\">\n\(n)\n</app_notes>"
    }

    /// Appends lines (deduplicated, capped). Returns how many new lines were written.
    @discardableResult
    func append(_ lines: [String], for bundleID: String, appName: String? = nil) -> Int {
        lock.withLock {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let u = url(for: bundleID)
            var existing = ((try? String(contentsOf: u, encoding: .utf8)) ?? "")
                .components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            if existing.isEmpty { existing = ["# \(appName ?? bundleID)"] }
            let header = existing.first?.hasPrefix("#") == true ? existing.removeFirst() : "# \(appName ?? bundleID)"
            let norm = Set(existing.map(Self.normalize))
            var added = 0
            for raw in lines {
                var l = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !l.isEmpty, l.uppercased() != "NONE" else { continue }
                if !l.hasPrefix("- ") { l = "- " + l.trimmingCharacters(in: CharacterSet(charactersIn: "-•* ")) }
                guard !norm.contains(Self.normalize(l)) else { continue }
                existing.append(String(l.prefix(300)))
                added += 1
            }
            if existing.count > Self.maxLines { existing.removeFirst(existing.count - Self.maxLines) }
            let text = ([header] + existing).joined(separator: "\n") + "\n"
            try? text.write(to: u, atomically: true, encoding: .utf8)
            return added
        }
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: distilling (post-task)

    static let distillSystem = """
        You write short notes that help a computer-use agent operate one macOS app faster next time. \
        You get a task, how it went, and the agent's action log. Write at most 3 lines, each a concrete, \
        reusable fact about THIS app that would have let the agent finish in 2 turns: a keyboard shortcut \
        or menu path that worked, what an unlabeled icon at a position does, a pitfall and its fix. \
        No task-specific content (no song names, message text, URLs of one page), no advice about the \
        agent in general. One line per fact, starting with "- ". If there is nothing app-specific worth \
        keeping, reply exactly NONE.
        """

    /// The user-turn text for the distill call.
    static func distillPrompt(task: String, outcome: String, turns: Int, actions: [String], app: String, existing: String?) -> String {
        var s = "App: \(app)\nTask: \(task)\nOutcome after \(turns) turns: \(outcome)\n"
        if let existing { s += "Notes already saved for this app (don't repeat them):\n\(existing)\n" }
        s += "Action log (oldest first):\n" + actions.suffix(40).map { "- \($0)" }.joined(separator: "\n")
        return s
    }

    /// Asks Haiku for notes and saves them. Runs in the background after the task; never throws.
    func distill(task: String, outcome: String, turns: Int, actions: [String], bundleID: String, appName: String) async -> Int {
        let cfg = TierConfig.config(for: .fast)
        var body: JSON = [
            "max_tokens": 300,
            "system": [["type": "text", "text": Self.distillSystem]] as [JSON],
            "messages": [["role": "user", "content": Self.distillPrompt(task: task, outcome: outcome, turns: turns, actions: actions,
                                                                        app: appName, existing: notes(for: bundleID))]] as [JSON],
        ]
        cfg.apply(to: &body)
        do {
            let r = try await ClaudeClient.shared.send(body: body, betas: cfg.betas, timeout: 30)
            let text = ClaudeClient.text(of: r).trimmingCharacters(in: .whitespacesAndNewlines)
            let lines = text.components(separatedBy: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("-") }
            let n = text.uppercased().hasPrefix("NONE") ? 0 : append(lines, for: bundleID, appName: appName)
            LaunchLog.shared.event("app_notes.distill", ["app": bundleID, "added": n])
            return n
        } catch {
            LaunchLog.shared.event("app_notes.error", ["error": "\(error)"])
            return 0
        }
    }
}
