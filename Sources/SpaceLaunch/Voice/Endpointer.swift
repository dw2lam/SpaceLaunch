import Foundation
import FoundationModels

/// Decides how long to wait after you stop talking before treating what you said as finished, so
/// a pause mid-sentence ("find me a deal on… RedFlagDeals") doesn't cut you off.
///  - Ends mid-phrase ("…able to", "…deal on R", "that's in"): wait long, you're still going.
///  - Ends like a finished sentence (". ? !"): go after a short pause.
///  - Unclear (no punctuation): Apple's on-device language model judges whether it's complete.
///    It runs locally in ~0.3 s; a wrong call only adds a second of waiting.
final class Endpointer: @unchecked Sendable {
    static let shared = Endpointer()

    static let quick = 1.0      // finished sentence
    static let normal = 1.4     // no model available
    static let waitingOnModel = 1.8
    static let midPhrase = 2.6  // clearly unfinished

    private let lock = NSLock()
    private var verdicts: [String: Bool] = [:]
    private var inFlight: Set<String> = []
    private let modelReady: Bool = {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }()

    private static let danglers: Set<String> = [
        "to", "the", "a", "an", "and", "or", "but", "so", "on", "in", "of", "for", "with", "at", "from", "about",
        "into", "my", "your", "his", "her", "their", "our", "this", "that", "that's", "these", "those", "can", "could",
        "would", "should", "will", "you", "me", "i", "if", "is", "are", "was", "like", "um", "uh", "then", "also",
        "just", "please", "not", "some", "any", "what", "where", "which", "who", "how", "when", "by", "as", "than",
    ]

    /// Seconds of quiet needed before closing `text`.
    func requiredQuiet(for raw: String) -> Double {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return Self.quick }
        let words = text.split(whereSeparator: { $0 == " " })
        let lastRaw = String(words.last ?? "")
        let last = lastRaw.lowercased().trimmingCharacters(in: .punctuationCharacters)
        let endsPunct = text.last.map { ".?!".contains($0) } ?? false

        // Clearly unfinished: dangling word, trailing comma, or a cut-off fragment.
        if Self.danglers.contains(last) || text.hasSuffix(",") || text.hasSuffix("…") { return Self.midPhrase }
        if last.count == 1 && !["i", "a"].contains(last) && !endsPunct { return Self.midPhrase }
        if words.count == 1 && !endsPunct { return Self.midPhrase }
        // Looks finished.
        if endsPunct { return Self.quick }
        // Unclear: ask the on-device model (once per text).
        guard modelReady else { return Self.normal }
        lock.lock()
        let v = verdicts[text]
        let asking = inFlight.contains(text)
        if v == nil && !asking { inFlight.insert(text) }
        lock.unlock()
        if let v { return v ? Self.quick : Self.midPhrase - 0.4 }
        if !asking { ask(text) }
        return Self.waitingOnModel
    }

    private func ask(_ text: String) {
        Task.detached(priority: .userInitiated) { [weak self] in
            let complete = await Self.judge(text)
            self?.record(text, complete)
        }
    }

    private func record(_ text: String, _ complete: Bool?) {
        lock.withLock {
            inFlight.remove(text)
            if let complete { verdicts[text] = complete }
            if verdicts.count > 200 { verdicts.removeAll() }
        }
    }

    @Generable struct Turn {
        @Guide(description: "true if the speaker has finished their request; false if they stopped mid-sentence and will keep talking")
        var complete: Bool
    }

    private static let instructions = """
        A user is speaking a request to a computer assistant. Speech-to-text gives you what they said so far. \
        Decide if they have finished their request, or paused mid-sentence and will keep talking.
        Finished: the request makes sense on its own, even if short ("Open Spotify", "Pause the music", \
        "Find me a deal on RedFlagDeals", "What's the weather").
        Not finished: it stops mid-phrase ("Find me a deal on R", "It should also be able to", \
        "Can you play the video that's in").
        """

    private static func judge(_ text: String) async -> Bool? {
        let session = LanguageModelSession(instructions: instructions)
        let r = try? await session.respond(to: "Utterance: \"\(text)\"", generating: Turn.self,
                                           options: GenerationOptions(temperature: 0))
        return r?.content.complete
    }

    /// Loads the model ahead of the first use (the first call is slower).
    func prewarm() {
        guard modelReady else { return }
        LanguageModelSession(instructions: Self.instructions).prewarm()
    }
}
