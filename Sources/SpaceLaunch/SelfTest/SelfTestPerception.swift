import AppKit
import ApplicationServices

/// `SpaceLaunch --selftest perception --out FILE`: checks for this area, run inside the signed app
/// (so it has the app's permissions). Returns a PASS/FAIL report, one line per check.
///
/// Everything acts on a test window this process creates itself (buttons with a tooltip, an
/// identifier, an icon only; a link-like view without AXPress; a canvas with drawn text; long
/// scroll views). The only synthetic input is two clicks inside that window, after checking the
/// screen is unlocked and the window's app is frontmost. Chrome, if running, is only read.
enum SelfTestPerception {
    @MainActor static func run(_ args: [String]) async -> String {
        var out: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            out.append((ok ? "PASS " : "FAIL ") + name + (detail.isEmpty ? "" : " — " + detail))
        }
        guard AXIsProcessTrusted() else { return "FAIL accessibility permission missing in the test copy" }

        // ---- Screen-independent checks (work even while the screen is locked).
        do {
            // Marks on a synthetic image.
            let base = solidImage(width: 400, height: 300)
            let m = Marks.Mark(id: "e14", rect: CGRect(x: 100, y: 120, width: 30, height: 24))
            if let img = try? Marks.draw(on: base, marks: [m]) {
                let tag = Marks.tagRect(for: m, imageSize: CGSize(width: 400, height: 300))
                let c = pixel(img, CGPoint(x: tag.minX + 1.5, y: tag.midY))
                let p = Marks.palette[0]
                check("P2 unit: tag drawn above the element in the palette colour",
                      abs(c.r - p.r) < 0.1 && abs(c.g - p.g) < 0.1 && abs(c.b - p.b) < 0.1 && tag.maxY <= m.rect.minY,
                      "tag \(tag) colour \(String(format: "%.2f %.2f %.2f", c.r, c.g, c.b))")
                let jpeg = try? Marks.draw(on: ComputerDriver.jpeg(base), marks: [m])
                check("P2 unit: JPEG round trip", jpeg.flatMap(Marks.decode)?.width == 400)
            } else {
                check("P2 unit: marks render", false)
            }
            // Vision OCR on a rendered image.
            let textImg = textImage("Zebra Canvas 8841", size: 28)
            let t0 = CFAbsoluteTimeGetCurrent()
            let rec = (try? await OCR.recognize(textImg)) ?? []
            check("P4 unit: fast OCR reads rendered text", rec.contains { $0.text.contains("8841") },
                  "\(rec.map(\.text)) in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")
            // Caption parsing.
            let names = IconCaptions.parseNames("1: Play\n2: ?\nIcon 3: Toggle the left sidebar now\n- 4: \"Share\"", count: 4)
            check("P3 unit: caption reply parsing", names == ["Play", nil, "Toggle the left", "Share"], "\(names)")
            // Real Haiku call on a synthetic icon, then a cache hit.
            let unitCache = FileManager.default.temporaryDirectory.appendingPathComponent("spacelaunch-perception-unit-icons.json")
            try? FileManager.default.removeItem(at: unitCache)
            let ic = IconCaptions(cacheURL: unitCache)
            let icon = iconImage(PerceptionFixture.drawPlay)
            let r1 = await ic.captions(bundle: "test.unit", appName: "Music Player", items: [.init(id: "a", image: icon, identifier: nil)])
            check("P3 unit: one Haiku call names a play icon", (r1["a"] ?? "").lowercased().contains("play"),
                  "caption=\(r1["a"] ?? "none") apiCalls=\(ic.apiCalls)" + (r1.isEmpty ? " (no credentials in the test copy?)" : ""))
            let r2 = await IconCaptions(cacheURL: unitCache).captions(bundle: "test.unit", appName: "Music Player",
                                                                      items: [.init(id: "b", image: icon, identifier: nil)], allowNetwork: false)
            check("P3 unit: persisted cache answers without the network", r2["b"] == r1["a"] && r2["b"] != nil, "\(r2)")
            try? FileManager.default.removeItem(at: unitCache)
        }

        if Guards.shared.screenIsLocked() {
            check("screen-dependent checks (test window, AX, capture, clicks)", false, "the screen is locked; nothing on screen can be checked until it's unlocked")
            return out.joined(separator: "\n")
        }

        let fx = PerceptionFixture()
        fx.show()
        defer { fx.close() }
        try? await Task.sleep(nanoseconds: 700_000_000)

        let driver = ComputerDriver()
        driver.beginSession()
        let ax = AXTools(driver: driver)
        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("spacelaunch-perception-icons.json")
        try? FileManager.default.removeItem(at: cacheURL)
        let captions = IconCaptions(cacheURL: cacheURL)
        ax.captions = captions
        ax.captionsEnabled = false
        let me = "pid:\(getpid())"

        func call(_ name: String, _ input: JSON) async -> ToolOutput {
            do { return try await ax.run(name: name, input: input) } catch let e as ToolError { return .error(e.message) } catch { return .error("\(error)") }
        }
        func idOf(_ text: String, containing needle: String) -> String? {
            for line in text.split(separator: "\n") where line.contains(needle) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if let first = t.split(separator: " ").first, first.hasPrefix("e") { return String(first) }
            }
            return nil
        }
        func line(_ text: String, _ needle: String) -> String {
            text.split(separator: "\n").first(where: { $0.contains(needle) }).map(String.init) ?? "(no line with \(needle))"
        }

        // ---- P1: tooltips and identifiers label icon buttons.
        let t0 = CFAbsoluteTimeGetCurrent()
        let s1 = await call("ax_snapshot", ["app": me])
        let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        let text1 = s1.text ?? ""
        check("snapshot of the test window", !s1.isError && text1.contains("Plain Title"), s1.isError ? text1 : "\(ms) ms, \(text1.split(separator: "\n").count) lines")
        check("P1 tooltip labels an icon button", text1.contains("\"Compose Message\" (help)"), line(text1, "Compose"))
        check("P1 identifier labels an icon button", text1.contains("\"sketch button\" (id)"), line(text1, "sketch"))
        let unlabeledLine = text1.split(separator: "\n").first { $0.contains("AXButton") && !$0.contains("\"") }.map(String.init) ?? ""
        check("P1 truly unlabeled icon stays unlabeled (caption candidate)", !unlabeledLine.isEmpty, unlabeledLine)

        // ---- A3: stable ids.
        let composeID = idOf(text1, containing: "Compose Message")
        let s2 = await call("ax_snapshot", ["app": me])
        let composeID2 = idOf(s2.text ?? "", containing: "Compose Message")
        check("A3 same id across snapshots", composeID != nil && composeID == composeID2, "\(composeID ?? "nil") / \(composeID2 ?? "nil")")
        let s3 = await call("ax_snapshot", ["app": me, "query": "compose"])
        check("A3 same id in a query snapshot", idOf(s3.text ?? "", containing: "Compose Message") == composeID, line(s3.text ?? "", "Compose"))
        let plainID = idOf(text1, containing: "Plain Title")
        check("A3 other ids stable too", plainID != nil && plainID == idOf(s2.text ?? "", containing: "Plain Title"), plainID ?? "nil")

        fx.recreateCompose()
        try? await Task.sleep(nanoseconds: 150_000_000)
        let s4 = await call("ax_snapshot", ["app": me])
        check("A3 re-created view keeps its id", idOf(s4.text ?? "", containing: "Compose Message") == composeID, line(s4.text ?? "", "Compose"))

        fx.recreateCompose()  // stale: no snapshot after this
        try? await Task.sleep(nanoseconds: 150_000_000)
        if let composeID {
            let p = await call("ax_press", ["id": composeID])
            try? await Task.sleep(nanoseconds: 100_000_000)
            check("A3 stale id re-resolved and pressed", !p.isError && fx.composePresses == 1, "\(p.text ?? "") presses=\(fx.composePresses)")
        } else {
            check("A3 stale id re-resolved and pressed", false, "no compose id")
        }
        let unknown = await call("ax_press", ["id": "e99999"])
        check("A3 unknown id gives a clear error", unknown.isError && (unknown.text ?? "").contains("no snapshot has listed it"), unknown.text ?? "")

        // ---- F10: full window text.
        let rFull = await call("read_window", ["app": me])
        let full = rFull.text ?? ""
        check("F10 read_window returns scrolled-off text", full.contains("Row item 080") && full.contains("Line 0300"), rFull.isError ? full : "\(full.count) chars")
        let rVis = await call("read_window", ["app": me, "full_text": false])
        check("F10 full_text=false stays visible-only", !(rVis.text ?? "").contains("Row item 080") && (rVis.text ?? "").contains("Row item 001"), "\((rVis.text ?? "").count) chars")
        check("F10 ax_snapshot is clipped (contrast)", !(s2.text ?? "").contains("Row item 080"))
        let rCap = await call("read_window", ["app": me, "max_chars": 1000])
        check("F10 cap and truncation note", (rCap.text ?? "").contains("truncated at 1000"), String((rCap.text ?? "").suffix(80)))

        // ---- P4: OCR.
        let o1 = await call("ocr", ["app": me])
        let ocrText = o1.text ?? ""
        let zebra = line(ocrText, "8841")
        check("P4 ocr reads canvas-drawn text", !o1.isError && zebra.contains("Zebra"), o1.isError ? ocrText : zebra)
        if let expected = driver.globalToScreenshot(fx.canvasTextCenterGlobal), let at = zebra.range(of: "@") {
            let nums = zebra[at.upperBound...].split(separator: ",").compactMap { Double($0.prefix(while: { $0.isNumber || $0 == "." })) }
            let d = nums.count >= 2 ? hypot(nums[0] - expected.x, nums[1] - expected.y) : 999
            check("P4 ocr coordinates map to screenshot pixels", d < 40, "got \(nums), expected ~(\(Int(expected.x)), \(Int(expected.y))), off by \(Int(d)) px")
        } else {
            check("P4 ocr coordinates map to screenshot pixels", false, "no @x,y or window off the session display: \(zebra)")
        }
        let q = await call("ax_snapshot", ["app": me, "query": "zebra"])
        check("P4 query miss falls back to OCR", (q.text ?? "").contains("OCR text") && (q.text ?? "").contains("8841"), line(q.text ?? "", "8841"))

        // ---- A2: press without AXPress → real click (needs our window frontmost).
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        if locked {
            check("A2 click fallback (screen locked; not run)", false, "screen is locked")
        } else {
            fx.window.makeKeyAndOrderFront(nil)
            let front = await Focus.ensureFrontmost(pid: getpid())
            fx.window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(nanoseconds: 200_000_000)
            let probeID = idOf(s2.text ?? "", containing: "Probe Area")
            if front, let probeID {
                let p = await call("ax_press", ["id": probeID])
                try? await Task.sleep(nanoseconds: 200_000_000)
                check("A2 link without AXPress gets a real click, not AXShowMenu",
                      !p.isError && fx.probe.clicks == 1 && fx.probe.showMenus == 0 && (p.text ?? "").contains("real click"),
                      "\(p.text ?? "") clicks=\(fx.probe.clicks) showMenus=\(fx.probe.showMenus)")
                let cm = await call("ax_press", ["id": probeID, "context_menu": true])
                check("A2 context_menu=true uses AXShowMenu", !cm.isError && fx.probe.showMenus == 1, cm.text ?? "")
                // OCR t-id press on the canvas.
                _ = await call("ocr", ["app": me, "query": "8841"])
                let tp = await call("ax_press", ["id": "t1"])
                try? await Task.sleep(nanoseconds: 200_000_000)
                check("P4 ax_press on an OCR t-id clicks the text", !tp.isError && fx.canvas.clicks == 1, "\(tp.text ?? "") clicks=\(fx.canvas.clicks)")
            } else {
                check("A2 click fallback", false, "frontmost=\(front) probeID=\(probeID ?? "nil") line=\(line(s2.text ?? "", "Probe"))")
            }

            // ---- menu_select brings the app forward first. An accessory app has no drawn menu bar
            // (so no AX menu bar items): be a regular app for a moment.
            NSApp.setActivationPolicy(.regular)
            NSApp.mainMenu = NSApp.mainMenu
            try? await Task.sleep(nanoseconds: 300_000_000)
            let m = await call("menu_select", ["app": me, "path": ["PercTest", "Ping Perception"]])
            try? await Task.sleep(nanoseconds: 150_000_000)
            if args.contains("--dump") {
                let appEl = AXUIElementCreateApplication(getpid())
                var mb: CFTypeRef?
                AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &mb)
                var kids: CFTypeRef?
                if let mb { AXUIElementCopyAttributeValue(mb as! AXUIElement, kAXChildrenAttribute as CFString, &kids) }
                let titles = ((kids as? [AXUIElement]) ?? []).map { e -> String in
                    var t: CFTypeRef?; AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &t); return (t as? String) ?? "?"
                }
                out.append("dump menu: NSApp=\(NSApp.mainMenu?.items.map(\.title) ?? []) AX(main)=\(titles) policy=\(NSApp.activationPolicy().rawValue) active=\(NSApp.isActive)")
            }
            NSApp.setActivationPolicy(.accessory)
            check("menu_select (ensureFrontmost first)", !m.isError && fx.menuPings == 1, "\(m.text ?? "") pings=\(fx.menuPings)")
        }

        // ---- P2: set-of-marks.
        let mk = await call("ax_snapshot", ["app": me, "marked_screenshot": true])
        if let jpeg = mk.imageJPEG, let img = Marks.decode(jpeg), let composeID = idOf(mk.text ?? "", containing: "Compose Message"),
           let f = fx.composeFrameGlobal, let a = driver.globalToScreenshot(f.origin),
           let b = driver.globalToScreenshot(CGPoint(x: f.maxX - 0.5, y: f.maxY - 0.5)) {
            let tag = Marks.tagRect(for: Marks.Mark(id: composeID, rect: CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)),
                                    imageSize: CGSize(width: img.width, height: img.height))
            let c = pixel(img, CGPoint(x: tag.minX + 1.5, y: tag.midY))
            let near = Marks.palette.contains { abs($0.r - c.r) < 0.25 && abs($0.g - c.g) < 0.25 && abs($0.b - c.b) < 0.25 }
            check("P2 marked screenshot draws the id tag on the element", near,
                  "tag at \(Int(tag.minX)),\(Int(tag.minY)) color \(String(format: "%.2f %.2f %.2f", c.r, c.g, c.b)); \(line(mk.text ?? "", "screenshot attached"))")
        } else {
            check("P2 marked screenshot draws the id tag on the element", false, mk.isError ? (mk.text ?? "") : "no image / no compose frame / off display")
        }

        // ---- P3: icon captions (one real Haiku call) via look.
        if args.contains("--dump"), let shot = try? await WindowCapture.captureFront(pid: getpid()), let f = fx.playFrameGlobal {
            let dir = URL(fileURLWithPath: "/private/tmp/claude-501/s/711202624415/scratchpad/perception")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let png = IconCaptions.png(shot.image) { try? png.write(to: dir.appendingPathComponent("window.png")) }
            if let c = WindowCapture.crop(shot, global: f), let png = IconCaptions.png(IconCaptions.padded(IconCaptions.autoContrast(c))) { try? png.write(to: dir.appendingPathComponent("play-crop.png")) }
            out.append("dump: shot frame \(shot.frame) scale \(shot.scale) image \(shot.image.width)x\(shot.image.height) play \(f)")
        }
        ax.captionsEnabled = true
        let lk = await call("look", ["app": me])
        let capLine = (lk.text ?? "").split(separator: "\n").first { $0.contains("(icon)") }.map(String.init) ?? ""
        check("look returns text + marked image", !lk.isError && lk.imageJPEG != nil && (lk.text ?? "").contains("tag N marks element"), lk.isError ? (lk.text ?? "") : "")
        check("P3 unlabeled icon gets a Haiku caption", capLine.lowercased().contains("play"),
              capLine.isEmpty ? "no (icon) line; apiCalls=\(captions.apiCalls); reply=\(captions.lastReply.debugDescription)" : capLine)
        let cacheText = (try? String(contentsOf: cacheURL, encoding: .utf8)) ?? ""
        check("P3 caption cached on disk", cacheText.contains("px:"), "\(cacheText.count) bytes")
        let callsBefore = captions.apiCalls
        let s5 = await call("ax_snapshot", ["app": me])
        check("P3 next snapshot shows the caption with no new API call",
              (s5.text ?? "").contains("(icon)") && captions.apiCalls == callsBefore, line(s5.text ?? "", "(icon)"))
        // A fresh instance reading the same cache file answers without the network.
        let c2 = IconCaptions(cacheURL: cacheURL)
        if let shot = try? await WindowCapture.captureFront(pid: getpid()), let f = fx.playFrameGlobal, let crop = WindowCapture.crop(shot, global: f) {
            let r = await c2.captions(bundle: Bundle.main.bundleIdentifier ?? "?", appName: "SpaceLaunch", items: [.init(id: "x", image: crop, identifier: nil)], allowNetwork: false)
            check("P3 persistent cache hit by icon pixels", (r["x"] ?? "").lowercased().contains("play"), "\(r)")
        } else {
            check("P3 persistent cache hit by icon pixels", false, "couldn't capture the test window")
        }
        try? FileManager.default.removeItem(at: cacheURL)

        // ---- P6: Chrome (read-only): manual accessibility fills the web area; Enhanced UI not left on.
        if let chrome = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.google.Chrome" }) {
            let cs = await call("ax_snapshot", ["app": "com.google.Chrome", "max_elements": 60])
            let el = AXUIElementCreateApplication(chrome.processIdentifier)
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(el, "AXEnhancedUserInterface" as CFString, &v)
            let enhanced = (v as? Bool) ?? false
            let web = (cs.text ?? "").contains("AXWebArea")
            check("P6 Chrome is detected as a Chromium browser", AXTools.chromiumKind(chrome) == .browser)
            check("P6 Chrome web content read without leaving AXEnhancedUserInterface on",
                  !cs.isError && (!enhanced || NSWorkspace.shared.isVoiceOverEnabled) && (web || (cs.text ?? "").contains("windows: none")),
                  "enhanced=\(enhanced) webArea=\(web) lines=\((cs.text ?? "").split(separator: "\n").count)")
        } else {
            check("P6 Chrome checks skipped (Chrome not running)", true)
        }

        if args.contains("--dump") { out.append("---- snapshot 1:\n" + text1 + "\n---- read_window:\n" + String(full.prefix(1500))) }
        return out.joined(separator: "\n")
    }

    private static func context(_ w: Int, _ h: Int) -> CGContext {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    private static func solidImage(width: Int, height: Int) -> CGImage {
        let ctx = context(width, height)
        ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private static func textImage(_ s: String, size: CGFloat) -> CGImage {
        let ctx = context(520, 80)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 520, height: 80))
        let g = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = g
        (s as NSString).draw(at: NSPoint(x: 16, y: 22), withAttributes: [.font: NSFont.boldSystemFont(ofSize: size), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()!
    }

    private static func iconImage(_ draw: (NSRect) -> Void) -> CGImage {
        let ctx = context(40, 40)
        ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        let g = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = g
        draw(NSRect(x: 8, y: 8, width: 24, height: 24))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()!
    }

    private static func pixel(_ img: CGImage, _ p: CGPoint) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        var px = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return (0, 0, 0) }
        ctx.draw(img, in: CGRect(x: -floor(p.x), y: -(CGFloat(img.height) - 1 - floor(p.y)), width: CGFloat(img.width), height: CGFloat(img.height)))
        return (CGFloat(px[0]) / 255, CGFloat(px[1]) / 255, CGFloat(px[2]) / 255)
    }
}

// MARK: - Fixture

/// A link-like view with no AXPress (like a Chrome link) that records clicks and context-menu requests.
private final class ProbeView: NSView {
    var clicks = 0, showMenus = 0, presses = 0
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { clicks += 1 }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemTeal.withAlphaComponent(0.3).setFill(); bounds.fill()
        ("Probe Area" as NSString).draw(at: NSPoint(x: 8, y: 8), withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
    }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .link }
    override func accessibilityLabel() -> String? { "Probe Area" }
    override func accessibilityPerformShowMenu() -> Bool { showMenus += 1; return true }
    override func accessibilityPerformPress() -> Bool { presses += 1; return false }
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(accessibilityPerformPress) { return false }
        return super.isAccessibilitySelectorAllowed(selector)
    }
}

/// Custom-drawn text, invisible to Accessibility (like a canvas or game).
private final class CanvasView: NSView {
    var clicks = 0
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { clicks += 1 }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill(); bounds.fill()
        ("Zebra Canvas 8841" as NSString).draw(at: NSPoint(x: 16, y: 18),
                                                withAttributes: [.font: NSFont.boldSystemFont(ofSize: 28), .foregroundColor: NSColor.black])
    }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

@MainActor
private final class PerceptionFixture: NSObject {
    let window: NSWindow
    let probe = ProbeView(frame: NSRect(x: 340, y: 16, width: 150, height: 40))
    let canvas = CanvasView(frame: NSRect(x: 20, y: 80, width: 380, height: 70))
    private var compose: NSButton?
    private var play: NSButton?
    private(set) var composePresses = 0
    private(set) var menuPings = 0
    private var menuItem: NSMenuItem?

    override init() {
        let size = NSSize(width: 780, height: 420)
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let origin = NSPoint(x: vf.maxX - size.width - 40, y: vf.minY + 60)
        window = NSWindow(contentRect: NSRect(origin: origin, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "SpaceLaunch Perception Test"
        window.isReleasedWhenClosed = false
        super.init()
        let root = FlippedView(frame: NSRect(origin: .zero, size: size))
        window.contentView = root

        let plain = NSButton(title: "Plain Title", target: self, action: #selector(noop))
        plain.frame = NSRect(x: 20, y: 18, width: 120, height: 30)
        root.addSubview(plain)

        makeCompose()

        let sketch = Self.iconButton(Self.drawCircle)
        sketch.frame = NSRect(x: 210, y: 18, width: 36, height: 30)
        sketch.identifier = NSUserInterfaceItemIdentifier("sketchButton")
        sketch.setAccessibilityIdentifier("sketchButton")
        root.addSubview(sketch)

        let playBtn = Self.iconButton(Self.drawPlay)
        playBtn.frame = NSRect(x: 260, y: 14, width: 44, height: 40)
        root.addSubview(playBtn)
        play = playBtn

        root.addSubview(probe)
        root.addSubview(canvas)

        // Long list of labels in a scroll view: only the first few are visible.
        let listScroll = NSScrollView(frame: NSRect(x: 20, y: 170, width: 340, height: 220))
        listScroll.hasVerticalScroller = true
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: 320, height: 80 * 26 + 10))
        for i in 1...80 {
            let l = NSTextField(labelWithString: String(format: "Row item %03d", i))
            l.frame = NSRect(x: 8, y: CGFloat(i - 1) * 26 + 4, width: 280, height: 20)
            doc.addSubview(l)
        }
        listScroll.documentView = doc
        root.addSubview(listScroll)

        // Long text view.
        let textScroll = NSTextView.scrollableTextView()
        textScroll.frame = NSRect(x: 400, y: 170, width: 360, height: 220)
        if let tv = textScroll.documentView as? NSTextView {
            tv.string = (1...300).map { String(format: "Line %04d the quick brown fox jumps over the lazy dog", $0) }.joined(separator: "\n")
        }
        root.addSubview(textScroll)

        // A menu to test menu_select.
        let mainMenu: NSMenu
        if let m = NSApp.mainMenu { mainMenu = m } else {
            // The first item of a main menu is always the application menu: give it one.
            mainMenu = NSMenu()
            let appItem = NSMenuItem(title: "SpaceLaunch", action: nil, keyEquivalent: "")
            appItem.submenu = NSMenu(title: "SpaceLaunch")
            mainMenu.addItem(appItem)
        }
        let top = NSMenuItem(title: "PercTest", action: nil, keyEquivalent: "")
        let sub = NSMenu(title: "PercTest")
        let item = NSMenuItem(title: "Ping Perception", action: #selector(ping), keyEquivalent: "")
        item.target = self
        sub.addItem(item)
        top.submenu = sub
        mainMenu.addItem(top)
        NSApp.mainMenu = mainMenu // re-assign so the menu bar (and its AX tree) is rebuilt
        menuItem = top
    }

    func show() {
        window.orderFrontRegardless()
    }

    func close() {
        if let menuItem { NSApp.mainMenu?.removeItem(menuItem) }
        window.orderOut(nil)
        window.close()
    }

    @objc private func noop() {}
    @objc private func ping() { menuPings += 1 }
    @objc private func composePressed() { composePresses += 1 }

    /// Replaces the compose button with a brand-new view (same tooltip, same frame).
    func recreateCompose() {
        compose?.removeFromSuperview()
        makeCompose()
    }

    private func makeCompose() {
        let b = Self.iconButton(Self.drawSquare)
        b.frame = NSRect(x: 160, y: 18, width: 36, height: 30)
        b.toolTip = "Compose Message"
        b.target = self
        b.action = #selector(composePressed)
        window.contentView?.addSubview(b)
        compose = b
    }

    private func globalFrame(_ v: NSView?) -> CGRect? {
        guard let v, let w = v.window else { return nil }
        let r = w.convertToScreen(v.convert(v.bounds, to: nil))
        let primaryH = NSScreen.screens.first?.frame.height ?? r.maxY
        return CGRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height)
    }
    var composeFrameGlobal: CGRect? { globalFrame(compose) }
    var playFrameGlobal: CGRect? { globalFrame(play) }
    var canvasTextCenterGlobal: CGPoint {
        let f = globalFrame(canvas) ?? .zero
        let w = ("Zebra Canvas 8841" as NSString).size(withAttributes: [.font: NSFont.boldSystemFont(ofSize: 28)])
        return CGPoint(x: f.minX + 16 + w.width / 2, y: f.minY + 18 + w.height / 2)
    }

    static func iconButton(_ draw: @escaping (NSRect) -> Void) -> NSButton {
        let img = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { r in draw(r); return true }
        let b = NSButton(image: img, target: nil, action: nil)
        b.bezelStyle = .regularSquare
        b.imagePosition = .imageOnly
        return b
    }
    static func drawSquare(_ r: NSRect) { NSColor.black.setStroke(); NSBezierPath(rect: r.insetBy(dx: 3, dy: 3)).stroke() }
    static func drawCircle(_ r: NSRect) { NSColor.black.setStroke(); NSBezierPath(ovalIn: r.insetBy(dx: 3, dy: 3)).stroke() }
    static func drawPlay(_ r: NSRect) {
        NSColor.black.setFill()
        let p = NSBezierPath()
        p.move(to: NSPoint(x: r.minX + 4, y: r.minY + 2))
        p.line(to: NSPoint(x: r.maxX - 2, y: r.midY))
        p.line(to: NSPoint(x: r.minX + 4, y: r.maxY - 2))
        p.close()
        p.fill()
    }
}
