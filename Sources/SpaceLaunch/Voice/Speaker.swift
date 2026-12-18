import AVFoundation
import Foundation

/// Speaks short replies with the best installed system voice. Silent unless `enabled`.
final class Speaker {
    /// Off by default; nothing is ever spoken while false.
    var enabled: Bool = false {
        didSet { if !enabled { stopSpeaking() } }
    }

    /// Called on the main thread when speech starts or stops.
    var onSpeakingChange: ((Bool) -> Void)?

    /// True while speaking and for a short tail afterwards (room echo), so the integrator can
    /// drop utterances the listener picks up from the speakers. Thread-safe.
    var isSpeaking: Bool {
        lock.withLock { _speaking || ProcessInfo.processInfo.systemUptime < _quietUntil }
    }

    static let maxCharacters = 200
    /// Extra time after speech ends during which `isSpeaking` stays true.
    static let echoTail: TimeInterval = 0.6

    private let lock = NSLock()
    private var _speaking = false
    private var _quietUntil: TimeInterval = 0
    private var synthesizer: AVSpeechSynthesizer?
    private var delegateProxy: DelegateProxy?
    private lazy var voice: AVSpeechSynthesisVoice? = Self.bestVoice()

    init() {}

    /// Speaks `text`, interrupting anything currently being said. No-op unless `enabled`.
    func say(_ text: String) {
        guard enabled else { return }
        let line = Self.shorten(text)
        guard !line.isEmpty else { return }
        onMain {
            guard self.enabled else { return }
            let synth = self.ensureSynthesizer()
            if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
            let u = AVSpeechUtterance(string: line)
            u.voice = self.voice
            u.rate = AVSpeechUtteranceDefaultSpeechRate
            u.prefersAssistiveTechnologySettings = false
            self.setSpeaking(true)
            synth.speak(u)
        }
    }

    func stopSpeaking() {
        onMain {
            guard let synth = self.synthesizer, synth.isSpeaking else { return }
            synth.stopSpeaking(at: .immediate)
        }
    }

    // MARK: Internals

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let s = synthesizer { return s }
        let s = AVSpeechSynthesizer()
        let proxy = DelegateProxy { [weak self] speaking in self?.setSpeaking(speaking) }
        s.delegate = proxy
        synthesizer = s
        delegateProxy = proxy
        return s
    }

    private func setSpeaking(_ on: Bool) {
        let changed: Bool = lock.withLock {
            let was = _speaking
            _speaking = on
            if !on { _quietUntil = ProcessInfo.processInfo.systemUptime + Self.echoTail }
            return was != on
        }
        if changed { onMain { self.onSpeakingChange?(on) } }
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Trims to ~200 characters, preferring a sentence end, then a word boundary.
    static func shorten(_ text: String) -> String {
        let t = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > maxCharacters else { return t }
        let head = String(t.prefix(maxCharacters))
        if let r = head.range(of: "[.!?](\\s|$)", options: [.regularExpression, .backwards]),
           head.distance(from: head.startIndex, to: r.lowerBound) >= maxCharacters / 3 {
            return String(head[...r.lowerBound])
        }
        if let sp = head.lastIndex(of: " ") { return String(head[..<sp]) + "." }
        return head
    }

    /// The most natural on-device voice for the user's language: Apple's Siri neural voices first,
    /// then premium > enhanced > default. Never a novelty voice. Nothing goes over the network.
    static func bestVoice() -> AVSpeechSynthesisVoice? {
        let lang = AVSpeechSynthesisVoice.currentLanguageCode()
        let prefix = String(lang.prefix(2))
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice)
        }
        func rank(_ v: AVSpeechSynthesisVoice) -> Int {
            var r = v.quality.rawValue * 10
            if v.identifier.contains(".siri.") { r += 25 }
            if v.identifier.hasSuffix(".Nora") { r += 1 }   // a warm, clear default among the Siri voices
            if v.language == lang { r += 5 }
            return r
        }
        let sameLang = candidates.filter { $0.language == lang }
        let pool = sameLang.isEmpty ? candidates.filter { $0.language.hasPrefix(prefix) } : sameLang
        return pool.max(by: { rank($0) < rank($1) }) ?? AVSpeechSynthesisVoice(language: lang)
    }

    private final class DelegateProxy: NSObject, AVSpeechSynthesizerDelegate {
        let changed: (Bool) -> Void
        init(_ changed: @escaping (Bool) -> Void) { self.changed = changed }
        func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart u: AVSpeechUtterance) { changed(true) }
        func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { if !s.isSpeaking { changed(false) } }
        func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { if !s.isSpeaking { changed(false) } }
    }
}
