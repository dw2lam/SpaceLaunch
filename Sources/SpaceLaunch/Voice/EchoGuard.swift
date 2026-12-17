import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// Tells the user's voice apart from audio the Mac itself is playing (a YouTube video, a podcast,
/// a call) that the mic picks up from the speakers.
///
/// It listens to the Mac's own sound output (ScreenCaptureKit audio, SpaceLaunch excluded) and
/// keeps a loudness envelope of it and of the mic, in 20 ms steps. When an utterance comes in, the
/// two envelopes are compared over that stretch of time: speech from the speakers rises and falls
/// in step with the output (high correlation, allowing for the room's delay); the user's own voice
/// doesn't. With headphones the mic doesn't hear the output, so nothing is ever blocked.
final class EchoGuard: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = EchoGuard()

    enum Verdict {
        /// No meaningful system audio during the utterance.
        case quiet
        /// The utterance tracks the speaker output: drop it.
        case speakers(Double)
        /// Audio was playing but the utterance doesn't track it (likely the user talking over it).
        case user(Double)
    }

    let mic = EnvelopeRing()
    let output = EnvelopeRing()
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "spacelaunch.echoguard")
    private var starting = false

    /// Starts listening to the Mac's sound output. Needs Screen Recording; safe to call repeatedly.
    func start() {
        guard stream == nil, !starting, CGPreflightScreenCaptureAccess() else { return }
        starting = true
        Task {
            defer { starting = false }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else { return }
                let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.capturesAudio = true
                cfg.excludesCurrentProcessAudio = true
                cfg.sampleRate = 48_000
                cfg.channelCount = 1
                // Video is required but unused: keep it tiny and rare.
                cfg.width = 2
                cfg.height = 2
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                cfg.queueDepth = 3
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
                try await s.startCapture()
                stream = s
                LaunchLog.shared.event("echo.start")
                OutputTranscript.shared.start()
            } catch {
                LaunchLog.shared.event("echo.error", ["error": "\(error)"])
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        LaunchLog.shared.event("echo.stopped", ["error": "\(error)"])
        self.stream = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.start() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid else { return }
        let now = ProcessInfo.processInfo.systemUptime
        try? sb.withAudioBufferList { list, _ in
            guard let buf = list.first, let data = buf.mData else { return }
            let n = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: n)
            output.push(samples: samples, sampleRate: 48_000, endingAt: now)
            OutputTranscript.shared.feed(samples)
        }
    }

    /// Test: record the mic with and without Apple's voice processing (echo cancellation) while
    /// whatever is playing plays, and report how much of the speaker audio each one picks up.
    static func echoTest() async -> String {
        let g = EchoGuard.shared
        g.start()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        var lines: [String] = []
        for (n, vp) in [true, false, true].enumerated() {
            let advanced = n == 2
            let ring = EnvelopeRing()
            let engine = AVAudioEngine()
            do {
                if vp {
                    try engine.inputNode.setVoiceProcessingEnabled(true)
                    engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                        .init(enableAdvancedDucking: ObjCBool(advanced), duckingLevel: .min)
                }
                let fmt = engine.inputNode.outputFormat(forBus: 0)
                engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: fmt) { buf, _ in
                    guard let ch = buf.floatChannelData else { return }
                    ring.push(samples: UnsafeBufferPointer(start: ch[0], count: Int(buf.frameLength)),
                              sampleRate: fmt.sampleRate, endingAt: ProcessInfo.processInfo.systemUptime)
                }
                if vp { _ = engine.outputNode }   // VP needs the IO unit's output side too
                try engine.start()
            } catch { lines.append("vp=\(vp): failed \(error)"); continue }
            let t0 = ProcessInfo.processInfo.systemUptime
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            let t1 = ProcessInfo.processInfo.systemUptime
            engine.stop(); engine.inputNode.removeTap(onBus: 0)
            if vp { try? engine.inputNode.setVoiceProcessingEnabled(false) }
            let out = g.output.envelope(from: t0 + 0.3, to: t1 - 0.1)
            let mic = ring.envelope(from: t0 + 0.3, to: t1 - 0.1)
            let loud = out.filter { $0 > -45 }.count
            var best = -1.0
            for lag in -5...20 { best = max(best, correlation(out, mic, lag: lag)) }
            let meanMic = mic.reduce(0, +) / Double(max(mic.count, 1))
            let meanOut = out.reduce(0, +) / Double(max(out.count, 1))
            lines.append(String(format: "vp=%@ playing=%d%% out=%.1f dB mic=%.1f dB corr=%.2f", vp ? (advanced ? "on+adv" : "on ") : "off", loud * 100 / max(out.count, 1), meanOut, meanMic, best))
        }
        return lines.joined(separator: "\n")
    }

    /// Did the utterance that ended around `end` (uptime) and lasted `duration` s come from the speakers?
    func judge(end: Double, duration: Double) -> Verdict {
        let from = end - max(duration, 0.6) - 0.2
        let to = end + 0.1
        let out = output.envelope(from: from, to: to)
        let mic = mic.envelope(from: from, to: to)
        guard out.count >= 10, mic.count == out.count else { return .quiet }
        // Is anything really playing? (RMS around -45 dBFS or louder, for a fair share of the time.)
        let loud = out.filter { $0 > -45 }.count
        guard Double(loud) / Double(out.count) > 0.25 else { return .quiet }
        // Best correlation over lags of -100…+400 ms (the mic hears the speakers a little later).
        var best = -1.0, bestLag = 0
        for lag in -5...20 {
            let c = Self.correlation(out, mic, lag: lag)
            if c > best { best = c; bestLag = lag }
        }
        // Does the mic hear more than the speakers explain? Predict the mic from the output (same
        // shape, fixed room loss) and count loud frames well above the prediction: that's a voice
        // that isn't coming out of the speakers.
        let excess = Self.excessFraction(out, mic, lag: bestLag)
        // Near-identical rise and fall is the speakers, whatever else the mic hears.
        if best >= 0.85 { return .speakers(best) }
        return best > 0.6 && excess < 0.15 ? .speakers(best) : .user(best)
    }

    private static func excessFraction(_ out: [Double], _ mic: [Double], lag: Int) -> Double {
        var diffs: [Double] = []
        var pairs: [(o: Double, m: Double)] = []
        for i in 0..<out.count {
            let j = i + lag
            guard j >= 0, j < mic.count else { continue }
            pairs.append((out[i], mic[j]))
            if out[i] > -45 { diffs.append(mic[j] - out[i]) }
        }
        guard diffs.count >= 5 else { return 1 }
        let roomLoss = diffs.sorted()[diffs.count / 2]   // median mic − output, in dB
        let micFloor = pairs.map(\.m).sorted()[pairs.count / 5]
        let voiced = pairs.filter { $0.m > micFloor + 10 }
        guard !voiced.isEmpty else { return 0 }
        let extra = voiced.filter { $0.m - ($0.o + roomLoss) > 8 }
        return Double(extra.count) / Double(voiced.count)
    }

    /// Is what the mic hears right now (the last ~2.5 s) just the speakers? For live captions.
    func hearingSpeakersNow() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if case .speakers = judge(end: now - 0.05, duration: 2.2) { return true }
        return false
    }

    /// Pearson correlation of a[i] with b[i + lag], in dB.
    private static func correlation(_ a: [Double], _ b: [Double], lag: Int) -> Double {
        var xs: [Double] = [], ys: [Double] = []
        for i in 0..<a.count {
            let j = i + lag
            guard j >= 0, j < b.count else { continue }
            xs.append(a[i]); ys.append(b[j])
        }
        guard xs.count >= 10 else { return -1 }
        let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for k in 0..<xs.count {
            let dx = xs[k] - mx, dy = ys[k] - my
            sxy += dx * dy; sxx += dx * dx; syy += dy * dy
        }
        guard sxx > 1e-6, syy > 1e-6 else { return 0 }
        return sxy / (sxx * syy).squareRoot()
    }
}

/// Loudness in 20 ms steps (dBFS), the last 30 s, stamped with `systemUptime`.
final class EnvelopeRing: @unchecked Sendable {
    static let step = 0.02
    private let lock = NSLock()
    private var frames: [(t: Double, db: Double)] = []

    func push(samples: UnsafeBufferPointer<Float>, sampleRate: Double, endingAt end: Double) {
        let per = Int(sampleRate * Self.step)
        guard per > 0, samples.count >= per else { return }
        let chunks = samples.count / per
        var new: [(Double, Double)] = []
        new.reserveCapacity(chunks)
        for c in 0..<chunks {
            var sum: Float = 0
            for i in (c * per)..<((c + 1) * per) { sum += samples[i] * samples[i] }
            let rms = Double((sum / Float(per)).squareRoot())
            let t = end - Double(chunks - c) * Self.step
            new.append((t, 20 * log10(max(rms, 1e-5))))
        }
        lock.lock()
        frames.append(contentsOf: new)
        if let last = frames.last?.t, let firstKeep = frames.firstIndex(where: { $0.t > last - 30 }), firstKeep > 0 {
            frames.removeFirst(firstKeep)
        }
        lock.unlock()
    }

    /// Resampled onto a fixed 20 ms grid (silence where there's no data).
    func envelope(from: Double, to: Double) -> [Double] {
        let n = Int((to - from) / Self.step)
        guard n > 0 else { return [] }
        var grid = [Double](repeating: -100, count: n)
        lock.lock()
        let snapshot = frames.filter { $0.t >= from && $0.t < to }
        lock.unlock()
        for f in snapshot {
            let i = Int((f.t - from) / Self.step)
            if i >= 0 && i < n { grid[i] = max(grid[i], f.db) }
        }
        // Fill small gaps by carrying the previous value forward.
        for i in 1..<n where grid[i] == -100 && grid[i - 1] > -100 { grid[i] = grid[i - 1] }
        return grid
    }
}
