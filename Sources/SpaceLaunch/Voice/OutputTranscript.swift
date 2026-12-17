import AVFoundation
import Speech

/// Transcribes what the Mac's speakers are playing (fed by EchoGuard's system-audio capture), on
/// device, so speech the mic picked up from a video or call can be recognized by its WORDS rather
/// than by loudness alone, which is robust to music, reverb and loud rooms.
final class OutputTranscript: @unchecked Sendable {
    static let shared = OutputTranscript()

    private let lock = NSLock()
    /// (uptime when heard, normalized words) for the last 30 s.
    private var heard: [(t: Double, words: [String])] = []
    private var feeder: AudioFeeder?
    private var starting = false
    private let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!

    func start() {
        guard feeder == nil, !starting else { return }
        starting = true
        Task.detached(priority: .utility) { [self] in
            defer { starting = false }
            do {
                guard let transcriber = try await Listener.makeTranscriber(live: true) else { return }
                let modules: [any SpeechModule] = [transcriber]
                guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: inFormat) else { return }
                let analyzer = SpeechAnalyzer(modules: modules, options: .init(priority: .utility, modelRetention: .processLifetime))
                try await analyzer.prepareToAnalyze(in: format)
                let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(256))
                try await analyzer.start(inputSequence: stream)
                feeder = AudioFeeder(outFormat: format, measuresVoice: false) { continuation.yield(AnalyzerInput(buffer: $0)) }
                LaunchLog.shared.event("echo.transcript_start")
                for try await r in transcriber.results {
                    let words = Self.words(String(r.text.characters))
                    guard !words.isEmpty else { continue }
                    record(words)
                }
            } catch {
                LaunchLog.shared.event("echo.transcript_error", ["error": "\(error)"])
            }
            feeder = nil
        }
    }

    /// System-audio samples (mono Float32, 48 kHz) from EchoGuard.
    func feed(_ samples: UnsafeBufferPointer<Float>) {
        guard let feeder, !samples.isEmpty,
              let buf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        buf.floatChannelData![0].update(from: samples.baseAddress!, count: samples.count)
        feeder.feed(buf)
    }

    private func record(_ words: [String]) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            heard.append((now, words))
            heard.removeAll { $0.t < now - 30 }
        }
    }

    /// Share (0…1) of `text`'s words that the speakers said in the last `seconds` (plus a grace
    /// period, since the speaker transcript can lag the mic by a moment).
    func overlap(_ text: String, seconds: Double = 20) -> (share: Double, words: Int) {
        let mine = Self.words(text).filter { $0.count >= 3 || Self.keepShort.contains($0) }
        guard !mine.isEmpty else { return (0, 0) }
        let now = ProcessInfo.processInfo.systemUptime
        let pool: Set<String> = lock.withLock {
            Set(heard.filter { $0.t >= now - seconds }.flatMap(\.words))
        }
        guard !pool.isEmpty else { return (0, mine.count) }
        let hit = mine.filter { pool.contains($0) }.count
        return (Double(hit) / Double(mine.count), mine.count)
    }

    /// Waits briefly for the speaker transcript to catch up, then measures overlap.
    func overlapSettled(_ text: String) async -> (share: Double, words: Int) {
        var r = overlap(text)
        if r.share < 0.6 && hasRecentSpeech(within: 3) {
            try? await Task.sleep(nanoseconds: 700_000_000)
            r = overlap(text)
        }
        return r
    }

    func hasRecentSpeech(within s: Double) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock { heard.contains { $0.t >= now - s } }
    }

    private static let keepShort: Set<String> = []
    static func words(_ s: String) -> [String] {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stop.contains($0) }
    }
    /// Words too common to tell two speakers apart.
    private static let stop: Set<String> = [
        "the", "and", "you", "that", "this", "for", "with", "are", "was", "but", "not", "have", "can", "just",
        "like", "what", "its", "it's", "your", "all", "they", "out", "get", "got", "know", "now", "okay", "yeah",
        "there", "about", "one", "from", "his", "her", "she", "him", "our", "who", "will", "how", "then", "them",
        "here", "really", "right", "well", "some", "would", "could", "because", "when", "also", "into", "very",
    ]
}
