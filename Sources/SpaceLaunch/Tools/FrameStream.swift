import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit

/// Monotonic clock in nanoseconds (never jumps with wall-clock changes).
enum Mono {
    static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func ms(_ ns: UInt64) -> Int { Int(ns / 1_000_000) }
    static func since(_ t: UInt64) -> UInt64 { let n = now; return n > t ? n - t : 0 }
}

/// A live, low-rate ScreenCaptureKit stream of the session display (F5).
///
/// - `screenshot` can hand back the latest frame at once instead of a fresh capture.
/// - Settle detection reads which parts of the screen changed and when (from SCStream's own
///   per-frame status and dirty rects, so there is no pixel diffing on the CPU).
///
/// Cheap by design: frames come at the stream's minimum interval only when something on screen
/// changed (SCK delivers nothing while the screen is still), 10 fps for 10 s after an
/// action, 3 fps after that, and the stream stops after `idleStop` without activity.
final class FrameStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = FrameStream()

    /// Master switch (e.g. for a Settings toggle or when capture misbehaves).
    nonisolated(unsafe) static var enabled = true
    static let fastFPS: Int32 = 10
    static let slowFPS: Int32 = 3
    /// Back to the slow rate after this long without activity.
    static let fastWindow: UInt64 = 10_000_000_000
    /// Stop the stream after this long without activity.
    static let idleStop: UInt64 = 20_000_000_000
    /// Changes smaller than this many output pixels (a blinking caret, a cursor sliver) are not
    /// "the screen changed".
    static let minChangeArea: CGFloat = 300

    /// Diagnostics hook (self-test only): receives each frame's raw info.
    nonisolated(unsafe) static var debugSink: ((String) -> Void)?

    struct Change { let t: UInt64; let rects: [CGRect]; let area: CGFloat }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "spacelaunch.framestream", qos: .userInteractive)
    private var stream: SCStream?
    private var key: (display: CGDirectDisplayID, w: Int, h: Int, excludeSelf: Bool)?
    private var starting = false
    private var fast = true
    private var startedAt: UInt64 = 0
    private var lastActivity: UInt64 = 0
    private var latest: CMSampleBuffer?
    private var latestAt: UInt64 = 0
    private var changes: [Change] = []
    private var timer: DispatchSourceTimer?
    private var failures = 0

    private override init() { super.init() }

    // MARK: control

    /// Make sure a stream of `display` at `size` is running (starts it in the background; never
    /// blocks). Also counts as activity.
    func ensure(display: CGDirectDisplayID, size: CGSize, excludeSelf: Bool) {
        guard Self.enabled, CGPreflightScreenCaptureAccess() else { return }
        let w = Int(size.width), h = Int(size.height)
        let needStart: Bool = lock.withLock {
            lastActivity = Mono.now
            if let k = key, k.display == display, k.w == w, k.h == h, k.excludeSelf == excludeSelf, stream != nil || starting {
                return false
            }
            if starting { return false }
            starting = true
            return true
        }
        if needStart {
            Task.detached(priority: .userInitiated) { await self.start(display: display, w: w, h: h, excludeSelf: excludeSelf) }
        } else {
            setFast(true)
        }
    }

    /// Something happened (an action): run at the fast rate for a while.
    func noteActivity() {
        let running = lock.withLock { () -> Bool in lastActivity = Mono.now; return stream != nil }
        if running { setFast(true) }
    }

    func stop() {
        let s: SCStream? = lock.withLock {
            let s = stream
            stream = nil; key = nil; latest = nil; changes.removeAll()
            timer?.cancel(); timer = nil
            return s
        }
        if let s { Task.detached { try? await s.stopCapture() } }
        if s != nil { LaunchLog.shared.event("framestream.stop") }
    }

    /// True when frames are flowing for this display/size and the fast rate has been on long
    /// enough that the latest frame reflects the screen.
    func isLive(display: CGDirectDisplayID, size: CGSize) -> Bool {
        lock.withLock {
            guard let k = key, stream != nil, k.display == display, k.w == Int(size.width), k.h == Int(size.height) else { return false }
            return fast && Mono.since(startedAt) > 250_000_000 && latest != nil
        }
    }

    var isRunning: Bool { lock.withLock { stream != nil } }

    private func setFast(_ on: Bool) {
        let s: SCStream? = lock.withLock {
            guard fast != on, let s = stream else { return nil }
            fast = on
            return s
        }
        guard let s else { return }
        let c = makeConfig(w: lock.withLock { key?.w ?? 0 }, h: lock.withLock { key?.h ?? 0 }, fps: on ? Self.fastFPS : Self.slowFPS)
        s.updateConfiguration(c) { _ in }
    }

    private func makeConfig(w: Int, h: Int, fps: Int32) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = max(2, w)
        c.height = max(2, h)
        c.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.showsCursor = true
        c.queueDepth = 5
        c.preservesAspectRatio = false
        c.colorSpaceName = CGColorSpace.sRGB
        return c
    }

    private func start(display id: CGDirectDisplayID, w: Int, h: Int, excludeSelf: Bool) async {
        // Replace any stream on another display/size.
        let old: SCStream? = lock.withLock { let s = stream; stream = nil; latest = nil; changes.removeAll(); return s }
        if let old { try? await old.stopCapture() }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw ToolError("display \(id) not capturable")
            }
            let me = getpid()
            let own = excludeSelf ? content.applications.filter { $0.processID == me } : []
            let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            let s = SCStream(filter: filter, configuration: makeConfig(w: w, h: h, fps: Self.fastFPS), delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            lock.withLock {
                stream = s
                key = (id, w, h, excludeSelf)
                fast = true
                startedAt = Mono.now
                starting = false
                failures = 0
            }
            startTimer()
            LaunchLog.shared.event("framestream.start", ["display": Int(id), "w": w, "h": h])
        } catch {
            lock.withLock { starting = false; failures += 1; if failures >= 3 { Self.enabled = false } }
            LaunchLog.shared.event("framestream.error", ["error": "\(error)"])
        }
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let idle = self.lock.withLock { Mono.since(self.lastActivity) }
            if idle > Self.idleStop { self.stop() }
            else if idle > Self.fastWindow { self.setFast(false) }
        }
        lock.withLock { timer?.cancel(); timer = t }
        t.resume()
    }

    // MARK: SCStream callbacks

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = atts.first,
              let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let w = CGFloat(CVPixelBufferGetWidth(pb)), h = CGFloat(CVPixelBufferGetHeight(pb))
        if let sink = Self.debugSink { sink("buffer \(Int(w))x\(Int(h)) info \(info.map { "\($0.key.rawValue)=\($0.value)" }.sorted().joined(separator: " ; "))") }
        var rects: [CGRect] = []
        if let dicts = info[.dirtyRects] as? [NSDictionary] {
            rects = dicts.compactMap { CGRect(dictionaryRepresentation: $0) }
        }
        let scale = Self.dirtyScale(rects, bufferSize: CGSize(width: w, height: h), info: info)
        if scale != 1 { rects = rects.map { CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale) } }
        if rects.isEmpty { rects = [CGRect(x: 0, y: 0, width: w, height: h)] }
        let area = rects.reduce(0) { $0 + $1.width * $1.height }
        let now = Mono.now
        lock.withLock {
            latest = sb
            latestAt = now
            changes.append(Change(t: now, rects: rects, area: area))
            if changes.count > 200 { changes.removeFirst(changes.count - 200) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock {
            if self.stream === stream { self.stream = nil; key = nil; latest = nil; timer?.cancel(); timer = nil }
        }
        LaunchLog.shared.event("framestream.stopped", ["error": "\(error)"])
    }

    /// Dirty rects are documented loosely; if any lies outside the output buffer they must be in
    /// the display's native pixels, so scale them into buffer pixels.
    static func dirtyScale(_ rects: [CGRect], bufferSize: CGSize, info: [SCStreamFrameInfo: Any]) -> CGFloat {
        guard !rects.isEmpty else { return 1 }
        let fits = rects.allSatisfy { $0.maxX <= bufferSize.width + 1 && $0.maxY <= bufferSize.height + 1 }
        if fits { return 1 }
        if let content = info[.contentRect] as? NSDictionary, let r = CGRect(dictionaryRepresentation: content),
           let sf = info[.scaleFactor] as? CGFloat, sf > 0, r.width > 0 {
            return bufferSize.width / (r.width * sf)
        }
        let maxX = rects.map(\.maxX).max() ?? bufferSize.width
        return maxX > 0 ? min(1, bufferSize.width / maxX) : 1
    }

    // MARK: queries

    /// A coarse grid (64×40 cells) over the frame marking where the screen was already changing.
    struct Mask: CustomStringConvertible {
        static let cols = 64, rows = 40
        let size: CGSize
        var bits = [Bool](repeating: false, count: cols * rows)
        var covered: Int { bits.filter { $0 }.count }
        var description: String { "\(covered)/\(Self.cols * Self.rows) cells" }

        /// Grid cells a rect touches.
        static func cells(_ r: CGRect, size: CGSize) -> [Int] {
            guard size.width > 0, size.height > 0, r.width > 0, r.height > 0 else { return [] }
            let cw = size.width / CGFloat(cols), ch = size.height / CGFloat(rows)
            let c0 = max(0, Int((r.minX / cw).rounded(.down))), c1 = min(cols, Int((r.maxX / cw).rounded(.up)))
            let r0 = max(0, Int((r.minY / ch).rounded(.down))), r1 = min(rows, Int((r.maxY / ch).rounded(.up)))
            guard c0 < c1, r0 < r1 else { return [] }
            var out: [Int] = []
            for y in r0..<r1 { for x in c0..<c1 { out.append(y * cols + x) } }
            return out
        }
        mutating func add(_ r: CGRect) { for i in Self.cells(r, size: size) { bits[i] = true } }
        /// Area (frame pixels) of the change outside the mask, counted in whole cells.
        func uncoveredArea(_ rects: [CGRect]) -> CGFloat {
            var seen = Set<Int>()
            for r in rects { for i in Self.cells(r, size: size) where !bits[i] { seen.insert(i) } }
            return CGFloat(seen.count) * (size.width / CGFloat(Self.cols)) * (size.height / CGFloat(Self.rows))
        }
    }

    /// Where the screen kept changing between `from` and `to` (nil unless at least 2 frames changed).
    func animatedMask(from: UInt64, to: UInt64) -> Mask? {
        lock.withLock {
            guard let k = key else { return nil }
            var m = Mask(size: CGSize(width: k.w, height: k.h))
            var n = 0
            for c in changes where c.t > from && c.t <= to && c.area >= Self.minChangeArea {
                n += 1
                for r in c.rects { m.add(r) }
            }
            return n >= 2 ? m : nil
        }
    }

    /// Significant changes after `since`, ignoring parts of the screen in `ignoring` (places that
    /// were already animating before the action: a playing video, a ticking clock).
    func significantChanges(since: UInt64, ignoring: Mask?) -> (count: Int, last: UInt64?) {
        lock.withLock {
            var n = 0
            var last: UInt64?
            for c in changes where c.t > since {
                let area = ignoring.map { $0.uncoveredArea(c.rects) } ?? c.area
                if area >= Self.minChangeArea { n += 1; last = c.t }
            }
            return (n, last)
        }
    }

    /// Output frame size (pixels) of the running stream.
    var frameSize: CGSize? { lock.withLock { key.map { CGSize(width: $0.w, height: $0.h) } } }

    /// The latest frame as a CGImage (a copy; the stream keeps running).
    func latestImage() -> CGImage? {
        guard let sb = lock.withLock({ latest }), let pb = CMSampleBufferGetImageBuffer(sb) else { return nil }
        return Self.image(from: pb)
    }

    static func image(from pb: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        let data = Data(bytes: base, count: bpr * h)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Small grayscale thumbnails of a screen region, for "did this area move?" checks (auto_scroll's
/// end-of-page detection in apps with no AX scroll bar, like Chrome).
enum ScreenProbe {
    /// A `side`×`side` grayscale thumbnail of the global rect, SpaceLaunch's own windows excluded.
    static func thumbnail(of rect: CGRect, side: Int = 64) async -> [UInt8]? {
        guard CGPreflightScreenCaptureAccess(), rect.width >= 4, rect.height >= 4 else { return nil }
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: rect.midX, y: rect.midY), 1, &id, &count) == .success, count > 0,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
        let bounds = CGDisplayBounds(id)
        let local = rect.intersection(bounds).offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        guard local.width >= 4, local.height >= 4 else { return nil }
        let me = getpid()
        let own = ComputerDriver.captureOwnWindows ? [] : content.applications.filter { $0.processID == me }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let c = SCStreamConfiguration()
        c.sourceRect = local
        c.width = side
        c.height = side
        c.showsCursor = false
        c.preservesAspectRatio = false
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: c) else { return nil }
        return gray(img, side: side)
    }

    /// Synchronous wrapper for background threads (blocks the calling thread, never the main one).
    static func thumbnailBlocking(of rect: CGRect, side: Int = 64, timeout: Double = 1) -> [UInt8]? {
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task.detached { box.value = await thumbnail(of: rect, side: side); sem.signal() }
        return sem.wait(timeout: .now() + timeout) == .success ? box.value : nil
    }

    private final class Box: @unchecked Sendable { var value: [UInt8]? }

    static func gray(_ img: CGImage, side: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: side * side)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return ok ? buf : nil
    }

    /// Mean absolute difference (0…255) between two thumbnails.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255 }
        var s = 0
        for i in 0..<a.count { s += abs(Int(a[i]) - Int(b[i])) }
        return Double(s) / Double(a.count)
    }
}
