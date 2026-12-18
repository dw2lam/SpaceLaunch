import AppKit
import WebKit
import ApplicationServices

/// `SpaceLaunch --selftest driver --out FILE`: checks for this area, run inside the signed app
/// (so it has the app's permissions). Returns a PASS/FAIL report, one line per check.
///
/// Pure checks first (coordinate math, scroll plans, paths, effect text), then live checks that
/// drive ONLY a test window this process creates (typing, clicks, drawing, scrolling, settle).
enum SelfTestDriver {
    @MainActor static func run(_ args: [String]) async -> String {
        let r = Report()
        if args.contains("experiment") { await experiments(r); return r.lines.joined(separator: "\n") }
        pureChecks(r)
        await liveChecks(r)
        return r.lines.joined(separator: "\n")
    }

    @MainActor final class Report {
        var lines: [String] = []
        func add(_ name: String, _ ok: Bool, _ d: String) {
            lines.append("\(ok ? "PASS" : "FAIL") \(name)\(d.isEmpty ? "" : " — \(d)")")
        }
    }

    // MARK: pure

    @MainActor static func pureChecks(_ rep: Report) {
        func check(_ n: String, _ ok: Bool, _ d: @autoclosure () -> String = "") { rep.add(n, ok, d()) }
        // Display mapping: Retina main display and a secondary display left of / above it.
        let main = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let side = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        let mainSize = ComputerDriver.screenshotSize(forDisplayPoints: main.size)
        let sideSize = ComputerDriver.screenshotSize(forDisplayPoints: side.size)
        check("screenshot size main 1800x1169 -> 1280x831", mainSize == CGSize(width: 1280, height: 831), "\(mainSize)")
        check("screenshot size side 1920x1080 -> 1280x720", sideSize == CGSize(width: 1280, height: 720), "\(sideSize)")
        var worst: CGFloat = 0
        for (b, s) in [(main, mainSize), (side, sideSize)] {
            for p in [CGPoint(x: 0, y: 0), CGPoint(x: 640.5, y: 400.25), CGPoint(x: s.width - 0.5, y: s.height - 0.5), CGPoint(x: 13, y: 700)] {
                guard let g = try? ComputerDriver.map(screenshot: p, size: s, bounds: b),
                      let back = ComputerDriver.unmap(global: g, size: s, bounds: b) else { worst = 999; continue }
                worst = max(worst, hypot(back.x - p.x, back.y - p.y))
                if !b.contains(g) { worst = 999 }
            }
        }
        check("display map/unmap round trip, both displays", worst < 0.001, "max error \(worst)")
        let g0 = try? ComputerDriver.map(screenshot: CGPoint(x: 640, y: 360), size: sideSize, bounds: side)
        check("secondary display offset applied", g0 == CGPoint(x: -960, y: 340), "\(String(describing: g0))")
        check("outside-screenshot coordinate throws", (try? ComputerDriver.map(screenshot: CGPoint(x: 1280, y: 10), size: mainSize, bounds: main)) == nil)
        check("global on other display unmaps to nil", ComputerDriver.unmap(global: CGPoint(x: -5, y: 10), size: mainSize, bounds: main) == nil)
        let gp = ComputerDriver.globalPoint(fromScreenshot: CGPoint(x: 10, y: 10), display: CGMainDisplayID())
        check("globalPoint(fromScreenshot:display:) on main", gp != nil && CGDisplayBounds(CGMainDisplayID()).contains(gp!))

        // Window captures (P5): Retina window, mapping back through the window origin.
        let frame = CGRect(x: 300, y: 120, width: 1200, height: 800)
        let img = ComputerDriver.windowImageSize(framePoints: frame.size, backingScale: 2, maxLongEdge: ComputerDriver.modelMaxLongEdge)
        check("max window image within model limits", max(img.width, img.height) <= 2576 && ComputerDriver.visualTokens(img) <= 4784
              && img.width <= 2400 && abs(img.width / img.height - 1.5) < 0.01, "\(img) tokens \(ComputerDriver.visualTokens(img))")
        let hi = ComputerDriver.windowImageSize(framePoints: frame.size, backingScale: 2, maxLongEdge: 1920)
        check("high window image 1920 long edge, > screenshot detail", hi.width == 1920 && hi.height == 1280, "\(hi)")
        let small = ComputerDriver.windowImageSize(framePoints: CGSize(width: 400, height: 300), backingScale: 2, maxLongEdge: 1920)
        check("small window never upscaled past native", small == CGSize(width: 800, height: 600), "\(small)")
        var wErr: CGFloat = 0
        for p in [CGPoint(x: 0, y: 0), CGPoint(x: 960, y: 640), CGPoint(x: 1919, y: 1279)] {
            let gl = ComputerDriver.mapWindow(image: p, imageSize: hi, frame: frame)
            guard let back = ComputerDriver.unmapWindow(global: gl, imageSize: hi, frame: frame) else { wErr = 999; continue }
            wErr = max(wErr, hypot(back.x - p.x, back.y - p.y))
            // window image -> screenshot via the affine transform == via global.
            let t = ComputerDriver.windowToScreenshot(frame: frame, imageSize: hi, displayBounds: main, screenshotSize: mainSize)
            let viaT = CGPoint(x: t.ox + p.x * t.kx, y: t.oy + p.y * t.ky)
            if let viaG = ComputerDriver.unmap(global: gl, size: mainSize, bounds: main) { wErr = max(wErr, hypot(viaT.x - viaG.x, viaT.y - viaG.y)) }
        }
        check("window image <-> global <-> screenshot mapping", wErr < 0.01, "max error \(wErr)")
        let center = ComputerDriver.mapWindow(image: CGPoint(x: 960, y: 640), imageSize: hi, frame: frame)
        check("window image center = window center (origin offset)", center == CGPoint(x: 900, y: 520), "\(center)")
        // Window on the secondary display.
        let sf = CGRect(x: -1500, y: 0, width: 800, height: 600)
        let simg = ComputerDriver.windowImageSize(framePoints: sf.size, backingScale: 1, maxLongEdge: 1920)
        let st = ComputerDriver.windowToScreenshot(frame: sf, imageSize: simg, displayBounds: side, screenshotSize: sideSize)
        let sg = ComputerDriver.mapWindow(image: CGPoint(x: 100, y: 50), imageSize: simg, frame: sf)
        let sv = ComputerDriver.unmap(global: sg, size: sideSize, bounds: side)
        check("window mapping on secondary display (1x)", sv != nil && abs(sv!.x - (st.ox + 100 * st.kx)) < 0.01 && abs(sv!.y - (st.oy + 50 * st.ky)) < 0.01,
              "\(String(describing: sv))")
        let zr = ComputerDriver.unmapRect(global: CGRect(x: 1700, y: 1100, width: 300, height: 300), size: mainSize, bounds: main)
        check("rect clipped to screenshot", zr != nil && abs(zr!.maxX - 1280) < 0.01 && abs(zr!.maxY - 831) < 0.01, "\(String(describing: zr))")

        // Scroll plans (A7).
        var planOK = true
        var detail = ""
        for amount in [1, 2, 3, 5, 10, 25, 50] {
            let total = amount * 100
            let plan = ComputerDriver.scrollPlan(totalPx: total, amount: amount)
            let sum = plan.reduce(0) { $0 + $1.delta }
            let maxStep = plan.map(\.delta).max() ?? 0
            let hasMomentum = plan.contains { $0.momentum != 0 && $0.delta > 0 }
            let plain = ComputerDriver.scrollPlan(totalPx: total, amount: amount, gesture: false)
            if plain.reduce(0, { $0 + $1.delta }) != total || plain.contains(where: { $0.phase != 0 || $0.momentum != 0 || $0.delta <= 0 }) { planOK = false }
            if amount > 3 && !(plan.suffix(2).map(\.momentum) == [1, 3]) { planOK = false }   // fling cancel
            let frames = plan.filter { $0.phase == 2 }.count
            if sum != total || (amount <= 3) != hasMomentum || plan.first?.phase != 1 || plan.contains(where: { $0.delta < 0 }) { planOK = false }
            if amount == 10 && maxStep > 25 { planOK = false }
            if amount == 50 && frames < 280 { planOK = false }   // 2.5 s at 120 Hz: a glide, not a whip
            detail += "\(amount):\(plan.count)ev/max\(maxStep) "
        }
        check("scroll plans (gesture + plain): exact totals, small steps, momentum only for flicks, long glides", planOK, detail)
        check("scroll duration grows with amount (0.4 s → 2.5 s)",
              abs(ComputerDriver.scrollDuration(amount: 3) - 0.4) < 0.001 && abs(ComputerDriver.scrollDuration(amount: 50) - 2.5) < 0.001)

        // Paths (A8).
        let circle = DrawPath.circle(center: CGPoint(x: 500, y: 400), radius: 100)
        let rs = DrawPath.resample(circle, count: 240)
        let radErr = rs.map { abs(hypot($0.x - 500, $0.y - 400) - 100) }.max() ?? 99
        let gaps = zip(rs, rs.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        check("circle path resampled evenly", rs.count == 240 && radErr < 0.2 && (gaps.max()! - gaps.min()!) < 0.3,
              "radius err \(radErr), gap \(gaps.min()!)…\(gaps.max()!)")
        let ctrl = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 50), CGPoint(x: 200, y: 0)]
        let sm = DrawPath.smooth(ctrl, closed: false)
        check("smooth path passes through its points", sm.contains(where: { hypot($0.x - 100, $0.y - 50) < 0.01 }) && sm.last == ctrl.last && sm.count > 20)
        let gpath = try? DrawTools.globalPath(["center": [10, 10], "radius": 5], map: { $0 })
        check("draw_path circle input -> closed path", gpath?.count == 73 && gpath?.first == gpath?.last)

        // Typing chunks (A6).
        let pieces = ComputerDriver.typePieces(String(repeating: "a😀", count: 30) + "\nok")
        let chunkOK = pieces.allSatisfy { if case .text(let s) = $0 { return s.utf16.count <= 20 } else { return true } }
        check("type chunks ≤ 20 UTF-16, emoji never split, newline = Return", chunkOK && pieces.contains(.key(36)))

        // Toolset config (A4).
        let def = ComputerDriver().toolDefinitions.first ?? [:]
        let wait = ((def["configs"] as? JSON)?["wait"] as? JSON)?["enabled"] as? Bool
        check("computer toolset withholds `wait`", def["type"] as? String == "computer_toolset_20260801" && wait == false, def.jsonString())
        check("custom tools defined", DrawTools(driver: ComputerDriver()).toolDefinitions.count == 1
              && WaitTools(driver: ComputerDriver()).toolDefinitions.count == 1 && WindowShotTools(driver: ComputerDriver()).toolDefinitions.count == 1)

        // Effect text (A5).
        var a = UISnapshot(); a.pid = 1; a.app = "Notes"; a.windowTitle = "Notes"; a.windowCount = 1; a.focusedRole = "AXTextArea"; a.focusedValue = "hi"
        let probe = Settle.Probe(start: 0, before: a, frameLive: true, animated: nil, noisy: [], browser: false)
        let same = Settle.effect(probe, Settle.Result(waitedMs: 150, timedOut: false, axEvents: [], screenChanged: false, after: a))
        check("effect: nothing changed", same.contains("nothing changed"), same)
        var b = a; b.focusedValue = "hi there"
        let val = Settle.effect(probe, Settle.Result(waitedMs: 150, timedOut: false, axEvents: [kAXValueChangedNotification], screenChanged: true, after: b))
        check("effect: value change", val.contains("\"hi\" → \"hi there\""), val)
        var c = a; c.pid = 2; c.app = "Chrome"
        let app = Settle.effect(probe, Settle.Result(waitedMs: 150, timedOut: false, axEvents: [], screenChanged: true, after: c))
        check("effect: app switch", app.contains("Notes → Chrome"), app)
        var d = a; d.focusedRole = "AXTextField"; d.focusedLabel = "Search"
        let foc = Settle.effect(probe, Settle.Result(waitedMs: 150, timedOut: true, axEvents: [], screenChanged: true, after: d))
        check("effect: focus change + still changing", foc.contains("focus → AXTextField \"Search\"") && foc.contains("still changing"), foc)
    }


    // MARK: experiments (diagnostics: `selftest.sh driver experiment`)

    @MainActor static func experiments(_ rep: Report) async {
        guard !Guards.shared.screenIsLocked() else { rep.add("locked", false, ""); return }
        ComputerDriver.captureOwnWindows = true
        let rig = TestRig()
        defer { rig.window.orderOut(nil); ComputerDriver.captureOwnWindows = false; FrameStream.shared.stop(); FrameStream.debugSink = nil }
        let driver = ComputerDriver()
        driver.beginSession()
        _ = await Focus.ensureFrontmost(pid: getpid())
        try? await Task.sleep(nanoseconds: 600_000_000)
        // Dirty rects.
        let box = LinesBox()
        FrameStream.debugSink = { box.add($0) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        box.clear()
        rig.flash.layer?.backgroundColor = NSColor.systemPink.cgColor
        try? await Task.sleep(nanoseconds: 400_000_000)
        FrameStream.debugSink = nil
        for l in box.all.prefix(1) { rep.add("frame", true, String(l.prefix(300))) }
        rep.add("flash rect (global)", true, "\(rig.quartzFrame(rig.window.convertToScreen(rig.flash.convert(rig.flash.bounds, to: nil))))")
        // Scroll deltas.
        let sp = rig.global(rig.scroll)
        if let m = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: sp, mouseButton: .left) {
            m.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag); m.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let src = CGEventSource(stateID: .hidSystemState)
        func post(_ v: Int32, phase: Int64?, point: Bool, fixed: Bool, count: UInt32 = 1) {
            let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: count, wheel1: v, wheel2: 0, wheel3: 0)!
            e.location = sp
            e.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
            if let phase { e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase) }
            if point { e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(v)) }
            if fixed { e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(v)) }
            e.post(tap: .cghidEventTap)
        }
        func probeFields() -> String {
            let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 1, wheel1: -10, wheel2: 0, wheel3: 0)!
            return "default fields for -10px: delta1=\(e.getIntegerValueField(.scrollWheelEventDeltaAxis1)) point1=\(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)) fixed1=\(e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)) cont=\(e.getIntegerValueField(.scrollWheelEventIsContinuous))"
        }
        rep.add("fields", true, probeFields())
        func ev(_ v: Int32, phase: Int64, momentum: Int64 = 0, tag: Bool = true) {
            let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 1, wheel1: v, wheel2: 0, wheel3: 0)!
            e.location = sp
            if tag { e.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag) }
            e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
            e.post(tap: .cghidEventTap)
        }
        func gap() async { try? await Task.sleep(nanoseconds: 8_000_000) }
        func cases(_ at: CGPoint) -> [(String, () async -> Void)] {
            func evp(_ v: Int32, phase: Int64, momentum: Int64 = 0) {
                let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 1, wheel1: v, wheel2: 0, wheel3: 0)!
                e.location = at
                e.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
                e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
                e.post(tap: .cghidEventTap)
            }
            return [
                ("plain", { for _ in 0..<20 { let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 1, wheel1: -10, wheel2: 0, wheel3: 0)!; e.location = at; e.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag); e.post(tap: .cghidEventTap); await gap() } }),
                ("phase no end", { evp(0, phase: 1); for _ in 0..<20 { evp(-10, phase: 2); await gap() } }),
                ("phase end4+momentum zero", { evp(0, phase: 1); for _ in 0..<20 { evp(-10, phase: 2); await gap() }; evp(0, phase: 4); evp(0, phase: 0, momentum: 1); evp(0, phase: 0, momentum: 3) }),
                ("phase began-with-delta, end4+mz", { evp(-10, phase: 1); for _ in 0..<19 { evp(-10, phase: 2); await gap() }; evp(0, phase: 4); evp(0, phase: 0, momentum: 1); evp(0, phase: 0, momentum: 3) }),
            ]
        }
        for c in cases(sp) {
            rig.scrollTo(1000)
            try? await Task.sleep(nanoseconds: 700_000_000)
            let y0 = rig.scrollY
            await c.1()
            try? await Task.sleep(nanoseconds: 900_000_000)
            rep.add("NSScrollView \(c.0)", true, "moved \(rig.scrollY - y0) of 200")
        }
        // WebKit (handles wheel events itself, like browsers).
        let web = WKWebView(frame: rig.canvas.frame)
        rig.window.contentView?.addSubview(web)
        web.loadHTMLString("<html><body style='margin:0'><div style='height:20000px;background:linear-gradient(red,blue)'></div></body></html>", baseURL: nil)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let wp = rig.global(web)
        func webY() async -> Double { ((try? await web.evaluateJavaScript("window.scrollY")) as? NSNumber)?.doubleValue ?? -1 }
        for c in cases(wp) {
            _ = try? await web.evaluateJavaScript("window.scrollTo(0, 1000); 0")
            try? await Task.sleep(nanoseconds: 700_000_000)
            let y0 = await webY()
            await c.1()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let y1 = await webY()
            rep.add("WebKit \(c.0)", true, "moved \(y1 - y0) of 200")
        }
        web.removeFromSuperview()
        // Local monitor sees scrolls?
        let counter = LinesBox()
        let mon = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { e in
            counter.add("tag=\(e.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? -1)"); return e
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        ev(-3, phase: 0, tag: true)
        ev(-3, phase: 0, tag: false)
        if let e2 = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0) { e2.location = sp; e2.post(tap: .cghidEventTap) }
        try? await Task.sleep(nanoseconds: 400_000_000)
        if let mon { NSEvent.removeMonitor(mon) }
        rep.add("local monitor", !counter.all.isEmpty, counter.all.joined(separator: ","))
    }

    final class LinesBox: @unchecked Sendable {
        private let lock = NSLock(); private var lines: [String] = []
        func add(_ s: String) { lock.withLock { lines.append(s) } }
        func clear() { lock.withLock { lines.removeAll() } }
        var all: [String] { lock.withLock { lines } }
    }

    // MARK: live

    @MainActor static func liveChecks(_ rep: Report) async {
        func check(_ n: String, _ ok: Bool, _ d: @autoclosure () -> String = "") { rep.add(n, ok, d()) }
        guard !Guards.shared.screenIsLocked() else { check("live checks (screen unlocked)", false, "screen is locked; live checks skipped"); return }
        guard AXIsProcessTrusted() else { check("live checks (Accessibility)", false, "no Accessibility permission"); return }
        let savedCursor = ComputerDriver.currentCursor()
        let savedSpeed = ComputerDriver.actionSpeed
        ComputerDriver.actionSpeed = .balanced
        ComputerDriver.captureOwnWindows = true
        let rig = TestRig()
        defer {
            rig.window.orderOut(nil)
            rig.window.close()
            ComputerDriver.captureOwnWindows = false
            ComputerDriver.actionSpeed = savedSpeed
            Focus.intendedPID = nil
            FrameStream.shared.stop()
            AutoScroller.shared.stop("test end")
            if let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: savedCursor, mouseButton: .left) {
                e.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
                e.post(tap: .cghidEventTap)
            }
            Overlay.shared.hideGhost()
        }
        let driver = ComputerDriver()
        driver.beginSession()   // display under the cursor; the rig window is placed there
        let me = getpid()
        let front = await Focus.ensureFrontmost(pid: me)
        rig.window.makeKeyAndOrderFront(nil)
        check("test window frontmost (Focus.ensureFrontmost on self)", front && Focus.isFrontmost(me))
        guard front else { return }

        func run(_ tool: ToolProvider, _ name: String, _ input: JSON) async -> (ToolOutput?, String?) {
            await Task.detached {
                do { return (try await tool.run(name: name, input: input), nil) }
                catch let e as ToolError { return (nil, e.message) }
                catch { return (nil, "\(error)") }
            }.value
        }
        func shot(_ v: NSView, _ local: CGPoint? = nil) -> [Int] {
            let p = rig.global(v, local)
            let s = driver.globalToScreenshot(p) ?? .zero
            return [Int(s.x.rounded()), Int(s.y.rounded())]
        }
        func stillOurs() -> Bool { Focus.isFrontmost(me) && !Guards.shared.screenIsLocked() }

        // Frame stream (F5) + screenshot from it.
        var live = false
        for _ in 0..<40 where !live { try? await Task.sleep(nanoseconds: 50_000_000); live = FrameStream.shared.isLive(display: driver.sessionDisplayID, size: driver.screenshotSize) }
        rig.flash.layer?.backgroundColor = NSColor.systemPink.cgColor
        try? await Task.sleep(nanoseconds: 300_000_000)
        live = FrameStream.shared.isLive(display: driver.sessionDisplayID, size: driver.screenshotSize)
        check("frame stream live on the session display", live)
        let t0 = Mono.now
        let jpeg = try? await driver.captureScreenshot()
        let shotMs = Mono.ms(Mono.since(t0))
        let decoded = jpeg.flatMap { NSBitmapImageRep(data: $0) }
        check("screenshot (from stream) at session size", decoded?.pixelsWide == Int(driver.screenshotSize.width) && decoded?.pixelsHigh == Int(driver.screenshotSize.height),
              "\(shotMs) ms, \(decoded?.pixelsWide ?? 0)x\(decoded?.pixelsHigh ?? 0)")

        // Window capture (P5): frame matches the real window, mapping lands on the window.
        if let cap = try? await driver.captureWindow(pid: me, windowID: CGWindowID(rig.window.windowNumber), maxLongEdge: 1920) {
            let real = rig.quartzFrame(rig.window.frame)
            let off = max(abs(cap.frame.minX - real.minX), abs(cap.frame.minY - real.minY), abs(cap.frame.width - real.width), abs(cap.frame.height - real.height))
            check("window capture frame = window frame (global, top-left origin)", off < 1.5, "cap \(cap.frame) real \(real)")
            let scale = ComputerDriver.backingScale(driver.sessionDisplayID)
            check("window capture at native detail (\(Int(scale))x)", abs(cap.imageSize.width - real.width * scale) <= 2 || max(cap.imageSize.width, cap.imageSize.height) == 1920,
                  "\(cap.imageSize)")
            // A point at the text field's center in the window image maps back to it on screen.
            let fieldG = rig.global(rig.field)
            if let ip = cap.toImage(fieldG) {
                let back = cap.toGlobal(ip)
                check("window image point maps back through window origin", hypot(back.x - fieldG.x, back.y - fieldG.y) < 0.01)
            } else { check("window image point maps back through window origin", false) }
            let note = WindowShotTools.note(cap, driver: driver)
            check("window_screenshot note gives screenshot mapping", note.contains("covers screenshot region"), note)
        } else { check("window capture", false, "captureWindow failed") }

        // Settle (A4). (AX reads of this very process must not run on its main thread.)
        await Task.detached { AXActivity.shared.watch(me) }.value
        do {
            var p = Settle.begin(driver: driver, snapshot: false)
            var r = await Settle.until(p, snapshot: false)
            check("settle: still window settles fast", !r.timedOut && r.waitedMs < 400, "\(r.waitedMs) ms")

            // An app that keeps updating for 0.85 s after the action (changes every 100 ms, closer
            // together than the 150 ms quiet window), then stops.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            p = Settle.begin(driver: driver, snapshot: false)
            for i in 0..<9 {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50 + i * 100)) {
                    rig.flash.layer?.backgroundColor = [NSColor.systemBlue, NSColor.systemGreen, NSColor.systemOrange][i % 3].cgColor
                    rig.status.stringValue = "Changed \(i)"
                }
            }
            r = await Settle.until(p, snapshot: false)
            check("settle: waits while the UI keeps updating, then stops", !r.timedOut && r.waitedMs >= 850 && r.waitedMs < 1450, "\(r.waitedMs) ms")
            try? await Task.sleep(nanoseconds: 1_000_000_000)

            // Animation starting after the action: never settles → timeout 1.5 s.
            p = Settle.begin(driver: driver, snapshot: false)
            rig.animate(true)
            r = await Settle.until(p, snapshot: false)
            check("settle: times out at 1.5 s while the UI keeps changing", r.timedOut && r.waitedMs >= 1450 && r.waitedMs < 1800, "\(r.waitedMs) ms")
            // Same animation already running before the action: ignored.
            try? await Task.sleep(nanoseconds: 300_000_000)
            p = Settle.begin(driver: driver, snapshot: false)
            r = await Settle.until(p, snapshot: false)
            rig.animate(false)
            check("settle: ignores animation that was already running", !r.timedOut && r.waitedMs < 700, "\(r.waitedMs) ms, animated region \(String(describing: p.animated))")
            try? await Task.sleep(nanoseconds: 300_000_000)
        }

        // Clicks: effect reports (A5) and the intended-app bookkeeping (A1).
        Focus.intendedPID = nil
        guard stillOurs() else { check("live input", false, "test window lost focus; stopped before sending input"); return }
        var (o, e) = await run(driver, "left_click", ["coordinate": shot(rig.button)])
        check("click a button: effect reported", o?.text?.contains("Effect:") == true && !(o?.text?.contains("nothing changed") ?? true) && rig.clicks == 1,
              o?.text ?? e ?? "")
        check("click in a window sets the intended app (A1)", Focus.intendedPID == me,
              "owner at the button: \(String(describing: ComputerDriver.windowOwner(at: rig.global(rig.button, nil)))), me \(me), intended \(String(describing: Focus.intendedPID))")
        (o, e) = await run(driver, "left_click", ["coordinate": shot(rig.blank)])
        check("click on blank area: nothing changed", o?.text?.contains("nothing changed") == true, o?.text ?? e ?? "")
        let ct0 = Mono.now
        (o, e) = await run(driver, "left_click", ["coordinate": shot(rig.blank)])
        let clickMs = Mono.ms(Mono.since(ct0))
        check("click returns quickly (ghost not awaited, real settle)", clickMs < 500, "\(clickMs) ms")

        // Keystroke target check (A1).
        let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier
        if let finder {
            rig.window.makeFirstResponder(rig.field)
            rig.field.stringValue = ""
            Focus.intendedPID = finder
            (o, e) = await run(driver, "key", ["text": "a"])
            let refused = e?.contains("Keys would go to") == true
            let typedRefused = await run(driver, "type", ["text": "nope"])
            check("key/type refused when another app is the target", refused && typedRefused.1?.contains("Keys would go to") == true && rig.field.stringValue.isEmpty,
                  e ?? "")
        }
        Focus.intendedPID = me

        // Typing ladder (A6).
        guard stillOurs() else { check("live input", false, "test window lost focus; stopped before typing"); return }
        rig.window.makeFirstResponder(rig.field)
        rig.field.stringValue = ""
        (o, e) = await run(driver, "type", ["text": "Hello ladder 👋🏽"])
        check("type into NSTextField via AX insert, verified", rig.field.stringValue == "Hello ladder 👋🏽" && o?.text?.contains("accessibility") == true,
              "\"\(rig.field.stringValue)\" \(o?.text ?? e ?? "")")
        rig.window.makeFirstResponder(rig.textView)
        rig.textView.string = "start "
        rig.textView.setSelectedRange(NSRange(location: 6, length: 0))
        (o, e) = await run(driver, "type", ["text": "middle"])
        check("type into NSTextView at the caret (AX)", rig.textView.string == "start middle" && o?.text?.contains("accessibility") == true,
              "\"\(rig.textView.string)\" \(o?.text ?? e ?? "")")
        rig.window.makeFirstResponder(rig.secure)
        rig.secure.stringValue = ""
        (o, e) = await run(driver, "type", ["text": "s3cret-pass_w0rd!long"])
        check("type into secure field via unicode keystrokes", rig.secure.stringValue == "s3cret-pass_w0rd!long" && o?.text?.contains("keystrokes") == true,
              "\(rig.secure.stringValue.count) chars, \(o?.text ?? e ?? "")")
        let pbBefore = NSPasteboard.general.string(forType: .string)
        rig.window.makeFirstResponder(rig.textView)
        rig.textView.string = ""
        let long = String(repeating: "Long dictation goes here. ", count: 10)
        (o, e) = await run(driver, "type", ["text": long])
        try? await Task.sleep(nanoseconds: 600_000_000)
        let pbAfter = NSPasteboard.general.string(forType: .string)
        check("long text pasted, pasteboard restored", rig.textView.string == long && o?.text?.contains("paste") == true && pbAfter == pbBefore,
              "\(rig.textView.string.count)/\(long.count) chars, restored \(pbAfter == pbBefore), \(o?.text ?? e ?? "")")
        rig.window.makeFirstResponder(rig.field)
        (o, e) = await run(driver, "key", ["text": "Tab"])
        check("key Tab: focus change reported", o?.text?.contains("focus →") == true, o?.text ?? e ?? "")

        // Drawing (A8).
        guard stillOurs() else { check("live input", false, "test window lost focus; stopped before drawing"); return }
        rig.canvas.reset()
        let draw = DrawTools(driver: driver)
        let cc = rig.global(rig.canvas)
        let rPts: CGFloat = 90
        let rShot = rPts / driver.screenshotLengthToGlobal(1)
        (o, e) = await run(draw, "draw_path", ["center": shot(rig.canvas), "radius": Double(rShot), "duration": 1.0])
        let drags = rig.canvas.events.filter { $0.0 == "drag" }
        let radiusErr = drags.map { abs(hypot($0.1.x - cc.x, $0.1.y - cc.y) - rPts) }.max() ?? 999
        check("draw_path circle: one down, many drags on the circle, one up",
              rig.canvas.events.first?.0 == "down" && rig.canvas.events.last?.0 == "up" && drags.count >= 40 && radiusErr < 4,
              "\(drags.count) drags, max radius error \(String(format: "%.1f", radiusErr)) pt; \(o?.text ?? e ?? "")")
        rig.canvas.reset()
        let a = rig.global(rig.canvas, CGPoint(x: 30, y: 60)), b = rig.global(rig.canvas, CGPoint(x: 280, y: 300))
        let sa = driver.globalToScreenshot(a)!, sb = driver.globalToScreenshot(b)!
        (o, e) = await run(driver, "left_click_drag", ["start_coordinate": [Int(sa.x), Int(sa.y)], "coordinate": [Int(sb.x), Int(sb.y)]])
        let dd = rig.canvas.events.filter { $0.0 == "drag" }.map(\.1)
        let steps = zip(dd, dd.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        let total = hypot(b.x - a.x, b.y - a.y)
        let monotonic = zip(dd, dd.dropFirst()).allSatisfy { $1.x >= $0.x - 0.5 }
        check("left_click_drag is smooth (many small eased steps)", dd.count >= 20 && (steps.max() ?? 999) < total * 0.12 && monotonic
              && hypot((dd.last?.x ?? 0) - b.x, (dd.last?.y ?? 0) - b.y) < 2,
              "\(dd.count) drags, max step \(String(format: "%.1f", steps.max() ?? 0)) of \(Int(total)) pt")

        // Scrolling (A7).
        guard stillOurs() else { check("live input", false, "test window lost focus; stopped before scrolling"); return }
        rig.scrollTo(0)
        rig.scrollLog.removeAll()
        (o, e) = await run(driver, "scroll", ["coordinate": shot(rig.scroll), "scroll_direction": "down", "scroll_amount": 10])
        let ys = rig.scrollLog.map(\.1)
        let deltas = zip(ys, ys.dropFirst()).map { $1 - $0 }
        let span = Double(Mono.since(rig.scrollLog.first?.0 ?? Mono.now)) / 1e9 - Double(Mono.since(rig.scrollLog.last?.0 ?? Mono.now)) / 1e9
        let moved = (ys.last ?? 0) - (ys.first ?? 0)
        check("scroll 10: smooth glide (many small deltas) of ~1000 pt", abs(rig.scrollY - 1000) <= 60 && ys.count >= 30 && (deltas.max() ?? 999) <= 40 && span >= 0.4,
              "y=\(Int(rig.scrollY)), \(ys.count) updates, max step \(Int(deltas.max() ?? 0)), \(String(format: "%.2f", span)) s, moved \(Int(moved)); \(o?.text ?? e ?? "")")
        rig.scrollLog.removeAll()
        let y0 = rig.scrollY
        (o, e) = await run(driver, "scroll", ["coordinate": shot(rig.scroll), "scroll_direction": "down", "scroll_amount": 2])
        check("scroll 2 (flick with momentum tail) moves ~200 pt", abs(rig.scrollY - y0 - 200) <= 40, "moved \(Int(rig.scrollY - y0)); \(o?.text ?? e ?? "")")

        // Browsers get gesture-phased events: check WebKit scrolls them 1:1 too (no system fling).
        do {
            let web = WKWebView(frame: rig.canvas.frame)
            rig.window.contentView?.addSubview(web)
            web.loadHTMLString("<html><body style='margin:0'><div style='height:20000px;background:linear-gradient(red,blue)'></div></body></html>", baseURL: nil)
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            func webY() async -> Double { ((try? await web.evaluateJavaScript("window.scrollY")) as? NSNumber)?.doubleValue ?? -1 }
            ComputerDriver.scrollModeOverride = .gesture
            var res: [String] = []
            var ok = true
            for (amount, expect, tol) in [(10, 1000.0, 60.0), (2, 200.0, 50.0)] {
                _ = try? await web.evaluateJavaScript("window.scrollTo(0, 2000); 0")
                try? await Task.sleep(nanoseconds: 400_000_000)
                let y0 = await webY()
                (o, e) = await run(driver, "scroll", ["coordinate": shot(web), "scroll_direction": "down", "scroll_amount": amount])
                try? await Task.sleep(nanoseconds: 500_000_000)
                let moved = await webY() - y0
                res.append("\(amount): \(Int(moved))")
                if abs(moved - expect) > tol { ok = false }
            }
            ComputerDriver.scrollModeOverride = nil
            web.removeFromSuperview()
            check("browser-style (gesture) scroll in WebKit: 10 ≈ 1000, 2 ≈ 200", ok, res.joined(separator: ", "))
        }

        // Screen probe used by auto_scroll's end-of-page check for apps with no AX scroll bar.
        let region = rig.quartzFrame(rig.scroll.window!.convertToScreen(rig.scroll.convert(rig.scroll.bounds, to: nil))).insetBy(dx: 20, dy: 20)
        let t1 = await ScreenProbe.thumbnail(of: region)
        let t2 = await ScreenProbe.thumbnail(of: region)
        rig.scrollTo(rig.scrollY + 300)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let t3 = await ScreenProbe.thumbnail(of: region)
        if let t1, let t2, let t3 {
            check("screen probe: still = same, scrolled = different", ScreenProbe.difference(t1, t2) < 0.6 && ScreenProbe.difference(t2, t3) > 2,
                  "still \(String(format: "%.2f", ScreenProbe.difference(t1, t2))), scrolled \(String(format: "%.2f", ScreenProbe.difference(t2, t3)))")
        } else { check("screen probe", false, "thumbnail failed") }

        // auto_scroll: reaches the end of the page and stops; user input stops it.
        guard stillOurs() else { check("live input", false, "test window lost focus; stopped before auto_scroll"); return }
        rig.scrollTo(3000)
        let sp = rig.global(rig.scroll)
        AutoScroller.shared.start(at: sp, pxPerSecond: 1600, maxSeconds: 12)
        var waited = 0
        while AutoScroller.shared.isRunning && waited < 120 { try? await Task.sleep(nanoseconds: 100_000_000); waited += 1 }
        let atEnd = rig.scrollY >= rig.maxScrollY - 2
        check("auto_scroll stops at the end of the page", !AutoScroller.shared.isRunning && AutoScroller.shared.lastStopReason == "end of page" && atEnd,
              "\(AutoScroller.shared.lastStopReason) after \(Double(waited) / 10) s, y=\(Int(rig.scrollY))/\(Int(rig.maxScrollY))")
        rig.scrollTo(0)
        try? await Task.sleep(nanoseconds: 200_000_000)
        rig.scrollLog.removeAll()
        AutoScroller.shared.start(at: sp, pxPerSecond: 70, maxSeconds: 12)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let slowSpeed = rig.scrollY
        // A real (untagged) little scroll from "the user": a few events, like a finger on the trackpad.
        for _ in 0..<6 {
            if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0) {
                ev.location = sp
                ev.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        waited = 0
        while AutoScroller.shared.isRunning && waited < 20 { try? await Task.sleep(nanoseconds: 50_000_000); waited += 1 }
        check("auto_scroll slow = reading speed, user scroll stops it", !AutoScroller.shared.isRunning && AutoScroller.shared.lastStopReason == "user input"
              && slowSpeed > 30 && slowSpeed < 130,
              "\(AutoScroller.shared.lastStopReason) in \(waited * 50) ms; moved \(Int(slowSpeed)) pt in 1.5 s")
        let smoothSteps = zip(rig.scrollLog, rig.scrollLog.dropFirst()).map { $1.1 - $0.1 }
        check("auto_scroll moves in tiny steps", (smoothSteps.max() ?? 99) <= 6, "max step \(smoothSteps.max() ?? 0)")

        // wait_for (A4).
        let waiter = WaitTools(driver: driver)
        rig.status.stringValue = "Loading…"
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(700)) { rig.status.stringValue = "Ready now" }
        let wt0 = Mono.now
        (o, e) = await run(waiter, "wait_for", ["text": "ready now", "seconds": 5])
        let wms = Mono.ms(Mono.since(wt0))
        check("wait_for text appears", o?.text?.contains("Found") == true && wms >= 650 && wms < 1400, "\(wms) ms: \(o?.text ?? e ?? "")")
        (o, e) = await run(waiter, "wait_for", ["text": "Loading", "gone": true, "seconds": 2])
        check("wait_for gone", o?.text?.contains("Gone") == true, o?.text ?? e ?? "")
        (o, e) = await run(waiter, "wait_for", ["element": "button press me", "seconds": 2])
        check("wait_for element by role + label", o?.text?.contains("AXButton") == true, o?.text ?? e ?? "")
        (o, e) = await run(waiter, "wait_for", ["text": "never-going-to-appear", "seconds": 1])
        check("wait_for times out with an error", e?.contains("Timed out") == true, e ?? o?.text ?? "")
        (o, e) = await run(waiter, "wait_for", ["seconds": 0.3])
        check("wait_for seconds pauses", o?.text?.hasPrefix("Waited 0.3") == true, o?.text ?? e ?? "")

        // Pointing API (F1) for the brain.
        Overlay.shared.point(at: rig.global(rig.button), label: "This button", display: driver.sessionDisplayID, hold: 1)
        check("Overlay.point shows and holds", Overlay.shared.isPointing)
        Overlay.shared.hideGhost()   // must not cut the pointing short
        try? await Task.sleep(nanoseconds: 1_700_000_000)
        check("Overlay.point clears itself after the hold", !Overlay.shared.isPointing)
        Overlay.shared.circle(rect: CGRect(origin: rig.global(rig.field), size: CGSize(width: 80, height: 30)), label: "Type here", hold: 0.5)
        check("Overlay.circle shows", Overlay.shared.isPointing)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
    }
}

// MARK: - test window

@MainActor
private final class TestRig {
    let window: NSWindow
    let field = NSTextField(frame: NSRect(x: 20, y: 512, width: 300, height: 24))
    let secure = NSSecureTextField(frame: NSRect(x: 20, y: 482, width: 300, height: 24))
    let textView: NSTextView
    let button = NSButton(frame: NSRect(x: 20, y: 444, width: 120, height: 30))
    let status = NSTextField(labelWithString: "Idle")
    let flash = NSView(frame: NSRect(x: 360, y: 444, width: 320, height: 30))
    let blank = NSView(frame: NSRect(x: 160, y: 444, width: 40, height: 30))
    let canvas = Canvas(frame: NSRect(x: 20, y: 20, width: 320, height: 410))
    let scroll = NSScrollView(frame: NSRect(x: 360, y: 20, width: 320, height: 300))
    var clicks = 0
    var scrollLog: [(UInt64, CGFloat)] = []
    private var animTimer: Timer?

    init() {
        let size = NSSize(width: 700, height: 560)
        // Put the window on the display under the cursor (the driver's session display).
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(cursor, $0.frame, false) } ?? NSScreen.main!
        let vf = screen.visibleFrame
        window = NSWindow(contentRect: NSRect(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2, width: size.width, height: size.height),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "SpaceLaunch Driver Test"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.autorecalculatesKeyViewLoop = true
        let content = window.contentView!

        let tvScroll = NSScrollView(frame: NSRect(x: 360, y: 340, width: 320, height: 90))
        textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 90))
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        tvScroll.documentView = textView
        tvScroll.hasVerticalScroller = true

        button.title = "Press Me"
        button.bezelStyle = .rounded
        status.frame = NSRect(x: 210, y: 448, width: 140, height: 22)
        flash.wantsLayer = true
        flash.layer?.backgroundColor = NSColor.systemTeal.cgColor
        blank.wantsLayer = true

        let doc = Stripes(frame: NSRect(x: 0, y: 0, width: 300, height: 6000))
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.verticalScrollElasticity = .none
        scroll.contentView.postsBoundsChangedNotifications = true

        for v in [field, secure, button, status, flash, blank, canvas, scroll, tvScroll] as [NSView] { content.addSubview(v) }
        button.target = self
        button.action = #selector(pressed)
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { self.scrollLog.append((Mono.now, self.scrollY)) } }
        }
        // ⌘V needs an Edit ▸ Paste menu item (real apps have one; this accessory test app doesn't).
        if NSApp.mainMenu?.item(withTitle: "Edit") == nil {
            let menu = NSApp.mainMenu ?? NSMenu()
            if menu.items.isEmpty { menu.addItem(NSMenuItem()) }
            let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
            let edit = NSMenu(title: "Edit")
            edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            editItem.submenu = edit
            menu.addItem(editItem)
            NSApp.mainMenu = menu
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func pressed() { clicks += 1; status.stringValue = "Pressed \(clicks)" }

    var scrollY: CGFloat { scroll.contentView.bounds.origin.y }
    var maxScrollY: CGFloat { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height }
    func scrollTo(_ y: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), maxScrollY)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func animate(_ on: Bool) {
        animTimer?.invalidate()
        animTimer = nil
        guard on else { return }
        var i = 0
        animTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                i += 1
                self?.flash.layer?.backgroundColor = (i % 2 == 0 ? NSColor.systemRed : NSColor.systemYellow).cgColor
            }
        }
    }

    /// Cocoa screen rect -> Quartz global rect.
    func quartzFrame(_ r: NSRect) -> CGRect { Overlay.cocoaToQuartz(r, primaryHeight: Overlay.primaryHeight) }

    /// Global (Quartz) point of a view's center, or of a point in its own coordinates.
    func global(_ v: NSView, _ local: CGPoint? = nil) -> CGPoint {
        let p = local ?? CGPoint(x: v.bounds.midX, y: v.bounds.midY)
        let inWin = v.convert(p, to: nil)
        let scr = window.convertPoint(toScreen: inWin)
        return Overlay.cocoaToQuartz(scr, primaryHeight: Overlay.primaryHeight)
    }
}

/// Records the mouse events it receives, as global (Quartz) points.
private final class Canvas: NSView {
    var events: [(String, CGPoint)] = []
    func reset() { events.removeAll() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private func g(_ e: NSEvent) -> CGPoint {
        let s = window!.convertPoint(toScreen: e.locationInWindow)
        return Overlay.cocoaToQuartz(s, primaryHeight: NSScreen.screens.first?.frame.height ?? 0)
    }
    override func mouseDown(with e: NSEvent) { events.append(("down", g(e))) }
    override func mouseDragged(with e: NSEvent) { events.append(("drag", g(e))) }
    override func mouseUp(with e: NSEvent) { events.append(("up", g(e))) }
    override func draw(_ dirtyRect: NSRect) { NSColor(white: 0.96, alpha: 1).setFill(); dirtyRect.fill() }
}

/// Tall striped document so scrolling visibly moves pixels.
private final class Stripes: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let band: CGFloat = 37
        var y = (dirtyRect.minY / band).rounded(.down) * band
        while y < dirtyRect.maxY {
            let i = Int(y / band)
            (i % 2 == 0 ? NSColor(white: 0.85, alpha: 1) : NSColor(calibratedHue: CGFloat(i % 7) / 7, saturation: 0.5, brightness: 0.9, alpha: 1)).setFill()
            NSRect(x: 0, y: y, width: bounds.width, height: band).fill()
            ("Row \(i)" as NSString).draw(at: NSPoint(x: 8 + CGFloat(i % 5) * 30, y: y + 10), withAttributes: [.font: NSFont.systemFont(ofSize: 13)])
            y += band
        }
    }
}
