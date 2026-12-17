import AVFoundation
import CoreMedia
import Foundation
import Speech

// MARK: - Errors

enum ListenerError: LocalizedError, CustomStringConvertible {
    case microphoneDenied
    case speechRecognitionDenied
    case recognizerUnavailable(String)
    case noInputDevice
    case audioFormat(String)

    var errorDescription: String? { description }
    var description: String {
        switch self {
        case .microphoneDenied:
            return "Microphone access is denied. Enable SpaceLaunch in System Settings > Privacy & Security > Microphone."
        case .speechRecognitionDenied:
            return "Speech recognition access is denied. Enable SpaceLaunch in System Settings > Privacy & Security > Speech Recognition."
        case .recognizerUnavailable(let why):
            return "On-device speech recognition is unavailable: \(why)"
        case .noInputDevice:
            return "No audio input device is available."
        case .audioFormat(let why):
            return "Audio format problem: \(why)"
        }
    }
}

// MARK: - Pure pipeline pieces (no audio, no Speech framework; unit-testable)

/// One recognized word or word piece with its audio-time span in seconds.
struct VoiceToken: Equatable {
    var text: String
    var start: Double
    var end: Double
    /// True when the token continues the previous one without a space (punctuation, word pieces).
    var joinsPrevious: Bool = false
}

struct Utterance: Equatable {
    var text: String
    var start: Double
    var end: Double
}

/// Groups streaming recognizer results into utterances.
///
/// Two ways an utterance ends:
/// - **Audio gap**: consecutive tokens are `silenceGap` or more apart in audio time. Deterministic; this is
///   what file mode relies on, and it also catches merged results live.
/// - **Quiet clock** (`tick`): no text change for `silenceGap` on the caller's clock (and no voice energy,
///   if the caller reports it). Live mode uses this for low latency.
struct UtteranceSegmenter {
    var silenceGap: Double = 0.9
    /// Audio-time gap between words that splits an utterance (nil = silenceGap). Live mode uses a
    /// longer one so a pause mid-sentence doesn't split it.
    var splitGap: Double? = nil
    /// Close even while the mic hears sound (music, fans) once the text has been still this long.
    var maxTextQuiet: Double = 2.0
    /// Last time (caller's clock) the audio had voice energy. Leave at -inf to ignore.
    var lastVoiceActivity: Double = -.infinity

    private(set) var committed: [VoiceToken] = []
    private(set) var volatile: [VoiceToken] = []
    /// Audio time up to which tokens have been emitted; later results overlapping it are dropped.
    private(set) var emittedThrough: Double = -.infinity
    private var lastChange: Double = -.infinity

    var pending: [VoiceToken] { committed + volatile }
    var hasPending: Bool { !committed.isEmpty || !volatile.isEmpty }
    var pendingText: String { Self.assemble(pending) }

    /// Feed one recognizer result. A volatile result replaces the previous volatile one; a final result is
    /// appended and clears volatile tokens that start before `through` (the end of the finalized range).
    /// Returns utterances closed by an audio gap.
    @discardableResult
    mutating func ingest(_ tokens: [VoiceToken], isFinal: Bool, through: Double, now: Double) -> [Utterance] {
        let before = pendingText
        let fresh = tokens.filter { $0.start >= emittedThrough }
        if isFinal {
            committed.append(contentsOf: fresh)
            let cut = through.isFinite ? through : (fresh.last?.end ?? -.infinity)
            volatile.removeAll { $0.start < cut }
        } else {
            volatile = fresh
        }
        if pendingText != before { lastChange = now }
        return splitOnGaps()
    }

    /// Clock-driven close (live). Returns the utterance if the quiet period has elapsed.
    mutating func tick(now: Double) -> Utterance? {
        guard hasPending else { return nil }
        let textQuiet = now - lastChange
        guard textQuiet >= silenceGap else { return nil }
        let voiceQuiet = now - lastVoiceActivity
        guard voiceQuiet >= silenceGap || textQuiet >= maxTextQuiet else { return nil }
        return flush()
    }

    /// Close whatever is pending (end of file, shutdown).
    mutating func flush() -> Utterance? {
        let all = pending
        committed.removeAll()
        volatile.removeAll()
        return emit(all)
    }

    mutating func reset() {
        committed.removeAll()
        volatile.removeAll()
        emittedThrough = -.infinity
        lastChange = -.infinity
    }

    private mutating func splitOnGaps() -> [Utterance] {
        var out: [Utterance] = []
        while true {
            let all = pending
            guard all.count > 1 else { break }
            var cutIndex: Int?
            for i in 1..<all.count where !all[i].joinsPrevious {
                if all[i].start - all[i - 1].end >= (splitGap ?? silenceGap) { cutIndex = i; break }
            }
            guard let i = cutIndex else { break }
            let head = Array(all[..<i])
            let boundary = all[i].start
            committed.removeAll { $0.start < boundary }
            volatile.removeAll { $0.start < boundary }
            if let u = emit(head) { out.append(u) }
        }
        return out
    }

    private mutating func emit(_ tokens: [VoiceToken]) -> Utterance? {
        guard let first = tokens.first, let last = tokens.last else { return nil }
        emittedThrough = max(emittedThrough, tokens.map(\.end).max() ?? last.end)
        let text = Self.assemble(tokens)
        guard !text.isEmpty else { return nil }
        return Utterance(text: text, start: first.start, end: last.end)
    }

    static func assemble(_ tokens: [VoiceToken]) -> String {
        var s = ""
        for t in tokens {
            let piece = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if piece.isEmpty { continue }
            if !s.isEmpty && !t.joinsPrevious { s += " " }
            s += piece
        }
        return s
    }
}

/// Loose wake-phrase matcher ("hey spacelaunch", "hi pilot", "a pilot", "hey pylet", "hey, pilot", "ok pilot", "SpaceLaunch, ...").
struct WakeMatcher {
    enum Match: Equatable {
        case command(String)   // wake phrase found, text after it
        case wakeOnly          // wake phrase found, nothing after it
        case none
    }

    /// Words the recognizer substitutes for the greeting ("hey") part of the phrase.
    static let greetingVariants: Set<String> = [
        "hey", "hi", "hay", "hei", "he", "heh", "high", "ok", "okay", "o", "k", "a", "ay", "eh", "yo", "hello", "hiya",
    ]
    /// Greetings that are also ordinary words; only trusted at the start of a sentence.
    static let weakGreetings: Set<String> = ["a", "he", "high", "o", "k"]
    /// Words that, before the name at a sentence start, mean the name is being talked about, not addressed.
    static let notGreetings: Set<String> = [
        "the", "my", "your", "our", "his", "her", "its", "their", "this", "that", "no", "any", "one", "each",
        "an", "of", "to", "for", "is", "was", "be", "as", "and", "or", "but", "if", "so", "i", "we", "you",
        "it", "she", "not", "did", "does", "do", "has", "had", "have", "can", "will", "with", "from",
        "into", "onto", "at", "by", "on", "in", "co", "auto", "test", "new", "old", "good", "bad", "best",
    ]

    let phrase: String

    func match(_ utterance: String) -> Match {
        var phraseWords = Self.normalizedWords(phrase)
        // Multi-word names ("hey spacelaunch"): the name is everything after the greeting, joined
        // ("spacelaunch"), so a lone common word like "launch" never wakes it.
        if phraseWords.count > 2 { phraseWords = [phraseWords[0], phraseWords.dropFirst().joined()] }
        guard let name = phraseWords.last else { return .none }
        let lead = Array(phraseWords.dropLast())

        // (original token, normalized) pairs; tokens that normalize to "" (pure punctuation) are dropped.
        let raw = utterance.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var words: [(orig: String, norm: String, rawIndex: Int)] = []
        for (i, t) in raw.enumerated() {
            let n = Self.normalize(t)
            if !n.isEmpty { words.append((t, n, i)) }
        }

        func atSentenceStart(_ j: Int) -> Bool {
            if j == 0 { return true }
            guard let last = words[j - 1].orig.last else { return false }
            return ".!?".contains(last)
        }

        for j in words.indices {
            var w = words[j].norm
            var nameEnd = j        // last `words` index covered by the name ("pile of" / "pie lot" span two)
            if j + 1 < words.count {
                let next = words[j + 1].norm
                let joined = w + next
                let single = Self.nameMatches(w, name, strict: false) ? Self.distance(w, name) : Int.max
                let pair = Self.nameMatches(joined, name, strict: false) ? Self.distance(joined, name) : Int.max
                if pair != Int.max, pair < single || (pair == single && next.count <= 2) {
                    w = joined
                    nameEnd = j + 1
                }
            }
            var matchedEnd: Int?   // index in `words` of the last wake-phrase word

            // Merged "heypilot" / "hipilot".
            if !lead.isEmpty, lead.count == 1,
               Self.greetingVariants.union([lead[0]]).contains(where: {
                   w.hasPrefix($0) && $0.count < w.count && Self.nameMatches(String(w.dropFirst($0.count)), name, strict: false)
               }) {
                matchedEnd = nameEnd
            } else if Self.nameMatches(w, name, strict: false) {
                if lead.isEmpty {
                    if atSentenceStart(j) { matchedEnd = nameEnd }
                } else if j >= lead.count {
                    let s = j - lead.count
                    var ok = true
                    for k in 0..<lead.count {
                        let cand = words[s + k].norm
                        let want = lead[k]
                        if k == 0 {
                            let isWeak = Self.weakGreetings.contains(cand) && cand != want
                            let greets = cand == want || Self.greetingVariants.contains(cand)
                                || Self.distance(cand, want) <= (want.count >= 5 ? 1 : 0)
                            if !greets || (isWeak && !atSentenceStart(s)) { ok = false }
                        } else if Self.distance(cand, want) > 1 {
                            ok = false
                        }
                        if !ok { break }
                    }
                    if ok { matchedEnd = nameEnd }
                }
                // Greeting dropped by the recognizer: bare name at the start of a sentence, stricter spelling.
                if matchedEnd == nil, atSentenceStart(j), Self.nameMatches(w, name, strict: true) {
                    matchedEnd = nameEnd
                }
                // Greeting misheard as some other short word ("Big pilot ..."): one short non-determiner word
                // opening the sentence, then the name.
                if matchedEnd == nil, lead.count == 1, j >= 1, atSentenceStart(j - 1) {
                    let g = words[j - 1].norm
                    if g.count <= 4, !Self.notGreetings.contains(g) { matchedEnd = nameEnd }
                }
            }

            if let e = matchedEnd {
                let rest = raw[(words[e].rawIndex + 1)...].joined(separator: " ")
                let cleaned = Self.trimLeadingPunctuation(rest)
                return cleaned.isEmpty ? .wakeOnly : .command(cleaned)
            }
        }
        return .none
    }

    static func nameMatches(_ word: String, _ name: String, strict: Bool) -> Bool {
        if word == name { return true }
        let n = name.count
        let budget: Int
        if strict { budget = n >= 5 ? 1 : 0 } else { budget = n >= 5 ? 2 : (n >= 3 ? 1 : 0) }
        guard budget > 0, abs(word.count - n) <= budget else { return false }
        // Keep the first letter: "pilot" vs "violet"/"tilt" style collisions are far more likely otherwise.
        if n >= 3, word.first != name.first { return false }
        return distance(word, name) <= budget
    }

    static func normalize(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    static func normalizedWords(_ s: String) -> [String] {
        s.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "-" }).map { normalize(String($0)) }.filter { !$0.isEmpty }
    }

    static func trimLeadingPunctuation(_ s: String) -> String {
        let junk = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines).union(.symbols)
        var scalars = Substring(s).unicodeScalars[...]
        while let f = scalars.first, junk.contains(f) { scalars = scalars.dropFirst() }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Levenshtein distance.
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}

/// Decides what a finished utterance means: a command, a bare wake (arms a follow-up window), or nothing.
struct CommandRouter {
    enum Decision: Equatable {
        case command(String)
        case armed
        case ignored
    }

    var wakeWindow: Double = 6.0
    /// Audio time until which the next utterance counts as a command without the wake phrase.
    private(set) var armedUntil: Double?

    mutating func route(_ u: Utterance, inTask: Bool, wakePhrase: String) -> Decision {
        let m = WakeMatcher(phrase: wakePhrase).match(u.text)
        if inTask {
            armedUntil = nil
            switch m {
            case .command(let c): return .command(c)
            case .wakeOnly: armedUntil = u.end + wakeWindow; return .armed
            case .none:
                let t = u.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? .ignored : .command(t)
            }
        }
        switch m {
        case .command(let c):
            armedUntil = nil
            return .command(c)
        case .wakeOnly:
            armedUntil = u.end + wakeWindow
            return .armed
        case .none:
            if let until = armedUntil, u.start <= until {
                armedUntil = nil
                let t = u.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? .ignored : .command(t)
            }
            if let until = armedUntil, u.start > until { armedUntil = nil }
            return .ignored
        }
    }

    mutating func disarm() { armedUntil = nil }
}

/// Segmenter + router: the whole utterance-to-command logic shared by the mic and file paths.
struct VoicePipeline {
    var segmenter = UtteranceSegmenter()
    var router = CommandRouter()

    /// The utterance behind the most recent decision (for the echo check).
    private(set) var lastUtterance: Utterance?

    mutating func ingest(_ tokens: [VoiceToken], isFinal: Bool, through: Double, now: Double,
                         inTask: Bool, wakePhrase: String) -> [CommandRouter.Decision] {
        segmenter.ingest(tokens, isFinal: isFinal, through: through, now: now)
            .map { lastUtterance = $0; return router.route($0, inTask: inTask, wakePhrase: wakePhrase) }
    }

    mutating func tick(now: Double, inTask: Bool, wakePhrase: String) -> CommandRouter.Decision? {
        segmenter.tick(now: now).map { lastUtterance = $0; return router.route($0, inTask: inTask, wakePhrase: wakePhrase) }
    }

    mutating func flush(inTask: Bool, wakePhrase: String) -> CommandRouter.Decision? {
        segmenter.flush().map { lastUtterance = $0; return router.route($0, inTask: inTask, wakePhrase: wakePhrase) }
    }

    mutating func reset() {
        segmenter.reset()
        router.disarm()
    }
}

// MARK: - Recognizer result -> tokens

enum SpeechTokens {
    /// Splits a SpeechTranscriber result into timed tokens using the `audioTimeRange` run attribute.
    static func from(_ text: AttributedString, range: CMTimeRange) -> [VoiceToken] {
        let fallbackStart = range.start.seconds.isFinite ? range.start.seconds : 0
        let fallbackEnd = range.end.seconds.isFinite ? range.end.seconds : fallbackStart
        var out: [VoiceToken] = []
        var prevEndedWithSpace = true
        for run in text.runs {
            let s = String(text[run.range].characters)
            defer { prevEndedWithSpace = s.last?.isWhitespace ?? prevEndedWithSpace }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            var start = fallbackStart, end = fallbackEnd
            if let tr = run.audioTimeRange, tr.start.seconds.isFinite, tr.end.seconds.isFinite {
                start = tr.start.seconds
                end = tr.end.seconds
            }
            let joins = !out.isEmpty && !prevEndedWithSpace && !(s.first?.isWhitespace ?? false)
            out.append(VoiceToken(text: trimmed, start: start, end: end, joinsPrevious: joins))
        }
        return out
    }

    /// Splits an SFSpeechRecognizer transcription into tokens; `offset` maps task-relative time to the global timeline.
    static func from(_ transcription: SFTranscription, offset: Double, now: Double) -> [VoiceToken] {
        transcription.segments.map { seg in
            let timed = seg.timestamp > 0 || seg.duration > 0
            let start = timed ? offset + seg.timestamp : now
            let end = timed ? start + seg.duration : now
            return VoiceToken(text: seg.substring, start: start, end: end)
        }
    }
}

// MARK: - Audio feeder (mic tap and file reader share it)

/// Converts incoming PCM buffers to the recognizer's format and hands them to `sink`.
/// Also keeps a running audio clock and a simple energy-based voice-activity timestamp.
final class AudioFeeder: @unchecked Sendable {   // lock-protected
    /// nil = pass buffers through unchanged.
    let outFormat: AVAudioFormat?
    let measuresVoice: Bool
    private let sink: (AVAudioPCMBuffer) -> Void

    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private var _seconds: Double = 0
    private var _lastVoiceAt: Double = -.infinity
    private var noiseFloor: Float = 0.004

    init(outFormat: AVAudioFormat?, measuresVoice: Bool, sink: @escaping (AVAudioPCMBuffer) -> Void) {
        self.outFormat = outFormat
        self.measuresVoice = measuresVoice
        self.sink = sink
    }

    /// Seconds of audio delivered to the sink so far (the recognizer's timeline).
    var seconds: Double { lock.withLock { _seconds } }
    /// `systemUptime` of the last buffer that sounded like voice.
    var lastVoiceAt: Double { lock.withLock { _lastVoiceAt } }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        if measuresVoice { measure(buffer) }
        guard let outFormat, buffer.format != outFormat else {
            if let copy = Self.copy(buffer) { deliver(copy) }
            return
        }
        lock.lock()
        if converter == nil || converterInput != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: outFormat)
            converterInput = buffer.format
        }
        let conv = converter
        lock.unlock()
        guard let conv else { return }
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var err: NSError?
        let status = conv.convert(to: out, error: &err) { _, inputStatus in
            if consumed { inputStatus.pointee = .noDataNow; return nil }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            LaunchLog.shared.event("voice.convert_error", ["error": err?.localizedDescription ?? "unknown"])
            return
        }
        if out.frameLength > 0 { deliver(out) }
    }

    /// Drains the converter at end of input (file mode).
    func finish() {
        guard let outFormat else { return }
        let conv = lock.withLock { converter }
        guard let conv, let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 4096) else { return }
        var err: NSError?
        _ = conv.convert(to: out, error: &err) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        if out.frameLength > 0 { deliver(out) }
    }

    private func deliver(_ b: AVAudioPCMBuffer) {
        lock.withLock { _seconds += Double(b.frameLength) / b.format.sampleRate }
        sink(b)
    }

    private func measure(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData else { return }
        let n = Int(buffer.frameLength)
        EchoGuard.shared.mic.push(samples: UnsafeBufferPointer(start: ch[0], count: n),
                                  sampleRate: buffer.format.sampleRate, endingAt: ProcessInfo.processInfo.systemUptime)
        var sum: Float = 0
        let p = ch[0]
        for i in 0..<n { sum += p[i] * p[i] }
        let rms = (sum / Float(max(n, 1))).squareRoot()
        lock.lock()
        if rms < noiseFloor {
            noiseFloor = noiseFloor * 0.9 + rms * 0.1
        } else {
            noiseFloor = noiseFloor * 0.995 + rms * 0.005
        }
        noiseFloor = max(noiseFloor, 0.0005)
        if rms > max(noiseFloor * 3.0, 0.006) { _lastVoiceAt = ProcessInfo.processInfo.systemUptime }
        lock.unlock()
    }

    private static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength) else { return nil }
        c.frameLength = b.frameLength
        let src = b.audioBufferList, dst = c.mutableAudioBufferList
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: src))
        let dstList = UnsafeMutableAudioBufferListPointer(dst)
        for i in 0..<min(srcList.count, dstList.count) {
            if let s = srcList[i].mData, let d = dstList[i].mData {
                memcpy(d, s, Int(min(srcList[i].mDataByteSize, dstList[i].mDataByteSize)))
            }
        }
        return c
    }
}

/// Holds the current legacy recognition request so the audio thread can append to it safely.
private final class LegacyRequestBox {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) {
        let old: SFSpeechAudioBufferRecognitionRequest? = lock.withLock {
            let o = request
            request = r
            return o
        }
        old?.endAudio()
    }
    func append(_ b: AVAudioPCMBuffer) { lock.withLock { request }?.append(b) }
}

// MARK: - Listener

/// Always-on, on-device voice listener. Emits commands addressed with the wake phrase
/// (or every utterance while `inTask`). All callbacks arrive on the main thread.
final class Listener: @unchecked Sendable {   // main-confined state + locked flags
    /// Read fresh for every utterance, e.g. "hey spacelaunch".
    private let wakePhrase: () -> String

    var onCommand: ((String) -> Void)?
    var onPartial: ((String) -> Void)?
    var onListeningChange: ((Bool) -> Void)?

    /// Thread-safe. While true every utterance is a command (no wake phrase needed).
    var inTask: Bool {
        get { flagLock.withLock { _inTask } }
        set { flagLock.withLock { _inTask = newValue } }
    }
    /// Conversation mode: until this uptime, every utterance is a command (no wake phrase).
    /// Opened by a command, a click on the avatar, or Space+\; each command extends it.
    /// Thread-safe. While true, every utterance is a command (no wake phrase, no sleeping).
    var alwaysAwake: Bool {
        get { flagLock.withLock { _alwaysAwake } }
        set { flagLock.withLock { _alwaysAwake = newValue } }
    }

    func openConversation(for seconds: Double = 300) {
        let until = ProcessInfo.processInfo.systemUptime + seconds
        flagLock.withLock { _conversationUntil = max(_conversationUntil, until) }
    }
    func closeConversation() { flagLock.withLock { _conversationUntil = 0 } }
    var conversationOpen: Bool {
        flagLock.withLock { _alwaysAwake || ProcessInfo.processInfo.systemUptime < _conversationUntil }
    }
    /// Every utterance counts as a command right now.
    private var openMic: Bool { inTask || alwaysAwake || conversationOpen }

    private(set) var isRunning: Bool {
        get { flagLock.withLock { _isRunning } }
        set { flagLock.withLock { _isRunning = newValue } }
    }

    /// Test hook: when false, the listener never shows a TCC prompt (status checks only).
    static var allowsAuthorizationPrompts = true
    /// Test hook: receives each raw recognizer segment (with word timings) in file mode. Nil in the app (privacy).
    static var fileTrace: ((String) -> Void)?

    private let flagLock = NSLock()
    private var _inTask = false
    private var _conversationUntil: Double = 0
    private var _alwaysAwake = false
    private var _isRunning = false

    private enum Backend { case analyzer, legacy }

    // Main-thread state.
    private var starting = false
    private var stopRequested = false
    private var backend: Backend = .analyzer
    private var generation = 0
    private var pipeline = VoicePipeline()
    private var lastPartial = ""
    private var ignoredCount = 0
    private var engine: AVAudioEngine?
    private var feeder: AudioFeeder?
    private var configObserver: NSObjectProtocol?
    private var tickTimer: DispatchSourceTimer?
    private var engineRetry = 0
    private var pipelineRestarts = 0
    // Analyzer path.
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    // Legacy path.
    private var legacyRecognizer: SFSpeechRecognizer?
    private let legacyBox = LegacyRequestBox()
    private var legacyTask: SFSpeechRecognitionTask?
    private var legacyGeneration = 0
    private var legacyStartedAt: Double = 0
    private var legacyLastError: Double = -.infinity

    init(wakePhrase: @escaping () -> String) {
        self.wakePhrase = wakePhrase
    }

    deinit {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        tickTimer?.cancel()
        resultsTask?.cancel()
        inputContinuation?.finish()
        legacyTask?.cancel()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
    }

    // MARK: Public API

    /// Requests mic + speech permission, installs the on-device model if needed, and starts listening.
    func start() async throws {
        let proceed = await MainActor.run { () -> Bool in
            if isRunning || starting { return false }
            starting = true
            stopRequested = false
            return true
        }
        guard proceed else { return }
        do {
            try await Self.ensureMicrophoneAccess()
            let speechAuthorized = await Self.ensureSpeechAuthorization()
            try await startPipeline(speechAuthorized: speechAuthorized)
            await MainActor.run { starting = false }
        } catch is CancellationError {
            await MainActor.run { starting = false; teardown() }   // stop() arrived mid-start
        } catch {
            await MainActor.run {
                starting = false
                teardown()
            }
            LaunchLog.shared.event("voice.start_failed", ["error": "\(error)"])
            throw error
        }
    }

    func stop() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { stopOnMain() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.stopOnMain() } }
        }
    }

    /// Test mode: run the same segmentation + wake logic over an audio file and return the commands, in order.
    /// Segments on the recognizer's audio timing, so results are deterministic. Never touches the microphone.
    func commands(fromAudioFile url: URL) async throws -> [String] {
        let file = try AVAudioFile(forReading: url)
        let phrase = wakePhrase()
        let inTaskNow = inTask
        var results: [(tokens: [VoiceToken], through: Double)]
        if let transcriber = try await Self.makeTranscriber(live: false) {
            results = try await Self.transcribeWithAnalyzer(file: file, transcriber: transcriber, phrase: phrase)
            LaunchLog.shared.event("voice.file", ["backend": "SpeechAnalyzer", "segments": results.count])
        } else {
            results = try await Self.transcribeWithLegacy(url: url)
            LaunchLog.shared.event("voice.file", ["backend": "SFSpeechRecognizer", "segments": results.count])
        }
        var p = VoicePipeline()
        var out: [String] = []
        func take(_ d: CommandRouter.Decision?) {
            if case .command(let c)? = d { out.append(c) }
        }
        if let trace = Self.fileTrace {
            for r in results { trace("segment " + r.tokens.map { "\($0.text)[\(String(format: "%.2f-%.2f", $0.start, $0.end))]" }.joined(separator: " ")) }
        }
        for r in results {
            p.ingest(r.tokens, isFinal: true, through: r.through, now: r.through, inTask: inTaskNow, wakePhrase: phrase).forEach(take)
        }
        take(p.flush(inTask: inTaskNow, wakePhrase: phrase))
        return out
    }

    // MARK: Permissions

    private static func ensureMicrophoneAccess() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            guard allowsAuthorizationPrompts else { throw ListenerError.microphoneDenied }
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
            throw ListenerError.microphoneDenied
        default:
            throw ListenerError.microphoneDenied
        }
    }

    /// Returns whether speech recognition is authorized (prompting once if undetermined).
    private static func ensureSpeechAuthorization() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .authorized { return true }
        guard status == .notDetermined, allowsAuthorizationPrompts else { return false }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
    }

    // MARK: SpeechTranscriber setup

    /// Builds a SpeechTranscriber for the user's locale (en-US fallback) and makes sure its model is installed.
    /// Returns nil when SpeechTranscriber can't serve this machine/locale.
    static func makeTranscriber(live: Bool) async throws -> SpeechTranscriber? {
        guard SpeechTranscriber.isAvailable else {
            LaunchLog.shared.event("voice.transcriber_unavailable", [:])
            return nil
        }
        var locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
        if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale else {
            LaunchLog.shared.event("voice.locale_unsupported", ["locale": Locale.current.identifier])
            return nil
        }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: live ? [.volatileResults, .fastResults] : [],
            attributeOptions: [.audioTimeRange]
        )
        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .unsupported:
            LaunchLog.shared.event("voice.assets", ["status": "unsupported", "locale": locale.identifier])
            return nil
        case .installed:
            break
        default:
            LaunchLog.shared.event("voice.assets", ["status": "installing", "locale": locale.identifier])
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            LaunchLog.shared.event("voice.assets", ["status": "installed", "locale": locale.identifier])
        }
        let reserved = await AssetInventory.reservedLocales
        if !reserved.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
            do { try await AssetInventory.reserve(locale: locale) } catch {
                LaunchLog.shared.event("voice.assets", ["status": "reserve_failed", "error": "\(error)"])
            }
        }
        return transcriber
    }

    /// Biases recognition toward the wake phrase (and its name word) so the wake phrase is heard reliably.
    private static func biasTowardWakePhrase(_ analyzer: SpeechAnalyzer, phrase: String) async {
        // Speak the name the way people say it: "spacelaunch" → "Space Launch".
        let spoken = phrase.lowercased().replacingOccurrences(of: "spacelaunch", with: "space launch")
        let words = spoken.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }
        guard !words.isEmpty else { return }
        var strings = [words.joined(separator: " ")]
        if words.count >= 2 { strings.append(words.dropFirst().joined(separator: " ")) }
        // App names, so "type in Rex" isn't heard as "type interacts".
        let apps = await MainActor.run { AppCatalog.spokenAppNames() }
        strings += apps.prefix(60)
        strings += apps.prefix(30).map { "in \($0)" }
        let context = AnalysisContext()
        context.contextualStrings = [.general: strings]
        do { try await analyzer.setContext(context) } catch {
            LaunchLog.shared.event("voice.context_failed", ["error": "\(error)"])
        }
    }

    private static func transcribeWithAnalyzer(file: AVAudioFile, transcriber: SpeechTranscriber, phrase: String) async throws
        -> [(tokens: [VoiceToken], through: Double)]
    {
        let modules: [any SpeechModule] = [transcriber]
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: file.processingFormat) else {
            throw ListenerError.audioFormat("no analyzer format for \(file.processingFormat)")
        }
        let analyzer = SpeechAnalyzer(modules: modules)
        await biasTowardWakePhrase(analyzer, phrase: phrase)
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let collector = Task { () throws -> [(tokens: [VoiceToken], through: Double)] in
            var out: [(tokens: [VoiceToken], through: Double)] = []
            for try await r in transcriber.results where r.isFinal {
                let end = r.range.end.seconds
                out.append((SpeechTokens.from(r.text, range: r.range), end.isFinite ? end : .infinity))
            }
            return out
        }
        try await analyzer.start(inputSequence: stream)
        let feeder = AudioFeeder(outFormat: format, measuresVoice: false) { continuation.yield(AnalyzerInput(buffer: $0)) }
        let chunk: AVAudioFrameCount = 8192
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else {
            throw ListenerError.audioFormat("cannot allocate read buffer")
        }
        do {
            while file.framePosition < file.length {
                try file.read(into: buf, frameCount: chunk)
                if buf.frameLength == 0 { break }
                feeder.feed(buf)
            }
            feeder.finish()
            continuation.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            continuation.finish()
            await analyzer.cancelAndFinishNow()
            collector.cancel()
            throw error
        }
        return try await collector.value
    }

    private static func transcribeWithLegacy(url: URL) async throws -> [(tokens: [VoiceToken], through: Double)] {
        let authorized = await ensureSpeechAuthorization()
        guard authorized else { throw ListenerError.speechRecognitionDenied }
        guard let rec = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              rec.supportsOnDeviceRecognition
        else { throw ListenerError.recognizerUnavailable("no on-device SFSpeechRecognizer for this locale") }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = false
        req.addsPunctuation = true
        return try await withCheckedThrowingContinuation { c in
            var done = false
            _ = rec.recognitionTask(with: req) { result, error in
                if done { return }
                if let result, result.isFinal {
                    done = true
                    let toks = SpeechTokens.from(result.bestTranscription, offset: 0, now: 0)
                    c.resume(returning: [(toks, toks.last?.end ?? 0)])
                } else if let error {
                    done = true
                    c.resume(throwing: error)
                }
            }
        }
    }

    // MARK: Live pipeline (main thread)

    @MainActor
    private func startPipeline(speechAuthorized: Bool) async throws {
        generation += 1
        pipeline.reset()
        var analyzerError: Error?
        do {
            if let transcriber = try await Self.makeTranscriber(live: true) {
                try await startAnalyzer(transcriber)
                backend = .analyzer
            } else {
                analyzerError = ListenerError.recognizerUnavailable("SpeechTranscriber unsupported for this locale")
            }
        } catch {
            analyzerError = error
            teardownAudio()
        }
        if stopRequested { throw CancellationError() }
        if let analyzerError {
            LaunchLog.shared.event("voice.fallback", ["reason": "\(analyzerError)"])
            guard speechAuthorized else { throw ListenerError.speechRecognitionDenied }
            try startLegacy()
            backend = .legacy
        }
        if stopRequested { throw CancellationError() }
        isRunning = true
        startTicker()
        LaunchLog.shared.event("voice.start", ["backend": backend == .analyzer ? "SpeechAnalyzer" : "SFSpeechRecognizer"])
        onListeningChange?(true)
    }

    @MainActor
    private func startAnalyzer(_ transcriber: SpeechTranscriber) async throws {
        let modules: [any SpeechModule] = [transcriber]
        let probe = AVAudioEngine()
        let natural = probe.inputNode.outputFormat(forBus: 0)
        guard natural.sampleRate > 0, natural.channelCount > 0 else { throw ListenerError.noInputDevice }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: natural) else {
            throw ListenerError.audioFormat("no analyzer format")
        }
        let analyzer = SpeechAnalyzer(modules: modules, options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        await Self.biasTowardWakePhrase(analyzer, phrase: wakePhrase())
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(512))
        try await analyzer.start(inputSequence: stream)
        self.analyzer = analyzer
        self.inputContinuation = continuation

        let gen = generation
        resultsTask = Task.detached { [weak self] in
            do {
                for try await r in transcriber.results {
                    let toks = SpeechTokens.from(r.text, range: r.range)
                    let through = r.range.end.seconds
                    let isFinal = r.isFinal
                    await self?.handleResult(toks, isFinal: isFinal, through: through, generation: gen)
                }
                await self?.pipelineEnded(error: nil, generation: gen)
            } catch {
                await self?.pipelineEnded(error: error, generation: gen)
            }
        }

        feeder = AudioFeeder(outFormat: format, measuresVoice: true) { continuation.yield(AnalyzerInput(buffer: $0)) }
        try startEngine()
    }

    @MainActor
    private func startLegacy() throws {
        let rec = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        guard let rec else { throw ListenerError.recognizerUnavailable("no SFSpeechRecognizer for this locale") }
        guard rec.supportsOnDeviceRecognition else {
            throw ListenerError.recognizerUnavailable("on-device recognition not supported for \(rec.locale.identifier)")
        }
        legacyRecognizer = rec
        let box = legacyBox
        feeder = AudioFeeder(outFormat: nil, measuresVoice: true) { box.append($0) }
        startLegacyTask()
        try startEngine()
    }

    /// Starts (or restarts) the SFSpeechRecognizer task. Each task covers at most one utterance or ~50 s.
    @MainActor
    private func startLegacyTask() {
        legacyTask?.cancel()
        legacyTask = nil
        guard let rec = legacyRecognizer else { return }
        legacyGeneration += 1
        let g = legacyGeneration
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = true
        req.addsPunctuation = true
        req.taskHint = .dictation
        legacyBox.set(req)
        legacyStartedAt = ProcessInfo.processInfo.systemUptime
        let offset = feeder?.seconds ?? 0
        let feederRef = feeder
        legacyTask = rec.recognitionTask(with: req) { [weak self] result, error in
            let now = feederRef?.seconds ?? offset
            let toks = result.map { SpeechTokens.from($0.bestTranscription, offset: offset, now: now) }
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleLegacy(toks, isFinal: isFinal, failed: failed, through: now, generation: g)
                }
            }
        }
    }

    @MainActor
    private func handleLegacy(_ toks: [VoiceToken]?, isFinal: Bool, failed: Bool, through: Double, generation g: Int) {
        guard isRunning, backend == .legacy, g == legacyGeneration else { return }
        if let toks {
            handleResult(toks, isFinal: isFinal, through: through, generation: generation)
        }
        if isFinal || failed {
            // Task ended (final result, "no speech", timeout...). Start a fresh one, with a short pause if it failed fast.
            let now = ProcessInfo.processInfo.systemUptime
            let quickFail = failed && now - legacyLastError < 1.0
            if failed { legacyLastError = now }
            if quickFail {
                legacyBox.set(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.isRunning, self.backend == .legacy, g == self.legacyGeneration else { return }
                        self.startLegacyTask()
                    }
                }
            } else {
                startLegacyTask()
            }
        }
    }

    @MainActor
    private func handleResult(_ toks: [VoiceToken], isFinal: Bool, through: Double, generation g: Int) {
        guard isRunning, g == generation else { return }
        pipelineRestarts = 0
        let decisions = pipeline.ingest(toks, isFinal: isFinal, through: through, now: ProcessInfo.processInfo.systemUptime,
                                        inTask: openMic, wakePhrase: wakePhrase())
        decisions.forEach(deliver)
        publishPartial()
    }

    @MainActor
    private func tick() {
        guard isRunning else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let f = feeder { pipeline.segmenter.lastVoiceActivity = f.lastVoiceAt }
        // Wait longer when the sentence sounds unfinished (see Endpointer).
        let need = Endpointer.shared.requiredQuiet(for: pipeline.segmenter.pendingText)
        pipeline.segmenter.silenceGap = need
        pipeline.segmenter.splitGap = 2.6
        pipeline.segmenter.maxTextQuiet = need + 1.0
        if let d = pipeline.tick(now: now, inTask: openMic, wakePhrase: wakePhrase()) {
            deliver(d)
            publishPartial()
            if backend == .legacy { startLegacyTask() }   // fresh transcript for the next utterance
            return
        }
        if backend == .legacy {
            let age = now - legacyStartedAt
            if (age > 50 && !pipeline.segmenter.hasPending) || age > 58 {
                if let d = pipeline.flush(inTask: openMic, wakePhrase: wakePhrase()) { deliver(d); publishPartial() }
                startLegacyTask()
            }
        }
    }

    @MainActor
    private func deliver(_ d: CommandRouter.Decision) {
        switch d {
        case .command(let text):
            // The speakers said these words (a video, a call): not the user.
            Task { @MainActor in
                let o = await OutputTranscript.shared.overlapSettled(text)
                if o.words >= 2 && o.share >= 0.6 {
                    LaunchLog.shared.event("voice.echo_words", ["share": (o.share * 100).rounded() / 100, "words": o.words, "text": String(text.prefix(80))])
                    return
                }
                self.deliverCommand(text)
            }
        case .armed:
            LaunchLog.shared.event("voice.armed", [:])
            openConversation()
        case .ignored:
            ignoredCount += 1
            LaunchLog.shared.event("voice.ignored", ["count": ignoredCount])
        }
    }

    @MainActor
    private func deliverCommand(_ text: String) {
            // Was it the Mac's own speakers (a video, a call) rather than the user? (loudness check)
            var heard = text
            if let u = pipeline.lastUtterance, let f = feeder {
                // Map the utterance's end (recognizer audio time) onto the uptime clock.
                let endUptime = ProcessInfo.processInfo.systemUptime - max(0, f.seconds - u.end)
                switch EchoGuard.shared.judge(end: endUptime, duration: u.end - u.start) {
                case .speakers(let c):
                    LaunchLog.shared.event("voice.echo", ["corr": (c * 100).rounded() / 100, "words": text.split(separator: " ").count])
                    return
                case .user(let c):
                    // Audio was playing: let the agent double-check it.
                    LaunchLog.shared.event("voice.over_audio", ["corr": (c * 100).rounded() / 100])
                    heard = "[Heard while the Mac's speakers were playing audio. If this sounds like that audio (a video, song or call) rather than the user talking to you, reply IGNORE.] " + text
                case .quiet:
                    break
                }
            }
            LaunchLog.shared.event("voice.command", ["text": text, "inTask": inTask])
            openConversation()
            onCommand?(heard)
    }

    @MainActor
    private func publishPartial() {
        let text = pipeline.segmenter.pendingText
        guard text != lastPartial else { return }
        lastPartial = text
        onPartial?(text)
    }

    @MainActor
    private func pipelineEnded(error: Error?, generation g: Int) {
        guard isRunning, g == generation else { return }
        LaunchLog.shared.event("voice.pipeline_ended", ["error": error.map { "\($0)" } ?? "none"])
        pipelineRestarts += 1
        let delay = min(30.0, pow(2.0, Double(min(pipelineRestarts, 5))))
        teardown()
        isRunning = true   // stay "on" while we recover
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isRunning else { return }
            Task { @MainActor in
                let ok = SFSpeechRecognizer.authorizationStatus() == .authorized
                self.isRunning = false
                self.starting = true
                self.stopRequested = false
                do {
                    try await self.startPipeline(speechAuthorized: ok)
                    self.starting = false
                } catch is CancellationError {
                    self.starting = false
                    self.teardown()
                } catch {
                    LaunchLog.shared.event("voice.restart_failed", ["error": "\(error)"])
                    self.starting = false
                    self.teardown()
                    self.isRunning = false
                    self.onListeningChange?(false)
                }
            }
        }
    }

    // MARK: Audio engine

    @MainActor
    private func startEngine() throws {
        guard let feeder else { throw ListenerError.noInputDevice }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { throw ListenerError.noInputDevice }
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { buffer, _ in
            feeder.feed(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        }
        engineRetry = 0
    }

    /// Input device or route changed: rebuild the engine on the new device. The recognizer keeps running,
    /// and the feeder rebuilds its converter for the new input format.
    @MainActor
    private func handleConfigurationChange() {
        guard isRunning else { return }
        LaunchLog.shared.event("voice.engine_restart", ["attempt": engineRetry])
        stopEngine()
        let delay = engineRetry == 0 ? 0.25 : min(5.0, 0.5 * Double(engineRetry))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isRunning, self.engine == nil else { return }
                do {
                    try self.startEngine()
                } catch {
                    self.engineRetry += 1
                    LaunchLog.shared.event("voice.engine_error", ["error": "\(error)", "attempt": self.engineRetry])
                    self.handleConfigurationChange()
                }
            }
        }
    }

    @MainActor
    private func stopEngine() {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        configObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
    }

    @MainActor
    private func startTicker() {
        tickTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.05, repeating: 0.05, leeway: .milliseconds(10))
        t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        t.resume()
        tickTimer = t
    }

    // MARK: Teardown

    @MainActor
    private func stopOnMain() {
        let wasRunning = isRunning || starting
        stopRequested = true
        teardown()
        isRunning = false
        if wasRunning {
            LaunchLog.shared.event("voice.stop", [:])
            onListeningChange?(false)
        }
    }

    @MainActor
    private func teardownAudio() {
        stopEngine()
        inputContinuation?.finish()
        inputContinuation = nil
        resultsTask?.cancel()
        resultsTask = nil
        if let a = analyzer { Task { await a.cancelAndFinishNow() } }
        analyzer = nil
        legacyGeneration += 1
        legacyTask?.cancel()
        legacyTask = nil
        legacyBox.set(nil)
        legacyRecognizer = nil
        feeder = nil
    }

    @MainActor
    private func teardown() {
        generation += 1
        tickTimer?.cancel()
        tickTimer = nil
        teardownAudio()
        pipeline.reset()
        if !lastPartial.isEmpty { lastPartial = ""; onPartial?("") }
    }
}
