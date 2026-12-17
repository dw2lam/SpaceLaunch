import Foundation

/// Corrections memory (M3). When the user's next utterance comes within 20 s of a finished task
/// and sounds like a correction ("no", "not that", "I meant", "you didn't"), keep
/// (request, what was done, correction). The last 10 ride along in the standing context of every
/// new conversation, so the same mistake isn't repeated after the session is gone.
final class Corrections: @unchecked Sendable {
    static let shared = Corrections()

    struct Item: Codable, Equatable {
        var request: String
        var wrongAction: String
        var correction: String
        var at: Date
    }

    static let window: TimeInterval = 20
    static let keep = 10

    /// Overridable for self-tests.
    var fileURL: URL = AppPaths.support.appendingPathComponent("corrections.json")
    private let lock = NSLock()
    private var items: [Item]?

    private func load() -> [Item] {
        if let items { return items }
        let decoded = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
        items = decoded
        return decoded
    }

    private func save(_ list: [Item]) {
        items = list
        if let d = try? JSONEncoder().encode(list) { try? d.write(to: fileURL, options: .atomic) }
    }

    func all() -> [Item] { lock.withLock { load() } }

    func reset() { lock.withLock { save([]) } }

    /// Does this utterance read as a correction of what was just done?
    static func isCorrection(_ text: String) -> Bool {
        var t = text.lowercased()
        if t.hasPrefix("[heard while"), let r = t.range(of: "] ") { t = String(t[r.upperBound...]) }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = t.split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        guard let first = words.first else { return false }
        if first == "no" || first == "nope" || (first == "nah" && words.count > 1) { return true }
        let phrases = ["not that", "not this", "i meant", "i mean ", "you didn't", "you did not", "that's not", "that is not",
                       "that's wrong", "wrong one", "not what i", "i said", "i didn't say", "i did not say", "you missed",
                       "you're not", "you are not", "didn't work", "did not work", "the other one", "instead"]
        return phrases.contains { t.contains($0) }
    }

    /// Call with every new request. Stores a correction when it qualifies; returns the stored item.
    @discardableResult
    func observe(request text: String, previous: Recap.Entry?, now: Date = Date()) -> Item? {
        guard let prev = previous, now.timeIntervalSince(prev.at) <= Self.window, Self.isCorrection(text) else { return nil }
        var did = prev.actions.suffix(4).joined(separator: "; ")
        if did.isEmpty { did = prev.outcome } else { did += " → \(prev.outcome)" }
        let item = Item(request: Recap.clip(prev.request, 200), wrongAction: Recap.clip(did, 300),
                        correction: Recap.clip(text, 200), at: now)
        lock.withLock {
            var list = load()
            list.append(item)
            if list.count > Self.keep { list.removeFirst(list.count - Self.keep) }
            save(list)
        }
        LaunchLog.shared.event("correction", ["request": item.request, "correction": item.correction])
        return item
    }

    /// Lines for the standing context, or "" when there are none.
    func standingText() -> String {
        let list = all().suffix(Self.keep)
        guard !list.isEmpty else { return "" }
        return "Past corrections from the user (don't repeat these mistakes):\n" + list.map {
            "- Asked \"\($0.request)\"; I did: \($0.wrongAction); they corrected: \"\($0.correction)\""
        }.joined(separator: "\n")
    }
}
