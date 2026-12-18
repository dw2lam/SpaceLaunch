import AppKit
import Carbon.HIToolbox
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// How quickly SpaceLaunch acts (A9). Read anywhere; the Settings UI writes it.
enum ActionSpeed: String, CaseIterable, Sendable {
    case deliberate, balanced, fast

    var label: String {
        switch self {
        case .deliberate: return "Deliberate"
        case .balanced: return "Balanced"
        case .fast: return "Fast"
        }
    }
    /// Ghost-cursor flight time.
    var ghostSeconds: Double {
        switch self {
        case .deliberate: return 0.22
        case .balanced: return 0.12
        case .fast: return 0.07
        }
    }
    /// Only Deliberate waits for the ghost to land before acting; the others act at once.
    var awaitGhost: Bool { self == .deliberate }
    /// How long the UI must be still before an action counts as settled.
    var quietMs: Int {
        switch self {
        case .deliberate: return 250
        case .balanced: return 150
        case .fast: return 100
        }
    }
}

/// Drives the real Mac for Claude's `computer_toolset_20260801` client toolset: screenshots
/// via ScreenCaptureKit, mouse and keyboard via tagged CGEvents.
///
/// Coordinate spaces:
///  - screenshot pixels: what Claude sees and sends. One fixed size per session (the display
///    under the mouse at `beginSession()`, long edge <= 1280, never upscaled from points).
///  - global: Quartz global display points (origin top-left of the main display, y down),
///    the space CGEvent and CGDisplayBounds use.
///  - window-image pixels (P5): a `WindowCapture` of one window at higher detail; map with
///    `WindowCapture.toGlobal` / `ComputerDriver.mapWindow`.
///
/// Every click, key, type, scroll and drag waits for the UI to settle (Settle, not a fixed
/// sleep) and reports its effect ("focus → AXTextField \"Search\"", "nothing changed").
///
/// Thread-safe: all mutable state sits behind a lock, and tools may run on any task.
final class ComputerDriver: ToolProvider, @unchecked Sendable {

    // MARK: tuning

    /// Longest screenshot edge, in pixels.
    static let maxLongEdge: CGFloat = 1280
    /// Image limits of the models that support computer_toolset_20260801 (docs: 2,576 px long
    /// edge and 4,784 visual tokens, tokens = ceil(w/28) * ceil(h/28)).
    static let modelMaxLongEdge: CGFloat = 2576
    static let modelMaxVisualTokens = 4784
    static let jpegQuality: CGFloat = 0.7
    /// UTF-16 units per synthetic unicode keystroke in `type`.
    static let typeChunk = 20
    /// Text longer than this is pasted (pasteboard saved and restored) instead of typed.
    static let pasteThreshold = 200
    /// Lines scrolled per wheel click.
    static let linesPerClick: Int32 = 3
    static let maxDuration: Double = 30
    static let maxScrollAmount = 50
    static let maxRepeat = 100
    /// How long a cached SCShareableContent stays valid.
    static let contentCacheTTL: TimeInterval = 2
    /// Mouse/scroll event rate for smooth gestures.
    static let gestureHz: Double = 120

    /// A9: action speed (Settings → Action speed). Persisted in UserDefaults.
    nonisolated(unsafe) static var actionSpeed: ActionSpeed =
        ActionSpeed(rawValue: UserDefaults.standard.string(forKey: "SpaceLaunch.actionSpeed") ?? "") ?? .balanced {
        didSet { UserDefaults.standard.set(actionSpeed.rawValue, forKey: "SpaceLaunch.actionSpeed") }
    }

    /// Test hook: include SpaceLaunch's own windows in captures (the self-test draws its targets
    /// in its own windows). Never set in the shipping app.
    nonisolated(unsafe) static var captureOwnWindows = false

    // MARK: state (guarded by `lock`)

    private let lock = NSLock()
    private var _sessionStarted = false
    private var _displayID: CGDirectDisplayID = CGMainDisplayID()
    private var _screenshotSize: CGSize = .zero
    private var _cachedContent: SCShareableContent?
    private var _cachedAt: Date = .distantPast
    private var _leftButtonDown = false

    private let source = CGEventSource(stateID: .hidSystemState)

    init() {}

    /// The fixed screenshot size for this session, in pixels.
    private(set) var screenshotSize: CGSize {
        get { ensureSession(); lock.lock(); defer { lock.unlock() }; return _screenshotSize }
        set { lock.lock(); _screenshotSize = newValue; lock.unlock() }
    }

    /// The display screenshots come from this session.
    var sessionDisplayID: CGDirectDisplayID {
        ensureSession(); lock.lock(); defer { lock.unlock() }; return _displayID
    }

    /// Start a session: pick the display under the mouse and fix the screenshot size for it.
    /// Call at the start of every task.
    func beginSession() {
        let cursor = Self.currentCursor()
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(cursor, 1, &id, &count) != .success || count == 0 {
            id = CGMainDisplayID()
        }
        use(display: id)
        startFrameStream()
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            DispatchQueue.global(qos: .userInitiated).async { AXActivity.shared.watch(pid) }
        }
    }

    /// Point screenshots at the display showing the frontmost app's window. Returns a note for the
    /// model when that changed which display screenshots show (coordinates change with it).
    func followFrontmostWindow() -> String? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let win = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }),
              let b = win[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b) else { return nil }
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: r.midX, y: r.midY), 1, &id, &count) == .success, count > 0,
              id != sessionDisplayID else { return nil }
        use(display: id)
        startFrameStream()
        let size = screenshotSize
        let name = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }?.localizedName ?? "the other display"
        return "Screenshots now show \(name) (\(Int(size.width))x\(Int(size.height))), where this window is. Earlier screenshot coordinates no longer apply."
    }

    private func use(display id: CGDirectDisplayID) {
        let size = Self.screenshotSize(forDisplayPoints: CGDisplayBounds(id).size)
        lock.lock()
        _displayID = id
        _screenshotSize = size
        _sessionStarted = true
        _cachedContent = nil
        lock.unlock()
        LaunchLog.shared.event("session", ["display": Int(id), "w": Int(size.width), "h": Int(size.height)])
    }

    private func ensureSession() {
        lock.lock(); let started = _sessionStarted; lock.unlock()
        if !started { beginSession() }
    }

    /// Keep the live frame stream (F5) running on the session display. Non-blocking.
    func startFrameStream() {
        guard let g = try? geometry() else { return }
        FrameStream.shared.ensure(display: g.id, size: g.size, excludeSelf: !Self.captureOwnWindows)
    }

    /// Current display bounds in global points, plus the session's screenshot size.
    private func geometry() throws -> (bounds: CGRect, size: CGSize, id: CGDirectDisplayID) {
        ensureSession()
        lock.lock(); let id = _displayID; let size = _screenshotSize; lock.unlock()
        let bounds = CGDisplayBounds(id)
        guard bounds.width > 0, bounds.height > 0 else {
            throw ToolError("The display SpaceLaunch was working on is gone. Take a new screenshot after the session restarts.")
        }
        return (bounds, size, id)
    }

    // MARK: coordinate mapping

    /// Screenshot pixel -> global point. Throws if outside the screenshot; never clamps.
    func screenshotToGlobal(_ p: CGPoint) throws -> CGPoint {
        let g = try geometry()
        return try Self.map(screenshot: p, size: g.size, bounds: g.bounds)
    }

    /// Global point -> screenshot pixel, or nil if the point is on another display.
    func globalToScreenshot(_ p: CGPoint) -> CGPoint? {
        guard let g = try? geometry() else { return nil }
        return Self.unmap(global: p, size: g.size, bounds: g.bounds)
    }

    /// Converts a length in screenshot pixels to global points (uses the horizontal scale).
    func screenshotLengthToGlobal(_ l: CGFloat) -> CGFloat {
        guard let g = try? geometry(), g.size.width > 0 else { return l }
        return l * g.bounds.width / g.size.width
    }

    /// A global rect -> the part of it inside the session screenshot, in screenshot pixels.
    func globalRectToScreenshot(_ r: CGRect) -> CGRect? {
        guard let g = try? geometry() else { return nil }
        return Self.unmapRect(global: r, size: g.size, bounds: g.bounds)
    }

    /// Screenshot pixel of ANY display -> global point (for pointing at a display that isn't the
    /// session's, e.g. "[POINT:x,y:label:screen2]"). Uses the same sizing rule as screenshots.
    static func globalPoint(fromScreenshot p: CGPoint, display: CGDirectDisplayID) -> CGPoint? {
        let bounds = CGDisplayBounds(display)
        guard bounds.width > 0 else { return nil }
        return try? map(screenshot: p, size: screenshotSize(forDisplayPoints: bounds.size), bounds: bounds)
    }

    static func screenshotSize(forDisplayPoints pts: CGSize) -> CGSize {
        guard pts.width > 0, pts.height > 0 else { return CGSize(width: maxLongEdge, height: 800) }
        let scale = min(1, maxLongEdge / max(pts.width, pts.height))
        return CGSize(width: max(1, (pts.width * scale).rounded()), height: max(1, (pts.height * scale).rounded()))
    }

    static func map(screenshot p: CGPoint, size: CGSize, bounds: CGRect) throws -> CGPoint {
        guard p.x.isFinite, p.y.isFinite, p.x >= 0, p.y >= 0, p.x < size.width, p.y < size.height else {
            throw ToolError("Coordinate (\(fmt(p.x)), \(fmt(p.y))) is outside the screenshot (\(Int(size.width))x\(Int(size.height))). Nothing was done.")
        }
        return CGPoint(x: bounds.minX + p.x * bounds.width / size.width,
                       y: bounds.minY + p.y * bounds.height / size.height)
    }

    static func unmap(global p: CGPoint, size: CGSize, bounds: CGRect) -> CGPoint? {
        guard p.x >= bounds.minX, p.x < bounds.maxX, p.y >= bounds.minY, p.y < bounds.maxY else { return nil }
        return CGPoint(x: (p.x - bounds.minX) * size.width / bounds.width,
                       y: (p.y - bounds.minY) * size.height / bounds.height)
    }

    static func unmapRect(global r: CGRect, size: CGSize, bounds: CGRect) -> CGRect? {
        let c = r.intersection(bounds)
        guard !c.isNull, c.width > 0, c.height > 0 else { return nil }
        let kx = size.width / bounds.width, ky = size.height / bounds.height
        return CGRect(x: (c.minX - bounds.minX) * kx, y: (c.minY - bounds.minY) * ky, width: c.width * kx, height: c.height * ky)
    }

    /// Window-image pixel -> global point (P5). `frame` is the window frame in global points.
    static func mapWindow(image p: CGPoint, imageSize: CGSize, frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + p.x * frame.width / imageSize.width,
                y: frame.minY + p.y * frame.height / imageSize.height)
    }

    /// Global point -> window-image pixel, or nil outside the window.
    static func unmapWindow(global p: CGPoint, imageSize: CGSize, frame: CGRect) -> CGPoint? {
        guard p.x >= frame.minX, p.x < frame.maxX, p.y >= frame.minY, p.y < frame.maxY else { return nil }
        return CGPoint(x: (p.x - frame.minX) * imageSize.width / frame.width,
                       y: (p.y - frame.minY) * imageSize.height / frame.height)
    }

    /// Affine map window-image pixel -> session screenshot pixel: (ox + ix*kx, oy + iy*ky).
    static func windowToScreenshot(frame: CGRect, imageSize: CGSize, displayBounds b: CGRect, screenshotSize s: CGSize) -> (ox: CGFloat, oy: CGFloat, kx: CGFloat, ky: CGFloat) {
        let sx = s.width / b.width, sy = s.height / b.height
        return ((frame.minX - b.minX) * sx, (frame.minY - b.minY) * sy,
                frame.width / imageSize.width * sx, frame.height / imageSize.height * sy)
    }

    func windowToScreenshot(_ cap: WindowCapture) -> (ox: CGFloat, oy: CGFloat, kx: CGFloat, ky: CGFloat) {
        let g = (try? geometry()) ?? (bounds: CGDisplayBounds(CGMainDisplayID()), size: screenshotSize, id: CGMainDisplayID())
        return Self.windowToScreenshot(frame: cap.frame, imageSize: cap.imageSize, displayBounds: g.bounds, screenshotSize: g.size)
    }

    /// Visual tokens an image costs (docs: ceil(w/28) * ceil(h/28)).
    static func visualTokens(_ s: CGSize) -> Int { Int(ceil(s.width / 28) * ceil(s.height / 28)) }

    /// Output size for a window capture: native pixels at most, long edge <= min(maxLongEdge,
    /// model limit), visual tokens <= the model limit, aspect ratio kept.
    static func windowImageSize(framePoints: CGSize, backingScale: CGFloat, maxLongEdge: CGFloat) -> CGSize {
        guard framePoints.width > 0, framePoints.height > 0 else { return CGSize(width: 1, height: 1) }
        let native = CGSize(width: framePoints.width * backingScale, height: framePoints.height * backingScale)
        let cap = min(maxLongEdge, modelMaxLongEdge)
        var s = min(1, cap / max(native.width, native.height))
        func size(_ s: CGFloat) -> CGSize {
            CGSize(width: max(1, (native.width * s).rounded(.down)), height: max(1, (native.height * s).rounded(.down)))
        }
        while visualTokens(size(s)) > modelMaxVisualTokens { s *= 0.98 }
        return size(s)
    }

    private static func fmt(_ v: CGFloat) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.1f", Double(v))
    }

    static func currentCursor() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    // MARK: ToolProvider

    /// `wait` is withheld (A4): actions settle by themselves and `wait_for` covers real loads.
    var toolDefinitions: [JSON] {
        [["type": "computer_toolset_20260801", "configs": ["wait": ["enabled": false] as JSON] as JSON]]
    }

    func handles(name: String, toolset: String?) -> Bool { toolset == "computer" }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        switch name {
        case "screenshot":
            return .image(try await captureScreenshot())
        case "zoom":
            return .image(try await zoom(input))
        case "left_click": return try await click(.left, count: 1, input)
        case "right_click": return try await click(.right, count: 1, input)
        case "middle_click": return try await click(.middle, count: 1, input)
        case "double_click": return try await click(.left, count: 2, input)
        case "triple_click": return try await click(.left, count: 3, input)
        case "left_click_drag": return try await drag(input)
        case "mouse_move": return try await mouseMove(input)
        case "left_mouse_down": return try await mouseButton(down: true)
        case "left_mouse_up": return try await mouseButton(down: false)
        case "cursor_position":
            let c = Self.currentCursor()
            guard let p = globalToScreenshot(c) else {
                return .ok("The cursor is on another display, outside the screenshot.")
            }
            return .ok("X=\(Int(p.x.rounded(.down))),Y=\(Int(p.y.rounded(.down)))")
        case "scroll": return try await scroll(input)
        case "type": return try await typeText(input)
        case "key": return try await key(input)
        case "hold_key": return try await holdKey(input)
        case "wait":
            throw ToolError("wait is disabled: every action already waits until the screen settles. To wait for something to load or appear, use wait_for.")
        default:
            throw ToolError("Unknown computer action '\(name)'.")
        }
    }

    // MARK: screenshots

    /// Full screenshot of the session display at `screenshotSize`, SpaceLaunch's windows excluded,
    /// as JPEG. Served from the live frame stream when it is current (0 ms), else captured.
    func captureScreenshot() async throws -> Data {
        let g = try geometry()
        startFrameStream()
        if FrameStream.shared.isLive(display: g.id, size: g.size), let frame = FrameStream.shared.latestImage(),
           frame.width == Int(g.size.width), frame.height == Int(g.size.height) {
            let cursor = Self.unmap(global: Self.currentCursor(), size: g.size, bounds: g.bounds)
            let jpeg = try Self.jpeg(Self.drawCursor(on: frame, at: cursor))
            LaunchLog.shared.event("screenshot", ["file": LaunchLog.shared.saveShot(jpeg), "source": "stream"])
            return jpeg
        }
        let (_, filter) = try await contentFilter(for: g.id)
        let config = SCStreamConfiguration()
        config.width = Int(g.size.width)
        config.height = Int(g.size.height)
        // Stretch exactly to screenshotSize (rounding can differ from the display's aspect by
        // under a pixel); the coordinate mapping assumes no letterboxing.
        config.preservesAspectRatio = false
        config.showsCursor = true
        config.colorSpaceName = CGColorSpace.sRGB
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw ToolError("Screenshot failed: \(error.localizedDescription)")
        }
        let jpeg = try Self.jpeg(image)
        LaunchLog.shared.event("screenshot", ["file": LaunchLog.shared.saveShot(jpeg)])
        return jpeg
    }

    /// Stream frames have no cursor (so it doesn't count as a screen change); draw a plain arrow
    /// where the real one is, like a captured screenshot would show.
    static func drawCursor(on image: CGImage, at p: CGPoint?) -> CGImage {
        guard let p, let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return image }
        let h = CGFloat(image.height)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pts: [(CGFloat, CGFloat)] = [(0, 0), (0, 16), (4, 12.2), (6.6, 18), (9.2, 16.9), (6.7, 11.3), (11.8, 11.3)]
        ctx.beginPath()
        for (i, q) in pts.enumerated() {
            let pt = CGPoint(x: p.x + q.0 * 0.8, y: h - (p.y + q.1 * 0.8))
            if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
        }
        ctx.closePath()
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
        ctx.setLineWidth(1.2)
        ctx.drawPath(using: .fillStroke)
        return ctx.makeImage() ?? image
    }

    private func zoom(_ input: JSON) async throws -> Data {
        guard let r = input["region"] as? [Any], r.count == 4,
              let x0 = (r[0] as? NSNumber)?.doubleValue, let y0 = (r[1] as? NSNumber)?.doubleValue,
              let x1 = (r[2] as? NSNumber)?.doubleValue, let y1 = (r[3] as? NSNumber)?.doubleValue
        else { throw ToolError("zoom needs region: [x0, y0, x1, y1] in screenshot pixels.") }
        let g = try geometry()
        guard x0 >= 0, y0 >= 0, x1 <= g.size.width, y1 <= g.size.height else {
            throw ToolError("zoom region is outside the screenshot (\(Int(g.size.width))x\(Int(g.size.height))).")
        }
        guard x0 < x1, y0 < y1 else { throw ToolError("zoom region needs x0 < x1 and y0 < y1.") }

        let sx = g.bounds.width / g.size.width, sy = g.bounds.height / g.size.height
        // sourceRect is in the display's own points, origin top-left.
        let source = CGRect(x: x0 * sx, y: y0 * sy, width: (x1 - x0) * sx, height: (y1 - y0) * sy)
        let out = Self.zoomOutputSize(regionPx: CGSize(width: x1 - x0, height: y1 - y0),
                                      regionPoints: source.size,
                                      backingScale: Self.backingScale(g.id),
                                      fit: g.size)

        let (_, filter) = try await contentFilter(for: g.id)
        let config = SCStreamConfiguration()
        config.sourceRect = source
        config.width = Int(out.width)
        config.height = Int(out.height)
        config.preservesAspectRatio = false
        config.showsCursor = true
        config.captureResolution = .best
        config.colorSpaceName = CGColorSpace.sRGB
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw ToolError("Zoom capture failed: \(error.localizedDescription)")
        }
        let jpeg = try Self.jpeg(image)
        LaunchLog.shared.event("zoom", ["file": LaunchLog.shared.saveShot(jpeg), "region": [x0, y0, x1, y1]])
        return jpeg
    }

    /// Fit the region inside `fit` keeping its aspect ratio, but never beyond the display's
    /// native pixels (zoom means "full resolution", not a blurry blow-up).
    static func zoomOutputSize(regionPx: CGSize, regionPoints: CGSize, backingScale: CGFloat, fit: CGSize) -> CGSize {
        let k = min(fit.width / regionPx.width, fit.height / regionPx.height)
        let nativeK = (regionPoints.width * backingScale) / regionPx.width
        let s = min(k, nativeK)
        return CGSize(width: max(1, (regionPx.width * s).rounded()), height: max(1, (regionPx.height * s).rounded()))
    }

    static func backingScale(_ id: CGDirectDisplayID) -> CGFloat {
        guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return 2 }
        return max(1, CGFloat(mode.pixelWidth) / CGFloat(mode.width))
    }

    private func shareableContent(fresh: Bool) async throws -> SCShareableContent {
        if !fresh {
            let (cached, at) = lock.withLock { (_cachedContent, _cachedAt) }
            if let cached, Date().timeIntervalSince(at) < Self.contentCacheTTL { return cached }
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ToolError("Screen Recording permission is missing or capture is unavailable: \(error.localizedDescription)")
        }
        lock.withLock { _cachedContent = content; _cachedAt = Date() }
        return content
    }

    private func contentFilter(for id: CGDirectDisplayID) async throws -> (SCDisplay, SCContentFilter) {
        var content = try await shareableContent(fresh: false)
        var display = content.displays.first { $0.displayID == id }
        if display == nil {
            content = try await shareableContent(fresh: true)
            display = content.displays.first { $0.displayID == id }
        }
        guard let display else { throw ToolError("The session display is not available for capture.") }
        let me = getpid()
        let ownApps = Self.captureOwnWindows ? [] : content.applications.filter { $0.processID == me }
        return (display, SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: []))
    }

    static func jpeg(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ToolError("Could not encode the screenshot.")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ToolError("Could not encode the screenshot.") }
        return data as Data
    }

    // MARK: window captures (P5)

    /// One window captured on its own (not covered by other windows) at higher detail.
    struct WindowCapture {
        let jpeg: Data
        /// Pixel size of the image.
        let imageSize: CGSize
        /// The window's frame in global points when captured.
        let frame: CGRect
        let windowID: CGWindowID
        let pid: pid_t
        let app: String
        let title: String

        /// Window-image pixel -> global point.
        func toGlobal(_ p: CGPoint) -> CGPoint { ComputerDriver.mapWindow(image: p, imageSize: imageSize, frame: frame) }
        /// Global point -> window-image pixel (nil outside the window).
        func toImage(_ g: CGPoint) -> CGPoint? { ComputerDriver.unmapWindow(global: g, imageSize: imageSize, frame: frame) }
    }

    /// The frontmost normal window of `pid` (default: the frontmost app), front to back.
    static func frontWindow(of pid: pid_t) -> (id: CGWindowID, frame: CGRect, title: String)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                  r.width > 40, r.height > 40, let id = w[kCGWindowNumber as String] as? CGWindowID else { continue }
            return (id, r, w[kCGWindowName as String] as? String ?? "")
        }
        return nil
    }

    /// Captures the front window of `pid` (default: the frontmost app) by itself, at up to
    /// `maxLongEdge` pixels (never above the model limits or the window's native pixels).
    func captureWindow(pid: pid_t? = nil, windowID: CGWindowID? = nil, maxLongEdge: CGFloat = 1920) async throws -> WindowCapture {
        guard let owner = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            throw ToolError("No frontmost app to capture.")
        }
        let wid: CGWindowID
        if let windowID { wid = windowID } else {
            guard let w = Self.frontWindow(of: owner) else { throw ToolError("That app has no visible window on this Space.") }
            wid = w.id
        }
        let content = try await shareableContent(fresh: true)
        guard let scw = content.windows.first(where: { $0.windowID == wid }) else {
            throw ToolError("The window isn't capturable (closed, minimized or on another Space).")
        }
        let frame = scw.frame
        var did: CGDirectDisplayID = 0
        var n: UInt32 = 0
        _ = CGGetDisplaysWithPoint(CGPoint(x: frame.midX, y: frame.midY), 1, &did, &n)
        let scale = n > 0 ? Self.backingScale(did) : 2
        let out = Self.windowImageSize(framePoints: frame.size, backingScale: scale, maxLongEdge: maxLongEdge)
        let config = SCStreamConfiguration()
        config.width = Int(out.width)
        config.height = Int(out.height)
        config.preservesAspectRatio = false
        config.showsCursor = false
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = true
        config.colorSpaceName = CGColorSpace.sRGB
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: scw), configuration: config)
        } catch {
            throw ToolError("Window capture failed: \(error.localizedDescription)")
        }
        let jpeg = try Self.jpeg(image)
        LaunchLog.shared.event("window_shot", ["file": LaunchLog.shared.saveShot(jpeg), "w": image.width, "h": image.height])
        return WindowCapture(jpeg: jpeg, imageSize: CGSize(width: image.width, height: image.height), frame: frame,
                             windowID: wid, pid: owner, app: scw.owningApplication?.applicationName ?? "",
                             title: scw.title ?? "")
    }

    // MARK: event plumbing

    private func post(_ event: CGEvent?) throws {
        guard let event else { throw ToolError("Could not create an input event.") }
        event.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
        Guards.shared.noteSyntheticEvent()
        event.post(tap: .cghidEventTap)
    }

    private func sleep(ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

    /// Before a pointer action: glide the REAL cursor to `p`, so there is only one cursor on
    /// screen (no ghost). Stops early if a guard trips; the caller re-checks the guards.
    private func ghost(_ p: CGPoint) async {
        try? await glide(to: p)
    }

    /// Glides the real cursor to `p` along an eased path, about as long as the old ghost flight
    /// (longer for long trips). Tagged events, so the takeover guard ignores them.
    func glide(to p: CGPoint) async throws {
        await MainActor.run { Overlay.shared.hideGhost() }
        let from = Self.currentCursor()
        let dist = Double(hypot(p.x - from.x, p.y - from.y))
        guard dist > 2 else { return }
        let base = Self.actionSpeed.ghostSeconds
        let duration = min(base * 1.8, max(base * 0.6, base * dist / 600))
        let frames = max(6, Int(duration * Self.gestureHz))
        try await EventPacer.run(count: frames, hz: Self.gestureHz) { [self] i in
            if i % 12 == 0 { try Guards.shared.checkBeforeInput() }
            let t = CGFloat(Self.easeInOut(Double(i + 1) / Double(frames)))
            try moveCursor(to: CGPoint(x: from.x + (p.x - from.x) * t, y: from.y + (p.y - from.y) * t))
        }
    }

    private var leftButtonDown: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _leftButtonDown }
        set { lock.lock(); _leftButtonDown = newValue; lock.unlock() }
    }

    /// Moves the real cursor by posting a move (or drag, if the left button is held) event.
    private func moveCursor(to p: CGPoint, flags: CGEventFlags = []) throws {
        let dragging = leftButtonDown
        let e = CGEvent(mouseEventSource: source, mouseType: dragging ? .leftMouseDragged : .mouseMoved,
                        mouseCursorPosition: p, mouseButton: .left)
        e?.flags = flags
        try post(e)
    }

    /// Optional `coordinate` from input, converted to global. nil if absent; throws if malformed.
    private func optionalTarget(_ input: JSON, key: String = "coordinate") throws -> CGPoint? {
        guard input[key] != nil, !(input[key] is NSNull) else { return nil }
        guard let p = input.point(key) else { throw ToolError("\(key) must be [x, y] in screenshot pixels.") }
        return try screenshotToGlobal(p)
    }

    private func requiredTarget(_ input: JSON, key: String) throws -> CGPoint {
        guard let p = try optionalTarget(input, key: key) else { throw ToolError("Missing \(key) [x, y].") }
        return p
    }

    /// The topmost window under a global point: its owner pid and window layer.
    static func windowOwner(at p: CGPoint) -> (pid: pid_t, layer: Int)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer < 1000,
                  let alpha = w[kCGWindowAlpha as String] as? Double, alpha > 0.05,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                  r.contains(p), let pid = w[kCGWindowOwnerPID as String] as? Int32 else { continue }
            // SpaceLaunch's own overlay/caption panels are click-through; skip them.
            if pid == getpid() && !captureOwnWindows { continue }
            // Full-screen overlays above normal windows (the Dock keeps one at layer 20) don't take clicks.
            if layer >= 20, r.width * r.height >= CGDisplayBounds(displayID(at: p)).size.width * CGDisplayBounds(displayID(at: p)).size.height * 0.9 { continue }
            return (pid, layer)
        }
        return nil
    }

    static func displayID(at p: CGPoint) -> CGDirectDisplayID {
        var id: CGDirectDisplayID = 0
        var n: UInt32 = 0
        return CGGetDisplaysWithPoint(p, 1, &id, &n) == .success && n > 0 ? id : CGMainDisplayID()
    }

    /// A1: a click inside an app's normal window means keys should now go to that app.
    private func noteClickTarget(_ p: CGPoint) {
        // Normal and floating windows (below the Dock's layer 20); not the Dock or menu bar.
        if let o = Self.windowOwner(at: p), o.layer >= 0, o.layer < 20 { Focus.intendedPID = o.pid }
    }

    /// Settle after an action and build its result line.
    private func finish(_ what: String, _ probe: Settle.Probe, navigation: Bool = false) async -> ToolOutput {
        let r = await Settle.until(probe, navigation: navigation)
        return .ok("\(what) \(Settle.effect(probe, r))")
    }

    // MARK: mouse

    enum MouseButton { case left, right, middle }

    private func click(_ button: MouseButton, count: Int, _ input: JSON) async throws -> ToolOutput {
        let flags = try Self.modifierFlags(input.string("text"))
        let explicit = try optionalTarget(input)
        try Guards.shared.checkBeforeInput()
        let target = explicit ?? Self.currentCursor()
        AvatarGuide.visit(target)
        await ghost(target)
        try Guards.shared.checkBeforeInput()
        let probe = Settle.begin(driver: self)
        if explicit != nil {
            try moveCursor(to: target)
            await sleep(ms: 15)
        }
        let (downType, upType, cgButton): (CGEventType, CGEventType, CGMouseButton) = {
            switch button {
            case .left: return (.leftMouseDown, .leftMouseUp, .left)
            case .right: return (.rightMouseDown, .rightMouseUp, .right)
            case .middle: return (.otherMouseDown, .otherMouseUp, .center)
            }
        }()
        for i in 1...count {
            for type in [downType, upType] {
                let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: target, mouseButton: cgButton)
                e?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                e?.flags = flags
                try post(e)
            }
            if i < count { await sleep(ms: 25) }
        }
        if button == .left { leftButtonDown = false }
        noteClickTarget(target)
        let what: String = {
            switch (button, count) {
            case (.right, _): return "Right-clicked."
            case (.middle, _): return "Middle-clicked."
            case (_, 2): return "Double-clicked."
            case (_, 3): return "Triple-clicked."
            default: return "Clicked."
            }
        }()
        // A click in a browser may follow a link: allow a page load to settle.
        return await finish(what, probe, navigation: probe.browser && button == .left)
    }

    /// Ease-in-out (cubic) for smooth drags.
    static func easeInOut(_ t: Double) -> Double { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }

    private func drag(_ input: JSON) async throws -> ToolOutput {
        let flags = try Self.modifierFlags(input.string("text"))
        let start = try requiredTarget(input, key: "start_coordinate")
        let end = try requiredTarget(input, key: "coordinate")
        try Guards.shared.checkBeforeInput()
        AvatarGuide.visit(start)
        await ghost(start)
        try Guards.shared.checkBeforeInput()
        let probe = Settle.begin(driver: self)

        try moveCursor(to: start, flags: flags)
        await sleep(ms: 30)
        let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left)
        down?.setIntegerValueField(.mouseEventClickState, value: 1)
        down?.flags = flags
        try post(down)
        leftButtonDown = true
        noteClickTarget(start)
        await sleep(ms: 60)

        // Smooth, human-like: eased motion at 120 Hz over 0.3-1 s depending on distance.
        let dist = hypot(end.x - start.x, end.y - start.y)
        let duration = min(1.0, max(0.3, 0.25 + Double(dist) / 1600))
        let frames = max(12, Int(duration * Self.gestureHz))
        do {
            try await EventPacer.run(count: frames, hz: Self.gestureHz) { [self] i in
                if i % 12 == 0 { try Guards.shared.checkBeforeInput() }
                let t = CGFloat(Self.easeInOut(Double(i + 1) / Double(frames)))
                let p = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                let e = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)
                e?.flags = flags
                try post(e)
            }
        } catch {
            releaseLeft(at: Self.currentCursor())
            throw error
        }
        await sleep(ms: 50)
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left)
        up?.setIntegerValueField(.mouseEventClickState, value: 1)
        up?.flags = flags
        try post(up)
        leftButtonDown = false
        return await finish("Dragged.", probe)
    }

    /// Always lets go of the left button (after a stop mid-drag), ignoring the guards.
    func releaseLeft(at p: CGPoint) {
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
        up?.setIntegerValueField(.mouseEventClickState, value: 1)
        try? post(up)
        leftButtonDown = false
    }

    /// Draws a smooth stroke through `points` (global) in one gesture: move, press, many small
    /// drags along the path, release (A8). Used by `draw_path`.
    func drawStroke(_ points: [CGPoint], duration: Double) async throws -> (events: Int, ms: Int) {
        guard let first = points.first, points.count >= 2 else { throw ToolError("A path needs at least 2 points.") }
        try Guards.shared.checkBeforeInput()
        AvatarGuide.visit(first)
        await ghost(first)
        try Guards.shared.checkBeforeInput()
        let t0 = Mono.now
        try moveCursor(to: first)
        await sleep(ms: 30)
        let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: first, mouseButton: .left)
        down?.setIntegerValueField(.mouseEventClickState, value: 1)
        try post(down)
        leftButtonDown = true
        noteClickTarget(first)
        await sleep(ms: 40)
        let samples = DrawPath.resample(points, count: max(8, Int(duration * Self.gestureHz)))
        var last = first
        do {
            try await EventPacer.run(count: samples.count, hz: Self.gestureHz) { [self] i in
                if i % 12 == 0 { try Guards.shared.checkBeforeInput() }
                let e = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: samples[i], mouseButton: .left)
                e?.setIntegerValueField(.mouseEventClickState, value: 1)
                try post(e)
                last = samples[i]
            }
        } catch {
            releaseLeft(at: last)
            throw error
        }
        await sleep(ms: 30)
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: last, mouseButton: .left)
        up?.setIntegerValueField(.mouseEventClickState, value: 1)
        try post(up)
        leftButtonDown = false
        return (samples.count + 2, Mono.ms(Mono.since(t0)))
    }

    private func mouseMove(_ input: JSON) async throws -> ToolOutput {
        let target = try requiredTarget(input, key: "coordinate")
        try Guards.shared.checkBeforeInput()
        await ghost(target)
        try Guards.shared.checkBeforeInput()
        let probe = Settle.begin(driver: self, snapshot: false)
        try moveCursor(to: target)
        _ = await Settle.until(probe, snapshot: false)
        return .ok("Moved the mouse.")
    }

    private func mouseButton(down: Bool) async throws -> ToolOutput {
        try Guards.shared.checkBeforeInput()
        let p = Self.currentCursor()
        try Guards.shared.checkBeforeInput()
        let probe = Settle.begin(driver: self, snapshot: false)
        let e = CGEvent(mouseEventSource: source, mouseType: down ? .leftMouseDown : .leftMouseUp,
                        mouseCursorPosition: p, mouseButton: .left)
        e?.setIntegerValueField(.mouseEventClickState, value: 1)
        e?.flags = []
        try post(e)
        leftButtonDown = down
        if down { noteClickTarget(p) }
        _ = await Settle.until(probe, snapshot: false)
        return .ok(down ? "Left button down." : "Left button up.")
    }

    // MARK: scroll (A7)

    /// One scroll event of a smooth gesture.
    struct ScrollStep: Equatable {
        var delta: Int
        /// kCGScrollPhase*: 1 began, 2 changed, 4 ended, 0 none (momentum events).
        var phase: Int64
        /// kCGMomentumScrollPhase*: 0 none, 1 begin, 2 continue, 3 end.
        var momentum: Int64
    }

    /// Pixels per scroll_amount unit (about three lines of text).
    static let pixelsPerScrollUnit = 100.0

    /// Gesture length for a scroll of `amount` units: longer for big amounts so a big scroll
    /// glides instead of whipping (0.4 s for 3, 0.75 s for 10, 2.5 s for 50).
    static func scrollDuration(amount: Int) -> Double { min(2.5, 0.25 + 0.05 * Double(amount)) }

    /// The event plan for a scroll of `totalPx` (sum of deltas is exactly totalPx). Small scrolls
    /// (<= 3 units) are flicks: a short push then a decaying momentum tail. Bigger ones are one
    /// trapezoid-velocity glide (ease in, cruise, ease out) with no momentum.
    static func scrollPlan(totalPx: Int, amount: Int, hz: Double = gestureHz, gesture: Bool = true) -> [ScrollStep] {
        var steps: [ScrollStep] = [ScrollStep(delta: 0, phase: 1, momentum: 0)]
        let flick = amount <= 3
        let pushPx = flick ? Int((Double(totalPx) * 0.65).rounded()) : totalPx
        let momentum = totalPx - pushPx
        let duration = flick ? 0.16 + 0.03 * Double(amount) : scrollDuration(amount: amount)
        let frames = max(8, Int(duration * hz))
        let r = 0.25
        // Normalized position for trapezoid velocity (flicks: ramp up, then cruise to the end).
        func s(_ u: Double) -> Double {
            if flick {
                let a = 0.3
                return u < a ? (u * u / (2 * a)) / (1 - a / 2) : (a / 2 + (u - a)) / (1 - a / 2)
            }
            if u < r { return (u * u / (2 * r)) / (1 - r) }
            if u <= 1 - r { return (r / 2 + (u - r)) / (1 - r) }
            return (1 - r - (1 - u) * (1 - u) / (2 * r)) / (1 - r)
        }
        var sent = 0
        for f in 1...frames {
            let goal = Int((Double(pushPx) * s(Double(f) / Double(frames))).rounded())
            steps.append(ScrollStep(delta: goal - sent, phase: 2, momentum: 0))
            sent = goal
        }
        steps.append(ScrollStep(delta: 0, phase: 4, momentum: 0))
        if momentum > 0 {
            // Start at the gesture's final speed and decay geometrically to cover `momentum`.
            let v0 = max(1, Double(pushPx) / Double(frames) / (1 - 0.3 / 2))
            let ratio = min(0.95, max(0.75, 1 - v0 / Double(momentum)))
            var v = v0
            var exact = 0.0
            var m = 0
            var first = true
            while m < momentum {
                exact += v
                var d = Int(exact.rounded()) - m
                if d < 1 { d = 1 }
                d = min(d, momentum - m)
                steps.append(ScrollStep(delta: d, phase: 0, momentum: first ? 1 : 2))
                first = false
                m += d
                v *= ratio
                if steps.count > 400 { break }
            }
            steps.append(ScrollStep(delta: 0, phase: 0, momentum: 3))
        } else {
            // An empty momentum begin/end right after the gesture stops macOS from adding its own
            // fling (which otherwise overshoots by ~80%).
            steps.append(ScrollStep(delta: 0, phase: 0, momentum: 1))
            steps.append(ScrollStep(delta: 0, phase: 0, momentum: 3))
        }
        guard gesture else {
            // Plain continuous pixel events: same velocity profile, no phases.
            return steps.filter { $0.delta != 0 }.map { ScrollStep(delta: $0.delta, phase: 0, momentum: 0) }
        }
        return steps
    }

    /// How scroll events are shaped for the app under the pointer.
    enum ScrollMode { case plain, gesture }
    /// Test hook: force a mode.
    nonisolated(unsafe) static var scrollModeOverride: ScrollMode?

    /// Browsers and Electron apps get trackpad-style gesture phases (Chrome ignores phase-less
    /// continuous events); WebKit/Chromium apply their deltas 1:1. AppKit scroll views double
    /// phased deltas, so native apps get plain continuous pixel events (also 1:1). Measured.
    static func scrollMode(at p: CGPoint) -> ScrollMode {
        if let o = scrollModeOverride { return o }
        guard let pid = windowOwner(at: p)?.pid, let app = NSRunningApplication(processIdentifier: pid) else { return .gesture }
        return usesWebScrolling(app) ? .gesture : .plain
    }

    static let webBundles: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta", "com.google.Chrome.dev", "org.chromium.Chromium",
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "company.thebrowser.Browser", "com.microsoft.edgemac",
        "com.brave.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "org.mozilla.firefox", "app.zen-browser.zen",
    ]
    nonisolated(unsafe) private static var electronCache: [String: Bool] = [:]
    private static let electronLock = NSLock()

    static func usesWebScrolling(_ app: NSRunningApplication) -> Bool {
        let id = app.bundleIdentifier ?? ""
        if webBundles.contains(id) || id.hasPrefix("com.google.Chrome") { return true }
        guard let url = app.bundleURL else { return false }
        if let hit = electronLock.withLock({ electronCache[url.path] }) { return hit }
        let fw = url.appendingPathComponent("Contents/Frameworks")
        let isWeb = ["Electron Framework.framework", "Chromium Embedded Framework.framework"].contains {
            FileManager.default.fileExists(atPath: fw.appendingPathComponent($0).path)
        }
        electronLock.withLock { electronCache[url.path] = isWeb }
        return isWeb
    }

    private func scroll(_ input: JSON) async throws -> ToolOutput {
        let flags = try Self.modifierFlags(input.string("text"))
        guard let dir = input.string("scroll_direction")?.lowercased() else {
            throw ToolError("scroll needs scroll_direction: up, down, left or right.")
        }
        let amount = input.int("scroll_amount") ?? 3
        guard amount >= 1 else { throw ToolError("scroll_amount must be at least 1.") }
        guard amount <= Self.maxScrollAmount else { throw ToolError("scroll_amount is capped at \(Self.maxScrollAmount).") }
        guard let (dy, dx) = Self.scrollDeltas(direction: dir, lines: Self.linesPerClick) else {
            throw ToolError("scroll_direction must be up, down, left or right.")
        }
        let explicit = try optionalTarget(input)
        try Guards.shared.checkBeforeInput()
        AutoScroller.shared.stop("manual scroll")
        let target = explicit ?? Self.currentCursor()
        await ghost(target)
        try Guards.shared.checkBeforeInput()
        let probe = Settle.begin(driver: self)
        if explicit != nil {
            try moveCursor(to: target)
            await sleep(ms: 20)
        }
        let mode = Self.scrollMode(at: target)
        let plan = Self.scrollPlan(totalPx: Int(Double(amount) * Self.pixelsPerScrollUnit), amount: amount, gesture: mode == .gesture)
        let sy = dy == 0 ? 0 : (dy > 0 ? 1 : -1), sx = dx == 0 ? 0 : (dx > 0 ? 1 : -1)
        try await EventPacer.run(count: plan.count, hz: Self.gestureHz) { [self] i in
            if i % 12 == 0 { try Guards.shared.checkBeforeInput() }
            try postScroll(plan[i], vertical: Int32(plan[i].delta * sy), horizontal: Int32(plan[i].delta * sx), at: target, flags: flags)
        }
        return await finish("Scrolled \(dir) \(amount).", probe)
    }

    private func postScroll(_ s: ScrollStep, vertical v: Int32, horizontal h: Int32, at p: CGPoint, flags: CGEventFlags) throws {
        let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: v, wheel2: h, wheel3: 0)
        e?.location = p
        e?.flags = flags
        e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        if s.phase != 0 { e?.setIntegerValueField(.scrollWheelEventScrollPhase, value: s.phase) }
        if s.momentum != 0 { e?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: s.momentum) }
        e?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(v))
        e?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(h))
        e?.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(v))
        e?.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(h))
        try post(e)
    }

    /// (vertical, horizontal) wheel deltas. CGEvent convention: wheel1 > 0 scrolls up
    /// (towards the top of the document), wheel2 > 0 scrolls left. Synthetic events are not
    /// affected by the "natural scrolling" preference.
    static func scrollDeltas(direction: String, lines: Int32) -> (Int32, Int32)? {
        switch direction {
        case "up": return (lines, 0)
        case "down": return (-lines, 0)
        case "left": return (0, lines)
        case "right": return (0, -lines)
        default: return nil
        }
    }

    // MARK: keyboard

    /// A1: refuse keystrokes that would land in a different app than the one being worked on.
    private func checkKeyTarget() throws {
        if let msg = Focus.keystrokeMismatch() { throw ToolError(msg + " No keys were sent.") }
    }

    /// After keys that switched apps on purpose (cmd+tab, a shortcut that opens another app),
    /// the new frontmost app is the target from now on.
    private func adoptFrontmost(after probe: Settle.Probe) {
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != probe.before.pid,
           front != getpid() || Self.captureOwnWindows {
            Focus.intendedPID = front
        }
    }

    enum TypeMethod: String { case accessibility, keystrokes, paste }

    private func typeText(_ input: JSON) async throws -> ToolOutput {
        guard let text = input.string("text") else { throw ToolError("type needs text.") }
        guard !text.isEmpty else { return .ok("Nothing to type.") }
        try Guards.shared.checkBeforeInput()
        try checkKeyTarget()
        let probe = Settle.begin(driver: self)
        var methods: Set<TypeMethod> = []

        if text.count > Self.pasteThreshold {
            // Long dictation: one paste (newlines kept as text), a final newline still presses Return.
            var body = text
            var trailingReturn = false
            if body.hasSuffix("\n") { body.removeLast(); trailingReturn = true }
            try await paste(body)
            methods.insert(.paste)
            if trailingReturn {
                await sleep(ms: 60)
                try pressCombo(Combo(mods: [], key: KeySpec(code: CGKeyCode(kVK_Return), extraFlags: [])))
            }
        } else {
            // Whole runs of text between Return/Tab go in with one AX insert when the field allows
            // it; otherwise as unicode keystrokes in chunks of <= typeChunk UTF-16 units.
            for piece in Self.typePieces(text, chunk: Int.max) {
                try Guards.shared.checkBeforeInput()
                try checkKeyTarget()
                switch piece {
                case .text(let s):
                    if Self.axInsert(s) == .inserted {
                        methods.insert(.accessibility)
                    } else {
                        for case .text(let c) in Self.typePieces(s) {
                            try Guards.shared.checkBeforeInput()
                            try postUnicode(c)
                            await sleep(ms: 6)
                        }
                        methods.insert(.keystrokes)
                    }
                case .key(let code):
                    try pressCombo(Combo(mods: [], key: KeySpec(code: code, extraFlags: [])))
                    await sleep(ms: 10)
                }
                await sleep(ms: 6)
            }
        }
        var r = await Settle.until(probe)
        var note = ""
        // Some apps (Electron, games) drop synthetic keystrokes. If none arrived, paste instead.
        if methods == [.keystrokes], !text.contains("\n"), !text.contains("\t"),
           let before = probe.before.focusedValue, r.after.focusedValue == before,
           let a = probe.before.focusedElement, let b = r.after.focusedElement, CFEqual(a, b) {
            try await paste(text)
            methods = [.paste]
            r = await Settle.until(probe)
            note = " Keystrokes were dropped, so it was pasted."
        }
        let how = methods.count == 1 ? " (\(methods.first!.rawValue))" : ""
        return .ok("Typed \(text.count) characters\(how).\(note) \(Settle.effect(probe, r))")
    }

    enum AXInsertResult { case inserted, notEligible, noEffect }

    /// A6 step 1: insert at the caret of a native text field/area by setting AXSelectedText,
    /// verified through AXValue. Not used for web content, secure fields or unreadable values.
    static func axInsert(_ text: String) -> AXInsertResult {
        guard AXIsProcessTrusted(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return .notEligible }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let el = AXRead.element(app, kAXFocusedUIElementAttribute) else { return .notEligible }
        let role = AXRead.string(el, kAXRoleAttribute) ?? ""
        let sub = AXRead.string(el, kAXSubroleAttribute) ?? ""
        guard ["AXTextField", "AXTextArea", "AXComboBox"].contains(role), sub != "AXSecureTextField",
              AXRead.isSettable(el, kAXSelectedTextAttribute),
              let before = AXRead.string(el, kAXValueAttribute), before.utf16.count < 50_000,
              let range = AXRead.range(el, kAXSelectedTextRangeAttribute),
              !AXRead.isInWebArea(el) else { return .notEligible }
        guard AXSafe.set(el, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { return .notEligible }
        let after = AXRead.string(el, kAXValueAttribute) ?? before
        let ns = before as NSString
        if range.location >= 0, range.location + range.length <= ns.length {
            let expected = ns.replacingCharacters(in: NSRange(location: range.location, length: range.length), with: text)
            if after == expected { return .inserted }
        }
        // Changed, but not exactly as predicted (autocorrect, formatters): count it as typed so it isn't doubled.
        return after != before ? .inserted : .noEffect
    }

    private func postUnicode(_ s: String) throws {
        let units = Array(s.utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            e?.flags = []
            units.withUnsafeBufferPointer { buf in
                e?.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
            }
            try post(e)
        }
    }

    /// A6 step 3: paste through the pasteboard, restoring what the user had there 300 ms later.
    private func paste(_ text: String) async throws {
        let saved: (items: [[(NSPasteboard.PasteboardType, Data)]], ours: Int) = await MainActor.run {
            let pb = NSPasteboard.general
            let items = (pb.pasteboardItems ?? []).map { item in
                item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            return (items, pb.changeCount)
        }
        try checkKeyTarget()
        try pressCombo(Combo(mods: [.command], key: KeySpec(code: CGKeyCode(kVK_ANSI_V), extraFlags: [])))
        Task.detached {
            try? await Task.sleep(nanoseconds: 300_000_000)
            await MainActor.run {
                let pb = NSPasteboard.general
                guard pb.changeCount == saved.ours else { return }   // someone else wrote to it since
                pb.clearContents()
                let restored: [NSPasteboardItem] = saved.items.map { pairs in
                    let item = NSPasteboardItem()
                    for (t, d) in pairs { item.setData(d, forType: t) }
                    return item
                }
                if !restored.isEmpty { pb.writeObjects(restored) }
            }
        }
        await sleep(ms: 40)
    }

    enum TypePiece: Equatable { case text(String), key(CGKeyCode) }

    /// Splits text into unicode chunks (<= typeChunk UTF-16 units, never splitting a
    /// character) and Return / Tab keypresses.
    static func typePieces(_ text: String, chunk: Int = typeChunk) -> [TypePiece] {
        var out: [TypePiece] = []
        var buf = ""
        func flush() { if !buf.isEmpty { out.append(.text(buf)); buf = "" } }
        for ch in text {
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                flush(); out.append(.key(CGKeyCode(kVK_Return)))
            } else if ch == "\t" {
                flush(); out.append(.key(CGKeyCode(kVK_Tab)))
            } else {
                if buf.utf16.count + ch.utf16.count > chunk { flush() }
                buf.append(ch)
            }
        }
        flush()
        return out
    }

    /// Keys that usually start a navigation or load (allow 3 s to settle).
    static func isNavigationKey(_ c: Combo) -> Bool {
        guard let k = c.key else { return false }
        if c.mods.isEmpty, k.code == CGKeyCode(kVK_Return) || k.code == CGKeyCode(kVK_ANSI_KeypadEnter) { return true }
        if c.mods == [.command], [kVK_ANSI_R, kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket, kVK_ANSI_T, kVK_ANSI_N, kVK_ANSI_W]
            .map({ CGKeyCode($0) }).contains(k.code) { return true }
        return false
    }

    private func key(_ input: JSON) async throws -> ToolOutput {
        guard let text = input.string("text") else { throw ToolError("key needs text, e.g. \"Return\" or \"cmd+s\".") }
        let rep = input.int("repeat") ?? 1
        guard rep >= 1, rep <= Self.maxRepeat else { throw ToolError("repeat must be 1-\(Self.maxRepeat).") }
        let combos = try Self.parseKeySequence(text)
        try Guards.shared.checkBeforeInput()
        try checkKeyTarget()
        UndoLog.shared.willSendKeys(text, to: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        let probe = Settle.begin(driver: self)
        for r in 0..<rep {
            if r > 0 { try Guards.shared.checkBeforeInput() }
            for c in combos {
                try pressCombo(c)
                await sleep(ms: 15)
            }
        }
        let nav = combos.contains(where: Self.isNavigationKey)
        let out = await finish(rep > 1 ? "Pressed \(text) x\(rep)." : "Pressed \(text).", probe, navigation: nav)
        adoptFrontmost(after: probe)
        return out
    }

    private func holdKey(_ input: JSON) async throws -> ToolOutput {
        guard let text = input.string("text") else { throw ToolError("hold_key needs text.") }
        let duration = input.double("duration") ?? 1
        guard duration >= 0, duration <= Self.maxDuration else {
            throw ToolError("duration must be 0-\(Int(Self.maxDuration)) seconds.")
        }
        let combo = try Self.parseCombo(text)
        try Guards.shared.checkBeforeInput()
        try checkKeyTarget()
        let probe = Settle.begin(driver: self)
        try pressDown(combo)
        var stopped = false
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            if Guards.shared.state != .running && Guards.shared.state != .idle { stopped = true; break }
            await sleep(ms: UInt64(min(100, max(1, deadline.timeIntervalSinceNow * 1000))))
        }
        try release(combo)   // always release, even when stopped
        if stopped { try Guards.shared.checkBeforeInput() }
        return await finish("Held \(text) for \(duration)s.", probe)
    }

    private func keyEvent(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) throws {
        let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        e?.flags = flags
        try post(e)
    }

    /// Modifier keys down (cumulative flags), main key down.
    private func pressDown(_ c: Combo) throws {
        var flags: CGEventFlags = []
        for m in c.mods {
            flags.insert(m.flag)
            try keyEvent(m.keyCode, down: true, flags: flags)
        }
        if let k = c.key { try keyEvent(k.code, down: true, flags: flags.union(k.extraFlags)) }
    }

    /// Main key up, modifiers up in reverse.
    private func release(_ c: Combo) throws {
        var flags: CGEventFlags = c.mods.reduce(into: []) { $0.insert($1.flag) }
        if let k = c.key { try keyEvent(k.code, down: false, flags: flags.union(k.extraFlags)) }
        for m in c.mods.reversed() {
            flags.remove(m.flag)
            try keyEvent(m.keyCode, down: false, flags: flags)
        }
    }

    private func pressCombo(_ c: Combo) throws {
        try pressDown(c)
        try release(c)
    }

    // MARK: key parsing

    enum Modifier: CaseIterable {
        case shift, control, option, command, fn

        var flag: CGEventFlags {
            switch self {
            case .shift: return .maskShift
            case .control: return .maskControl
            case .option: return .maskAlternate
            case .command: return .maskCommand
            case .fn: return .maskSecondaryFn
            }
        }
        var keyCode: CGKeyCode {
            switch self {
            case .shift: return CGKeyCode(kVK_Shift)
            case .control: return CGKeyCode(kVK_Control)
            case .option: return CGKeyCode(kVK_Option)
            case .command: return CGKeyCode(kVK_Command)
            case .fn: return CGKeyCode(kVK_Function)
            }
        }

        static func named(_ raw: String) -> Modifier? {
            switch raw.lowercased() {
            case "shift", "shift_l", "shift_r", "lshift", "rshift": return .shift
            case "ctrl", "control", "ctrl_l", "ctrl_r", "control_l", "control_r", "lctrl", "rctrl": return .control
            case "alt", "option", "opt", "alt_l", "alt_r", "option_l", "option_r", "lalt", "ralt": return .option
            case "super", "super_l", "super_r", "cmd", "command", "cmd_l", "cmd_r", "command_l", "command_r",
                 "meta", "meta_l", "meta_r", "win", "windows", "lsuper", "rsuper": return .command
            case "fn", "function": return .fn
            default: return nil
            }
        }
    }

    struct KeySpec: Equatable {
        var code: CGKeyCode
        /// Shift for shifted punctuation, plus the fn / numpad bits real arrow and nav keys carry.
        var extraFlags: CGEventFlags

        static func == (a: KeySpec, b: KeySpec) -> Bool { a.code == b.code && a.extraFlags.rawValue == b.extraFlags.rawValue }
    }

    struct Combo: Equatable {
        var mods: [Modifier]
        /// nil when the combo is only modifiers (e.g. "shift"): the last modifier is the key.
        var key: KeySpec?
    }

    /// "ctrl+s Return" -> [ctrl+s, Return]. A lone " " means space.
    static func parseKeySequence(_ text: String) throws -> [Combo] {
        if text == " " { return [try parseCombo("space")] }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        guard !parts.isEmpty else { throw ToolError("key needs a key name, e.g. \"Return\" or \"cmd+s\".") }
        return try parts.map(parseCombo)
    }

    /// One xdotool-style combo: "ctrl+shift+t", "super+c", "Return", "ctrl++" (plus key).
    static func parseCombo(_ raw: String) throws -> Combo {
        var s = raw.trimmingCharacters(in: .whitespaces)
        var tail: String?
        if s == "+" { tail = "+"; s = "" } else if s.hasSuffix("++") { tail = "+"; s = String(s.dropLast(2)) }
        var parts = s.isEmpty ? [] : s.components(separatedBy: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        if let tail { parts.append(tail) }
        guard !parts.isEmpty, !parts.contains(where: \.isEmpty) else {
            throw ToolError("Could not parse key combo '\(raw)'. Use forms like \"Return\", \"cmd+s\", \"ctrl+shift+t\".")
        }
        var mods: [Modifier] = []
        for p in parts.dropLast() {
            guard let m = Modifier.named(p) else {
                throw ToolError("'\(p)' in '\(raw)' is not a modifier. Modifiers: shift, ctrl, alt/option, super/cmd, fn; the key goes last.")
            }
            if !mods.contains(m) { mods.append(m) }
        }
        let last = parts[parts.count - 1]
        if let k = keySpec(last) {
            // A lone uppercase letter means the capital (xdotool "A").
            var spec = k
            if mods.isEmpty, last.count == 1, let c = last.first, c.isLetter, c.isUppercase { spec.extraFlags.insert(.maskShift) }
            return Combo(mods: mods, key: spec)
        }
        if let m = Modifier.named(last) {
            if !mods.contains(m) { mods.append(m) }
            return Combo(mods: mods, key: nil)
        }
        throw ToolError("Unknown key '\(last)'. Use X11 names: Return, Tab, Escape, BackSpace, Delete, space, Up/Down/Left/Right, Home, End, Page_Up, Page_Down, F1-F20, letters, digits, or punctuation names like minus, comma, slash.")
    }

    static func keySpec(_ name: String) -> KeySpec? {
        if name.count == 1, let c = name.first {
            if let code = letterCodes[Character(c.lowercased())] { return KeySpec(code: CGKeyCode(code), extraFlags: []) }
            if let code = charCodes[c] { return KeySpec(code: CGKeyCode(code), extraFlags: []) }
            if let code = shiftedCharCodes[c] { return KeySpec(code: CGKeyCode(code), extraFlags: .maskShift) }
            if c == " " { return KeySpec(code: CGKeyCode(kVK_Space), extraFlags: []) }
        }
        let n = name.lowercased()
        if let code = namedKeys[n] { return KeySpec(code: CGKeyCode(code), extraFlags: navFlags(code)) }
        if let code = shiftedNames[n] { return KeySpec(code: CGKeyCode(code), extraFlags: .maskShift) }
        if n.hasPrefix("f"), let num = Int(n.dropFirst()), (1...20).contains(num) {
            return KeySpec(code: CGKeyCode(fKeys[num - 1]), extraFlags: .maskSecondaryFn)
        }
        return nil
    }

    private static func navFlags(_ code: Int) -> CGEventFlags {
        switch code {
        case kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow: return [.maskNumericPad, .maskSecondaryFn]
        case kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help: return .maskSecondaryFn
        case kVK_ANSI_KeypadEnter, kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3,
             kVK_ANSI_Keypad4, kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8,
             kVK_ANSI_Keypad9, kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadPlus, kVK_ANSI_KeypadMinus,
             kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadEquals, kVK_ANSI_KeypadClear:
            return .maskNumericPad
        default: return []
        }
    }

    static let fKeys: [Int] = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                               kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]

    static let letterCodes: [Character: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
    ]

    static let charCodes: [Character: Int] = [
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "[": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, "`": kVK_ANSI_Grave, "\\": kVK_ANSI_Backslash,
    ]

    static let shiftedCharCodes: [Character: Int] = [
        "!": kVK_ANSI_1, "@": kVK_ANSI_2, "#": kVK_ANSI_3, "$": kVK_ANSI_4, "%": kVK_ANSI_5,
        "^": kVK_ANSI_6, "&": kVK_ANSI_7, "*": kVK_ANSI_8, "(": kVK_ANSI_9, ")": kVK_ANSI_0,
        "_": kVK_ANSI_Minus, "+": kVK_ANSI_Equal, "<": kVK_ANSI_Comma, ">": kVK_ANSI_Period,
        "?": kVK_ANSI_Slash, ":": kVK_ANSI_Semicolon, "\"": kVK_ANSI_Quote, "{": kVK_ANSI_LeftBracket,
        "}": kVK_ANSI_RightBracket, "~": kVK_ANSI_Grave, "|": kVK_ANSI_Backslash,
    ]

    /// Lowercased X11 / xdotool key names.
    static let namedKeys: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "kp_enter": kVK_ANSI_KeypadEnter,
        "tab": kVK_Tab, "iso_left_tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape,
        "backspace": kVK_Delete, "delete": kVK_ForwardDelete, "del": kVK_ForwardDelete,
        "space": kVK_Space, "spacebar": kVK_Space,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "home": kVK_Home, "end": kVK_End,
        "page_up": kVK_PageUp, "pageup": kVK_PageUp, "prior": kVK_PageUp,
        "page_down": kVK_PageDown, "pagedown": kVK_PageDown, "next": kVK_PageDown,
        "insert": kVK_Help, "help": kVK_Help, "caps_lock": kVK_CapsLock, "capslock": kVK_CapsLock,
        "minus": kVK_ANSI_Minus, "equal": kVK_ANSI_Equal, "comma": kVK_ANSI_Comma, "period": kVK_ANSI_Period,
        "slash": kVK_ANSI_Slash, "semicolon": kVK_ANSI_Semicolon, "apostrophe": kVK_ANSI_Quote,
        "quoteright": kVK_ANSI_Quote, "bracketleft": kVK_ANSI_LeftBracket, "bracketright": kVK_ANSI_RightBracket,
        "grave": kVK_ANSI_Grave, "quoteleft": kVK_ANSI_Grave, "backslash": kVK_ANSI_Backslash,
        "kp_0": kVK_ANSI_Keypad0, "kp_1": kVK_ANSI_Keypad1, "kp_2": kVK_ANSI_Keypad2, "kp_3": kVK_ANSI_Keypad3,
        "kp_4": kVK_ANSI_Keypad4, "kp_5": kVK_ANSI_Keypad5, "kp_6": kVK_ANSI_Keypad6, "kp_7": kVK_ANSI_Keypad7,
        "kp_8": kVK_ANSI_Keypad8, "kp_9": kVK_ANSI_Keypad9, "kp_decimal": kVK_ANSI_KeypadDecimal,
        "kp_add": kVK_ANSI_KeypadPlus, "kp_subtract": kVK_ANSI_KeypadMinus, "kp_multiply": kVK_ANSI_KeypadMultiply,
        "kp_divide": kVK_ANSI_KeypadDivide, "kp_equal": kVK_ANSI_KeypadEquals, "clear": kVK_ANSI_KeypadClear,
    ]

    static let shiftedNames: [String: Int] = [
        "plus": kVK_ANSI_Equal, "underscore": kVK_ANSI_Minus, "question": kVK_ANSI_Slash, "colon": kVK_ANSI_Semicolon,
        "quotedbl": kVK_ANSI_Quote, "less": kVK_ANSI_Comma, "greater": kVK_ANSI_Period,
        "braceleft": kVK_ANSI_LeftBracket, "braceright": kVK_ANSI_RightBracket, "bar": kVK_ANSI_Backslash,
        "asciitilde": kVK_ANSI_Grave, "exclam": kVK_ANSI_1, "at": kVK_ANSI_2, "numbersign": kVK_ANSI_3,
        "dollar": kVK_ANSI_4, "percent": kVK_ANSI_5, "asciicircum": kVK_ANSI_6, "ampersand": kVK_ANSI_7,
        "asterisk": kVK_ANSI_8, "parenleft": kVK_ANSI_9, "parenright": kVK_ANSI_0,
    ]

    /// Modifiers for a click/scroll: "shift", "cmd", "ctrl+shift". nil/empty -> none.
    static func modifierFlags(_ text: String?) throws -> CGEventFlags {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return [] }
        var flags: CGEventFlags = []
        for part in text.split(whereSeparator: { $0 == "+" || $0 == " " }) {
            guard let m = Modifier.named(String(part)) else {
                throw ToolError("'\(part)' is not a modifier. Use shift, ctrl, alt, super/cmd or fn, joined with '+'.")
            }
            flags.insert(m.flag)
        }
        return flags
    }
}
