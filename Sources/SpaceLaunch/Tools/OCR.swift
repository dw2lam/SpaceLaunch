import AppKit
import ScreenCaptureKit
import Vision

/// Captures one app window (even when partly covered) with ScreenCaptureKit.
enum WindowCapture {
    struct Shot {
        let image: CGImage
        let frame: CGRect      // window frame in global points (top-left origin)
        let scale: CGFloat     // image pixels per point
        let windowID: CGWindowID
        let title: String
    }

    /// The frontmost normal on-screen window of `pid` (CGWindowList is ordered front to back).
    static func frontWindow(pid: pid_t, containing point: CGPoint? = nil) -> (id: CGWindowID, frame: CGRect, title: String)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b), r.width >= 40, r.height >= 40,
                  let num = w[kCGWindowNumber as String] as? Int
            else { continue }
            if let point, !r.contains(point) { continue }
            return (CGWindowID(num), r, (w[kCGWindowName as String] as? String) ?? "")
        }
        return nil
    }

    /// Captures a window at up to `maxLongEdge` pixels (native backing scale when it fits).
    static func capture(windowID: CGWindowID, frame: CGRect, maxLongEdge: CGFloat = 2600) async throws -> Shot {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ToolError("Screen Recording permission is missing or capture is unavailable: \(error.localizedDescription)")
        }
        guard let win = content.windows.first(where: { $0.windowID == windowID }) else {
            throw ToolError("That window is no longer on screen.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: win)
        let backing = NSScreen.screens.first { $0.frame.width > 0 && Self.quartzFrame($0).intersects(frame) }?.backingScaleFactor ?? 2
        let scale = min(backing, maxLongEdge / max(frame.width, frame.height, 1))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((frame.width * scale).rounded()))
        config.height = max(1, Int((frame.height * scale).rounded()))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.colorSpaceName = CGColorSpace.sRGB
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw ToolError("Window capture failed: \(error.localizedDescription)")
        }
        let s = CGFloat(image.width) / max(frame.width, 1)
        return Shot(image: image, frame: frame, scale: s, windowID: windowID, title: win.title ?? "")
    }

    /// Captures `pid`'s front window.
    static func captureFront(pid: pid_t, maxLongEdge: CGFloat = 2600) async throws -> Shot {
        guard let w = frontWindow(pid: pid) else { throw ToolError("That app has no visible window to read.") }
        return try await capture(windowID: w.id, frame: w.frame, maxLongEdge: maxLongEdge)
    }

    /// NSScreen frame converted to Quartz global coordinates (top-left origin).
    static func quartzFrame(_ s: NSScreen) -> CGRect {
        let primaryH = NSScreen.screens.first?.frame.height ?? s.frame.height
        return CGRect(x: s.frame.minX, y: primaryH - s.frame.maxY, width: s.frame.width, height: s.frame.height)
    }

    /// Crops a global-point rect out of a shot. nil if it's outside the window.
    static func crop(_ shot: Shot, global r: CGRect, pad: CGFloat = 2) -> CGImage? {
        let local = CGRect(x: (r.minX - shot.frame.minX - pad) * shot.scale, y: (r.minY - shot.frame.minY - pad) * shot.scale,
                           width: (r.width + 2 * pad) * shot.scale, height: (r.height + 2 * pad) * shot.scale)
            .intersection(CGRect(x: 0, y: 0, width: shot.image.width, height: shot.image.height)).integral
        guard !local.isNull, local.width >= 4, local.height >= 4 else { return nil }
        return shot.image.cropping(to: local)
    }
}

/// On-device text recognition (Vision, fast mode) for UIs whose Accessibility tree is thin:
/// canvas apps, games, custom-drawn Electron views.
enum OCR {
    struct Line {
        let text: String
        let rect: CGRect   // global points (top-left origin)
        var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
    }

    /// Text lines with bounding boxes normalized to the image (top-left origin, 0…1).
    static func recognize(_ image: CGImage, accurate: Bool = false) async throws -> [(text: String, box: CGRect)] {
        var req = RecognizeTextRequest()
        req.recognitionLevel = accurate ? .accurate : .fast
        req.usesLanguageCorrection = false
        let obs: [RecognizedTextObservation]
        do {
            obs = try await req.perform(on: image)
        } catch {
            throw ToolError("Text recognition failed: \(error.localizedDescription)")
        }
        var out: [(String, CGRect)] = []
        for o in obs {
            guard let cand = o.topCandidates(1).first else { continue }
            let t = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { continue }
            let b = o.boundingBox.cgRect // normalized, bottom-left origin
            out.append((t, CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)))
        }
        return out
    }

    /// Reads the text of `pid`'s front window. Lines are in global points, top-to-bottom, left-to-right.
    static func readWindow(pid: pid_t) async throws -> (lines: [Line], shot: WindowCapture.Shot) {
        let shot = try await WindowCapture.captureFront(pid: pid)
        let raw = try await recognize(shot.image)
        let f = shot.frame
        let lines = raw.map { r in
            Line(text: r.text, rect: CGRect(x: f.minX + r.box.minX * f.width, y: f.minY + r.box.minY * f.height,
                                            width: r.box.width * f.width, height: r.box.height * f.height))
        }
        return (sortReadingOrder(lines), shot)
    }

    /// Reads a region given in global points on one display.
    static func readRegion(_ global: CGRect) async throws -> [Line] {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ToolError("Screen Recording permission is missing or capture is unavailable: \(error.localizedDescription)")
        }
        guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).intersects(global) }) else {
            throw ToolError("That region isn't on any display.")
        }
        let db = CGDisplayBounds(display.displayID)
        let region = global.intersection(db)
        let me = getpid()
        let filter = SCContentFilter(display: display, excludingApplications: content.applications.filter { $0.processID == me }, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: region.minX - db.minX, y: region.minY - db.minY, width: region.width, height: region.height)
        let scale = min(2, 2600 / max(region.width, region.height, 1))
        config.width = max(1, Int(region.width * scale))
        config.height = max(1, Int(region.height * scale))
        config.showsCursor = false
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw ToolError("Capture failed: \(error.localizedDescription)")
        }
        let raw = try await recognize(image)
        return sortReadingOrder(raw.map { r in
            Line(text: r.text, rect: CGRect(x: region.minX + r.box.minX * region.width, y: region.minY + r.box.minY * region.height,
                                            width: r.box.width * region.width, height: r.box.height * region.height))
        })
    }

    static func sortReadingOrder(_ lines: [Line]) -> [Line] {
        lines.sorted { a, b in
            let tol = max(4, min(a.rect.height, b.rect.height) * 0.5)
            if abs(a.rect.midY - b.rect.midY) > tol { return a.rect.midY < b.rect.midY }
            return a.rect.minX < b.rect.minX
        }
    }

    /// `t1 "text" @x,y` lines (screenshot pixels). Lines off the session display get no @x,y.
    /// `query` keeps only lines containing it. Returns rendered lines and the id → global point map.
    static func render(_ lines: [Line], query: String?, toScreenshot: (CGPoint) -> CGPoint?, max: Int = 150)
        -> (text: [String], targets: [String: CGPoint]) {
        var out: [String] = [], targets: [String: CGPoint] = [:]
        let q = query?.lowercased()
        var n = 0
        for l in lines {
            if let q, !l.text.lowercased().contains(q) { continue }
            if out.count >= max { out.append("… \(lines.count - n) more OCR lines not shown"); break }
            n += 1
            let id = "t\(n)"
            var s = "\(id) \"\(l.text.replacingOccurrences(of: "\"", with: "'").prefix(120))\""
            if let p = toScreenshot(l.center) { s += " @\(Int(p.x.rounded())),\(Int(p.y.rounded()))" }
            out.append(s)
            targets[id] = l.center
        }
        return (out, targets)
    }
}
