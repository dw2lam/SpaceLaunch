import AppKit
import Foundation
import FoundationModels

/// Intent router (S4), run before the agent loop, like HeyClicky's "little router decides on every
/// question". Most requests are decided by fast, deterministic rules (~1 ms); only utterances the
/// rules can't place (no command verb, not a question they recognise) go to Apple's on-device model
/// (~0.3 s), or one tool-less Haiku call when that model isn't available.
///
/// Conservative by design: when unsure, the answer is `agent`.
///  - ignore: speaker audio that isn't addressed to us, or no request at all
///  - direct: exactly one tool call that can't go wrong (open an app/site, volume, skip, auto-scroll)
///  - type: dictation into the focused field / a named app
///  - point: "where is… / how do I… / what's on my screen" — one vision call that answers and points
///  - agent: everything else, with a starting tier
enum Route {
    case ignore(reason: String)
    case direct(name: String, input: JSON, reply: String)
    case type(text: String, app: String?, submit: Bool)
    case point(question: String, walkthrough: Bool)
    case agent(tier: Tier, background: Bool)

    var kind: String {
        switch self {
        case .ignore: return "ignore"
        case .direct: return "direct"
        case .type: return "type"
        case .point: return "point"
        case .agent: return "agent"
        }
    }

    var summary: String {
        switch self {
        case .ignore(let r): return "ignore (\(r))"
        case .direct(let n, let i, _): return "direct \(n) \(i.jsonString())"
        case .type(let t, let a, let s): return "type \(t.count) chars → \(a ?? "focused field")\(s ? " +Return" : "")"
        case .point(let q, let w): return "\(w ? "walkthrough" : "point"): \(q)"
        case .agent(let t, let b): return "agent:\(t.rawValue)\(b ? " (background)" : "")"
        }
    }
}

final class Router: @unchecked Sendable {
    static let shared = Router()

    struct Decision {
        var route: Route
        /// "rules", "on-device", "haiku", or "default".
        var source: String
        var ms: Int
    }

    /// Budget for the on-device model before falling back to `agent`.
    static let onDeviceTimeout: Double = 0.8
    static let haikuTimeout: Double = 2.0

    /// Self-test switch: rules only (no model calls).
    var rulesOnly = false

    private let modelReady: Bool = {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }()
    var onDeviceAvailable: Bool { modelReady }

    // MARK: entry

    func route(_ raw: String) async -> Decision {
        let t0 = Date()
        let u = Utterance(raw)
        if let r = Self.rules(u) {
            return Decision(route: r, source: "rules", ms: Int(Date().timeIntervalSince(t0) * 1000))
        }
        // Rules couldn't place it. If it has a command verb anywhere, it's agent work.
        if u.hasImperative || rulesOnly {
            return Decision(route: .agent(tier: Self.agentTier(u), background: false), source: "default",
                            ms: Int(Date().timeIntervalSince(t0) * 1000))
        }
        // No command verb: ask a model whether it's for us at all.
        var label: String?
        var source = "default"
        if modelReady {
            label = await Self.withTimeout(Self.onDeviceTimeout) { await Self.onDeviceLabel(u.core) }
            source = label == nil ? "default" : "on-device"
        } else {
            label = await Self.withTimeout(Self.haikuTimeout) { await Self.haikuLabel(u.core) }
            source = label == nil ? "default" : "haiku"
        }
        let route: Route
        switch label {
        case "ignore": route = .ignore(reason: "no request (\(source))")
        case "screen_question" where u.isQuestion || u.spoken.hasSuffix("?"):
            route = .point(question: u.cleanedQuestion, walkthrough: false)
        default: route = .agent(tier: Self.agentTier(u), background: false)
        }
        return Decision(route: route, source: source, ms: Int(Date().timeIntervalSince(t0) * 1000))
    }

    // MARK: utterance normalisation

    struct Utterance {
        let raw: String
        /// Heard while the speakers were playing (EchoGuard prefix).
        let flagged: Bool
        /// Spoken words without the flag prefix.
        let spoken: String
        /// Lowercased, fillers and politeness stripped: "open chrome".
        let core: String
        let words: [String]

        static let fillers: Set<String> = ["okay", "ok", "alright", "so", "um", "uh", "hey", "well", "now", "and",
                                           "yeah", "yes", "please", "just", "also", "then", "oh", "hmm", "right", "cool", "look,"]

        init(_ raw: String) {
            self.raw = raw
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var flagged = false
            if s.hasPrefix("[Heard while"), let close = s.range(of: "] ") {
                flagged = true
                s = String(s[close.upperBound...])
            }
            self.flagged = flagged
            self.spoken = s.trimmingCharacters(in: .whitespacesAndNewlines)
            var c = spoken.lowercased()
                .replacingOccurrences(of: "’", with: "'")
                .replacingOccurrences(of: "all right", with: "alright")
                .replacingOccurrences(of: "hey spacelaunch", with: "")
                .replacingOccurrences(of: "spacelaunch", with: "")
            // Drop leading fillers / politeness repeatedly: "okay, so can you please open chrome"
            var changed = true
            while changed {
                changed = false
                c = c.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
                for p in ["can you ", "could you ", "would you ", "will you ", "can u ", "i want you to ", "i'd like you to ",
                          "i need you to ", "go ahead and ", "let's ", "lets ", "an open ", "a open "] where c.hasPrefix(p) {
                    c = (p == "an open " || p == "a open ") ? "open " + c.dropFirst(p.count) : String(c.dropFirst(p.count))
                    changed = true
                }
                if let rawFirst = c.split(separator: " ").first.map(String.init),
                   Self.fillers.contains(rawFirst) || (rawFirst != "look" && Self.fillers.contains(rawFirst.trimmingCharacters(in: .punctuationCharacters))) {
                    c = String(c.dropFirst(c.prefix(while: { $0 != " " }).count))
                    changed = true
                }
            }
            for suffix in [" for me", " please", " for me please", " now", " right now"] {
                let trimmed = c.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
                if trimmed.hasSuffix(suffix) { c = String(trimmed.dropLast(suffix.count)) }
            }
            self.core = c.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
            self.words = core.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init)
        }

        static let commandVerbs: Set<String> = [
            "open", "launch", "start", "play", "pause", "stop", "resume", "skip", "scroll", "type", "write", "enter", "close",
            "quit", "go", "search", "find", "show", "turn", "mute", "unmute", "click", "press", "tap", "select", "send", "reply",
            "make", "create", "draw", "sketch", "delete", "remove", "move", "copy", "paste",
            "save", "read", "check", "look", "navigate", "switch", "bring", "put", "change", "add", "clear", "pick",
            "watch", "listen", "download", "upload", "fill", "buy", "zoom", "maximize",
            "minimize", "fullscreen", "rewind", "restart", "refresh", "reload", "undo", "redo", "tell", "remind",
            "schedule", "summarize", "translate", "explain", "fix", "rename", "organize", "sort", "archive",
            "dictate", "lower", "raise", "increase", "decrease", "next", "previous",
            "continue", "visit", "browse", "google", "compose", "highlight",
        ]
        /// Verbs that, at the start of speaker-flagged audio, still read as a command to us.
        static let flaggedCommandVerbs: Set<String> = ["open", "pause", "stop", "scroll", "type", "close", "mute", "unmute",
                                                       "skip", "resume", "search", "click", "quit"]

        /// Contains a command verb (anywhere), or is a question to us ("what's…", "how do I…").
        var hasImperative: Bool {
            if words.contains(where: { Self.commandVerbs.contains($0) }) { return true }
            return isQuestion
        }

        var isQuestion: Bool {
            guard let f = words.first else { return false }
            return ["what", "what's", "whats", "where", "where's", "how", "which", "who", "who's", "when", "why", "is", "are",
                    "does", "do", "did"].contains(f) && words.count >= 3
        }

        /// The question as asked (no flag, no leading filler), for point mode.
        var cleanedQuestion: String {
            let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? core : s
        }
    }

    // MARK: rules

    static func rules(_ u: Utterance) -> Route? {
        let c = u.core
        let w = u.words
        if w.isEmpty { return .ignore(reason: "empty") }

        // Speaker audio: ignore unless it's clearly a command to us.
        if u.flagged {
            let first = w.first ?? ""
            let startsLikeCommand = (Utterance.flaggedCommandVerbs.contains(first) && w.count <= 12)
                || u.spoken.lowercased().contains("spacelaunch")
                || u.raw.lowercased().contains("] can you ") || u.raw.lowercased().contains("] could you ")
            if !startsLikeCommand { return .ignore(reason: "speaker audio") }
        }

        // Fragments: one or two words with no command verb ("Daddy", "it.", "deals.", "No").
        if w.count <= 2 && !w.contains(where: { Utterance.commandVerbs.contains($0) })
            && !["volume", "louder", "quieter", "school"].contains(w.first!) {
            return .ignore(reason: "fragment")
        }
        // "No, I'm talking about iCloud": a correction of the last task is always for us.
        if ["no", "nope", "nah", "not"].contains(w[0]) && w.count >= 3 {
            return .agent(tier: agentTier(u), background: false)
        }
        // Cut off mid-sentence with no request in it ("It should also be able to").
        if let last = w.last, danglers.contains(last), !u.hasImperative { return .ignore(reason: "unfinished") }
        // Talking about the assistant in the third person ("He needs better control of…").
        if ["he", "she", "they", "it's", "its", "it", "i", "i'm", "we", "there's", "that's", "this", "two", "one"].contains(w[0]),
           !u.isQuestion, !w.prefix(6).contains(where: { ["open", "play", "type", "scroll", "close", "pause"].contains($0) }),
           w.count >= 4, !u.raw.contains("?"), !c.contains("can you"), !c.contains("could you") {
            // No request directed at us; a model looks at these (could still be "I need you to…").
            return nil
        }

        if let t = typeRoute(u) { return t }
        if let p = pointRoute(u) { return p }
        if let d = directRoute(u) { return d }
        if u.hasImperative { return .agent(tier: agentTier(u), background: isBackground(u)) }
        return nil
    }

    static let danglers: Set<String> = [
        "to", "the", "a", "an", "and", "or", "but", "so", "on", "in", "of", "for", "with", "at", "from", "about", "into",
        "my", "your", "this", "that", "that's", "can", "could", "would", "should", "will", "you", "me", "if", "is", "are",
        "was", "like", "um", "uh", "then", "not", "some", "any", "be", "able",
    ]

    /// Several things at once ("make it full screen and turn the volume up") → agent.
    static func isMultiStep(_ u: Utterance) -> Bool {
        let c = u.core
        if c.contains(" and ") || c.contains(" then ") || c.contains(", then") { return true }
        // More than one sentence (ignoring a trailing "please"/"thanks").
        let sentences = u.spoken.split(whereSeparator: { ".!?".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.split(separator: " ").count >= 2 }
        return sentences.count > 1
    }

    // MARK: type

    static func typeRoute(_ u: Utterance) -> Route? {
        let c = u.core
        guard let first = u.words.first, ["type", "write", "dictate"].contains(first) else { return nil }
        // "write" is dictation only as "write that …", "write in Notes: …", "write: …" (not "write a tweet about…").
        if first == "write", !(c.hasPrefix("write that ") || c.hasPrefix("write in ") || c.hasPrefix("write into ")
                               || u.spoken.range(of: #"\bwrite\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil) { return nil }
        // Work on the spoken text (keeps the user's casing and punctuation).
        var s = u.spoken
        // Remove everything before the verb ("Okay, now type …").
        if let r = s.range(of: "\\b(type|write|dictate)\\b", options: [.regularExpression, .caseInsensitive]) {
            s = String(s[r.upperBound...])
        }
        s = s.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",:")))
        var app: String?
        // "into the active text field? This is a test." / "in the search box: …"
        if let r = s.range(of: #"^(in|into|in to)\s+(the\s+)?(active|current|focused|this|that)?\s*(text\s+)?(field|box|input|bar)\b[\s,:?.]*"#,
                           options: [.regularExpression, .caseInsensitive]) {
            s = String(s[r.upperBound...])
        } else if let r = s.range(of: #"^(in|into|in to)\s+([A-Za-z0-9][\w.&'-]*(\s+[A-Za-z0-9][\w.&'-]*)?)\s*(,|:|\bthat\b)"#,
                                  options: [.regularExpression, .caseInsensitive]) {
            // "in Rex that it needs…" / "into Notes: …" — the words between in/into and that/:/,
            let head = String(s[r])
            let name = head.replacingOccurrences(of: #"^(in|into|in to)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\s*(,|:|\bthat\b)$"#, with: "", options: [.regularExpression, .caseInsensitive])
            app = AppIndex.shared.match(name)
            s = String(s[r.upperBound...])
        } else if let r = s.range(of: #"^(in|into)\s+([\w.&'-]+(\s+[\w.&'-]+)?)\s+"#, options: [.regularExpression, .caseInsensitive]),
                  let name = AppIndex.shared.match(String(s[r]).replacingOccurrences(of: #"^(in|into)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])) {
            // "in Rex it needs fixing"
            app = name
            s = String(s[r.upperBound...])
        } else if let r = s.range(of: #"^[\w'-]+(\s+[\w'-]+)?\s*,\s+that\s+"#, options: [.regularExpression, .caseInsensitive]) {
            // "interacts, that it needs to…": a garbled "in Rex" before ", that" — keep only the dictation.
            s = String(s[r.upperBound...])
        } else if s.lowercased().hasPrefix("that ") {
            s = String(s.dropFirst(5))
        }
        // "… and send it" / "… and press enter"
        var submit = false
        for tail in [" and send it", " and send", " then send it", " and press enter", " and hit enter", " and submit", " then press enter", " and press return"] {
            if s.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)).hasSuffix(tail.trimmingCharacters(in: .whitespaces)) {
                if let r = s.range(of: tail, options: [.caseInsensitive, .backwards]) { s = String(s[..<r.lowerBound]); submit = true }
            }
        }
        let text = cleanDictation(s)
        guard text.count >= 2 else { return nil }
        return .type(text: text, app: app, submit: submit)
    }

    /// Light cleanup of dictated text: drop filler, capitalise, end with punctuation.
    static func cleanDictation(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: #"\b(um+|uh+|erm|you know,)\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        s = s.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",")))
        guard let f = s.first else { return s }
        s = f.uppercased() + s.dropFirst()
        if let l = s.last, !".?!…\"')".contains(l) { s += "." }
        return s
    }

    // MARK: point

    static func pointRoute(_ u: Utterance) -> Route? {
        let c = u.core
        let walkthroughStarts = ["show me how", "walk me through", "guide me", "teach me how", "take me through", "step by step"]
        if walkthroughStarts.contains(where: { c.hasPrefix($0) || c.contains(" " + $0) }) {
            return .point(question: u.cleanedQuestion, walkthrough: true)
        }
        let pointStarts = ["how do i ", "how can i ", "how to ", "how would i ", "where is ", "where's ", "where are ",
                           "where do i ", "where can i ", "show me where", "point to ", "point at ", "which button",
                           "what button", "what does this", "what is this", "what's this", "what am i looking at",
                           "what's on my screen", "what is on my screen", "what's on the screen", "what's going on",
                           "what is going on", "read this", "what does it say", "what does that say"]
        if pointStarts.contains(where: { c.hasPrefix($0) || c == $0.trimmingCharacters(in: .whitespaces) }) {
            // "how do I … — do it for me" is still a request to act.
            if c.contains("for me") || c.contains("do it") { return nil }
            return .point(question: u.cleanedQuestion, walkthrough: false)
        }
        return nil
    }

    // MARK: direct

    static let sites: [String: String] = [
        "youtube": "https://www.youtube.com", "gmail": "https://mail.google.com", "google": "https://www.google.com",
        "netflix": "https://www.netflix.com", "reddit": "https://www.reddit.com", "github": "https://github.com",
        "twitter": "https://x.com", "x": "https://x.com", "amazon": "https://www.amazon.com", "wikipedia": "https://www.wikipedia.org",
        "google maps": "https://maps.google.com", "google drive": "https://drive.google.com", "google docs": "https://docs.google.com",
        "red flag deals": "https://forums.redflagdeals.com", "redflagdeals": "https://forums.redflagdeals.com",
        "hacker news": "https://news.ycombinator.com", "chatgpt": "https://chatgpt.com", "claude": "https://claude.ai",
    ]

    static func directRoute(_ u: Utterance) -> Route? {
        if isMultiStep(u) { return nil }
        let c = u.core
        let w = u.words

        // Volume / tracks.
        let volUp = ["turn the volume up", "turn volume up", "volume up", "turn it up", "louder", "turn up the volume",
                     "raise the volume", "increase the volume"]
        let volDown = ["turn the volume down", "turn volume down", "volume down", "turn it down", "quieter", "turn down the volume",
                       "lower the volume", "decrease the volume"]
        func steps() -> Int {
            if c.contains("a lot") || c.contains("way") { return 4 }
            if c.contains("little") || c.contains("bit") || c.contains("slightly") { return 1 }
            return 2
        }
        if volUp.contains(where: { c.hasPrefix($0) }) {
            return .direct(name: "media_key", input: ["key": "volume_up", "times": steps()], reply: "Volume up.")
        }
        if volDown.contains(where: { c.hasPrefix($0) }) {
            return .direct(name: "media_key", input: ["key": "volume_down", "times": steps()], reply: "Volume down.")
        }
        if ["mute", "unmute", "mute the sound", "mute the audio", "mute it", "unmute it"].contains(c) {
            return .direct(name: "media_key", input: ["key": "mute"], reply: c.hasPrefix("un") ? "Unmuted." : "Muted.")
        }
        if ["next song", "next track", "skip", "skip this song", "skip this track", "skip song", "skip the song",
            "skip to the next song", "play the next song", "next"].contains(c) {
            return .direct(name: "media_key", input: ["key": "next"], reply: "Skipped.")
        }
        if ["previous song", "previous track", "last song", "go back a song", "play the previous song", "previous"].contains(c) {
            return .direct(name: "media_key", input: ["key": "previous"], reply: "Previous track.")
        }

        // Continuous scrolling.
        if c.contains("scroll") || c.hasPrefix("school slowly") {
            if c.contains("stop") { return .direct(name: "auto_scroll", input: ["speed": "stop"], reply: "Stopped scrolling.") }
            let up = w.contains("up")
            let slowWords = ["slowly", "slow", "slower", "gently", "through", "keep", "auto", "automatically", "continuously"]
            guard w.contains(where: { slowWords.contains($0) }) || c.contains("faster") else { return nil }
            var speed = "slow"
            if c.contains("very slowly") || c.contains("slower") || c.contains("really slowly") { speed = "very_slow" }
            if c.contains("faster") || c.contains("quickly") { speed = "fast" }
            // Only the bare request ("scroll slowly", "scroll for me slowly"), nothing about which page.
            let extra = w.filter { !["scroll", "scrolling", "school", "slowly", "slow", "slower", "very", "really", "down", "up", "for", "me",
                                     "the", "page", "this", "through", "keep", "gently", "faster", "quickly", "auto", "it",
                                     "automatically", "continuously", "start", "please", "a", "bit", "little", "entire", "whole"].contains($0) }
            guard extra.isEmpty else { return nil }
            return .direct(name: "auto_scroll", input: ["direction": up ? "up" : "down", "speed": speed],
                           reply: speed == "fast" ? "Scrolling faster." : "Scrolling slowly.")
        }

        // Open an app or a well-known site.
        if let r = c.range(of: #"^(open|launch|start|switch to|go to|bring up|pull up)\s+(the\s+)?"#, options: .regularExpression) {
            var target = String(c[r.upperBound...])
            for s in [" app", " application", " website", " site", " page", " homepage", " home page"] where target.hasSuffix(s) {
                target = String(target.dropLast(s.count))
            }
            target = target.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
            guard !target.isEmpty, target.split(separator: " ").count <= 4,
                  !["it", "that", "this", "them", "my email", "my mail", "my emails", "the email"].contains(target) else { return nil }
            if let app = AppIndex.shared.match(target) {
                return .direct(name: "open_app", input: ["name": app], reply: "\(app) is open.")
            }
            if let url = sites[target] {
                return .direct(name: "open_url", input: ["url": url], reply: "Opened \(target.capitalized).")
            }
            if target.range(of: #"^[a-z0-9-]+(\.[a-z0-9-]+)*\.(com|org|net|io|ca|co|ai|app|dev|edu|gov)$"#, options: .regularExpression) != nil {
                return .direct(name: "open_url", input: ["url": "https://" + target], reply: "Opened \(target).")
            }
        }
        return nil
    }

    // MARK: agent tier

    /// Screen-understanding work starts on Sonnet (S8); everything else on the user's tier.
    static func agentTier(_ u: Utterance) -> Tier {
        let c = u.core
        let screenWords = ["on my screen", "on the screen", "what's going on", "draw", "sketch", "circle", "icon", "button",
                           "click on", "find the", "look at", "this page", "this email", "go through", "read my", "read the",
                           "summarize", "what do you see", "drag", "highlight", "the one that", "the video that", "that's in"]
        return screenWords.contains(where: { c.contains($0) }) ? .balanced : .fast
    }

    /// Work that needs no screen (web lookups, shell/file chores): can run beside a UI task (F7).
    static func isBackground(_ u: Utterance) -> Bool {
        let c = u.core
        let screenish = ["screen", "click", "open", "play", "pause", "scroll", "type", "close", "tab", "window", "this",
                         "that", "video", "song", "music", "draw", "show me", "go to", "chrome", "safari", "spotify", "app"]
        if screenish.contains(where: { c.contains($0) }) { return false }
        let starts = ["search for", "search the web", "search online", "look up", "google ", "what's the weather",
                      "what is the weather", "weather in", "what time is it", "how much is", "how much does", "convert ",
                      "calculate", "who is ", "who was ", "what is the capital", "find out", "check the price", "how far is",
                      "remind me", "create a folder", "make a folder", "rename the file", "move the file", "zip "]
        return starts.contains(where: { c.hasPrefix($0) })
    }

    // MARK: models (fallthrough only)

    @Generable struct Guess {
        @Guide(.anyOf(["command", "screen_question", "ignore"]))
        var label: String
    }

    static let instructions = """
        Label what someone said near a Mac with a voice assistant. \
        command: asks the assistant to do something, even indirectly. \
        screen_question: asks about their screen. \
        ignore: not for the assistant (talking to others or about it, TV/video audio, remarks, fragments). \
        If it could be a request, say command.
        """

    /// A session made and prewarmed ahead of time (model loaded, instructions processed), so a
    /// request doesn't pay for that. Each use takes it and leaves a fresh prewarmed one behind.
    nonisolated(unsafe) private static var spare: LanguageModelSession?
    private static let spareLock = NSLock()

    static func makeSpare() {
        let s = LanguageModelSession(instructions: instructions)
        s.prewarm(promptPrefix: Prompt("\""))
        spareLock.withLock { spare = s }
    }

    static func onDeviceLabel(_ text: String) async -> String? {
        let session = spareLock.withLock { () -> LanguageModelSession? in let s = spare; spare = nil; return s }
            ?? LanguageModelSession(instructions: instructions)
        defer { makeSpare() }
        let r = try? await session.respond(to: "\"\(text)\"", generating: Guess.self, includeSchemaInPrompt: false,
                                           options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 12))
        return r?.content.label
    }

    static func haikuLabel(_ text: String) async -> String? {
        let cfg = TierConfig.config(for: .fast)
        var body: JSON = [
            "max_tokens": 10,
            "system": [["type": "text", "text": instructions + "\nReply with exactly one word: command, screen_question, or ignore."]] as [JSON],
            "messages": [["role": "user", "content": "They said: \"\(text)\""]] as [JSON],
        ]
        cfg.apply(to: &body)
        guard let r = try? await ClaudeClient.shared.send(body: body, betas: cfg.betas, timeout: haikuTimeout) else { return nil }
        let t = ClaudeClient.text(of: r).lowercased()
        for l in ["screen_question", "ignore", "command"] where t.contains(l) { return l }
        return nil
    }

    /// Runs `work`, returning nil if it takes longer than `seconds`.
    static func withTimeout<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { g in
            g.addTask { await work() }
            g.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); return nil }
            let first = await g.next() ?? nil
            g.cancelAll()
            return first
        }
    }

    /// Loads the on-device model ahead of the first request.
    func prewarm() {
        guard modelReady else { return }
        if Self.spareLock.withLock({ Self.spare == nil }) { Self.makeSpare() }
    }
}

/// App names the user might say ("chrome" → "Google Chrome"), from installed and running apps.
final class AppIndex: @unchecked Sendable {
    static let shared = AppIndex()
    private let lock = NSLock()
    private var names: [String] = []
    private var builtAt: Date = .distantPast

    private func all() -> [String] {
        lock.withLock {
            if Date().timeIntervalSince(builtAt) > 300 || names.isEmpty {
                var out = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
                let fm = FileManager.default
                for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                            NSHomeDirectory() + "/Applications", "/System/Volumes/Preboot/Cryptexes/App/System/Applications"] {
                    for item in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where item.hasSuffix(".app") {
                        out.append(String(item.dropLast(4)))
                    }
                }
                var seen = Set<String>()
                names = out.filter { seen.insert($0.lowercased()).inserted }
                builtAt = Date()
            }
            return names
        }
    }

    /// The app's display name for what was said, or nil. Exact name, then a trailing-word alias
    /// ("chrome" → Google Chrome, "word" → Microsoft Word), then a prefix ("visual studio").
    func match(_ spoken: String) -> String? {
        let q = spoken.lowercased().trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
        guard q.count >= 2 else { return nil }
        let list = all()
        if let n = list.first(where: { $0.lowercased() == q }) { return n }
        let compact = q.replacingOccurrences(of: " ", with: "")
        if let n = list.first(where: { $0.lowercased().replacingOccurrences(of: " ", with: "") == compact }) { return n }
        let aliases = list.filter { n in
            let parts = n.lowercased().split(separator: " ")
            return parts.count > 1 && (parts.last.map(String.init) == q || parts.dropFirst().joined(separator: " ") == q)
        }
        if aliases.count == 1 { return aliases[0] }
        if let chrome = aliases.first(where: { $0 == "Google Chrome" }) { return chrome }
        if q.count >= 4, let n = list.filter({ $0.lowercased().hasPrefix(q + " ") }).min(by: { $0.count < $1.count }) { return n }
        return nil
    }
}
