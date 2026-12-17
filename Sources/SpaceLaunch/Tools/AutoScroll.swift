import AppKit
import ApplicationServices

/// Continuous, reading-speed scrolling ("scroll slowly down the whole page") that runs in the
/// background after the agent's turn ends. Stops at the end of the page, when the user touches
/// the mouse or keyboard, on "stop", or when asked to stop / change speed.
final class AutoScroller: @unchecked Sendable {
    static let shared = AutoScroller()
    private let lock = NSLock()
    private var generation = 0
    private var _running = false
    private var _lastStop = ""
    /// Set by the event monitors when real (untagged) input arrives while scrolling.
    private var userInputAt: UInt64 = 0
    private var monitors: [Any] = []

    var isRunning: Bool { lock.withLock { _running } }
    /// Why the last run ended ("end of page", "user input", …), for logs and tests.
    var lastStopReason: String { lock.withLock { _lastStop } }

    func stop(_ why: String = "stopped") {
        let was = lock.withLock { () -> Bool in
            generation += 1
            let w = _running
            if w { _running = false; _lastStop = why }
            return w
        }
        if was {
            removeMonitors()
            LaunchLog.shared.event("autoscroll.stop", ["why": why])
        }
    }

    /// `pxPerSecond` > 0 scrolls down, < 0 up.
    func start(at point: CGPoint, pxPerSecond: Double, maxSeconds: Double) {
        let gen = lock.withLock { generation += 1; _running = true; userInputAt = 0; return generation }
        LaunchLog.shared.event("autoscroll.start", ["speed": pxPerSecond, "max": maxSeconds])
        installMonitors()
        let source = CGEventSource(stateID: .hidSystemState)
        let startedAt = Date()
        let region = Self.probeRegion(around: point)
        // Browsers/Electron want gesture phases; AppKit views take plain continuous pixel events 1:1.
        let gesture = ComputerDriver.scrollMode(at: point) == .gesture
        Thread.detachNewThread { [self] in
            Thread.current.qualityOfService = .userInteractive
            let hz = 60.0
            var carry = 0.0
            var lastProbe = Date(), lastPos: Double? = nil, stuck = 0
            var lastThumb: [UInt8]? = nil, sameThumbs = 0
            var axUsable = true
            func post(_ v: Int32, phase: Int64) {
                if !gesture && v == 0 { return }
                guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: v, wheel2: 0, wheel3: 0) else { return }
                e.location = point
                e.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
                e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                if gesture { e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase) }
                e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(v))
                e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(v))
                e.post(tap: .cghidEventTap)
            }
            post(0, phase: 1)
            var why = "time limit"
            let tickStart = Mono.now
            var tick: UInt64 = 0
            while true {
                if lock.withLock({ generation }) != gen { why = "replaced"; break }
                let elapsed = Date().timeIntervalSince(startedAt)
                if elapsed > maxSeconds { break }
                // The user took over (real mouse movement, clicks, scrolls, keys): hand it back.
                if lock.withLock({ userInputAt }) != 0 { why = "user input"; break }
                if Self.screenLocked() { why = "locked"; break }
                // Ease in over the first second.
                let speed = pxPerSecond * min(1, elapsed / 1.0)
                carry += speed / hz
                let step = carry.rounded(.towardZero)
                carry -= step
                // Wheel1 > 0 scrolls toward the top, so negate for "down".
                if step != 0 { post(Int32(-step), phase: 2) }
                // About once a second: has the page stopped moving? (end of page)
                if elapsed > 1.2, Date().timeIntervalSince(lastProbe) > 1.0 {
                    lastProbe = Date()
                    let pos = axUsable ? Self.scrollPosition(at: point) : nil
                    if let pos {
                        if pxPerSecond > 0 ? pos >= 0.999 : pos <= 0.001 { why = "end of page"; break }
                        if let lp = lastPos, abs(pos - lp) < 0.0005 { stuck += 1 } else { stuck = 0 }
                        if stuck >= 2 { why = "end of page"; break }
                        lastPos = pos
                    } else {
                        // No AX scroll bar (Chrome, Electron): watch the pixels instead.
                        axUsable = false
                        if let region, let thumb = ScreenProbe.thumbnailBlocking(of: region, side: 64, timeout: 0.5) {
                            if let prev = lastThumb, ScreenProbe.difference(prev, thumb) < 0.6 { sameThumbs += 1 } else { sameThumbs = 0 }
                            lastThumb = thumb
                            if sameThumbs >= 3 { why = "end of page"; break }
                        }
                    }
                }
                tick += 1
                let next = tickStart + tick * UInt64(1e9 / hz)
                let now = Mono.now
                if next > now { usleep(useconds_t((next - now) / 1000)) }
            }
            post(0, phase: 4)
            if gesture {
                // Empty momentum begin/end: no system fling after we stop.
                for m: Int64 in [1, 3] {
                    if let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0) {
                        e.location = point
                        e.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
                        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                        e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: m)
                        e.post(tap: .cghidEventTap)
                    }
                }
            }
            // Only the run that is still current updates the state (stop()/start() handle theirs).
            let mine = lock.withLock { () -> Bool in
                guard generation == gen else { return false }
                _running = false
                _lastStop = why
                return true
            }
            if mine { removeMonitors() }
            LaunchLog.shared.event("autoscroll.end", ["why": why, "seconds": Int(Date().timeIntervalSince(startedAt))])
        }
    }

    /// Simulate real user input (self-test hook; the monitors call it for untagged events).
    func noteUserInput() { lock.withLock { if _running { userInputAt = Mono.now } } }

    private func installMonitors() {
        DispatchQueue.main.async { [self] in
            guard monitors.isEmpty else { return }
            let types: NSEvent.EventTypeMask = [.scrollWheel, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .leftMouseDragged]
            let handler: (NSEvent) -> Void = { [weak self] e in
                if let cg = e.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == Guards.syntheticEventTag { return }
                if e.type == .mouseMoved, abs(e.deltaX) + abs(e.deltaY) < 2 { return }
                self?.noteUserInput()
            }
            if let m = NSEvent.addGlobalMonitorForEvents(matching: types, handler: handler) { monitors.append(m) }
            if let m = NSEvent.addLocalMonitorForEvents(matching: types, handler: { handler($0); return $0 }) { monitors.append(m) }
        }
    }

    private func removeMonitors() {
        DispatchQueue.main.async { [self] in
            for m in monitors { NSEvent.removeMonitor(m) }
            monitors.removeAll()
        }
    }

    /// The part of the window under `point` whose pixels show the page moving.
    static func probeRegion(around point: CGPoint) -> CGRect? {
        guard let o = ComputerDriver.windowOwner(at: point),
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let w = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == o.pid && ($0[kCGWindowLayer as String] as? Int) == o.layer
                    && (CGRect(dictionaryRepresentation: ($0[kCGWindowBounds as String] as? NSDictionary) ?? [:] as NSDictionary)?.contains(point) ?? false) }),
              let r = CGRect(dictionaryRepresentation: (w[kCGWindowBounds as String] as? NSDictionary) ?? [:] as NSDictionary) else { return nil }
        return CGRect(x: r.minX + r.width * 0.1, y: r.minY + r.height * 0.18, width: r.width * 0.8, height: r.height * 0.74)
    }

    /// True if the user moved the mouse, clicked, scrolled or typed in the last `seconds`
    /// (SpaceLaunch's own events go through the HID tap too, so only real-hardware state counts).
    static func userTouchedSince(seconds: Double) -> Bool {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .leftMouseDragged]
        return types.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < seconds }
    }

    static func screenLocked() -> Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Vertical scroll position 0…1 of the scroll area under `point`, via its scroll bar (nil if unknown).
    static func scrollPosition(at point: CGPoint) -> Double? {
        let sys = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &hit) == .success, var el = hit else { return nil }
        for _ in 0..<40 {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
            if (role as? String) == kAXScrollAreaRole {
                var bar: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXVerticalScrollBarAttribute as CFString, &bar) == .success, let bar {
                    var v: CFTypeRef?
                    if AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXValueAttribute as CFString, &v) == .success,
                       let n = v as? NSNumber { return n.doubleValue }
                }
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parent) == .success, let p = parent else { return nil }
            el = p as! AXUIElement
        }
        return nil
    }
}

final class AutoScrollTools: ToolProvider {
    private let driver: ComputerDriver
    init(driver: ComputerDriver) { self.driver = driver }

    let toolDefinitions: [JSON] = [
        customTool(
            name: "auto_scroll",
            description: "Scroll continuously and smoothly at reading speed, like someone slowly scrolling through a page. Keeps going in the background after you finish: until the end of the page, the user touches the mouse/keyboard, says stop, or you call it again (speed \"stop\" or a new speed). Use for \"scroll slowly\", \"scroll through the page\", \"keep scrolling\". Don't wait for it or check on it; finish your turn right after starting it.",
            properties: [
                "direction": ["type": "string", "enum": ["down", "up"]] as JSON,
                "speed": ["type": "string", "enum": ["very_slow", "slow", "medium", "fast", "stop"],
                          "description": "very_slow ≈ 35 px/s, slow ≈ 70 (reading), medium ≈ 160, fast ≈ 400. Default slow."] as JSON,
                "coordinate": ["type": "array", "items": ["type": "integer"] as JSON,
                               "description": "[x, y] in screenshot pixels over the content to scroll. Default: middle of the frontmost window."] as JSON,
                "max_seconds": ["type": "integer", "description": "Safety limit, default 600."] as JSON,
            ],
            required: []),
    ]

    func handles(name: String, toolset: String?) -> Bool { toolset == nil && name == "auto_scroll" }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        let speed = input.string("speed") ?? "slow"
        if speed == "stop" { AutoScroller.shared.stop("asked"); return .ok("Stopped scrolling.") }
        try Guards.shared.checkBeforeInput()
        let px: Double = ["very_slow": 35, "slow": 70, "medium": 160, "fast": 400][speed] ?? 70
        let dir = (input.string("direction") ?? "down") == "up" ? -1.0 : 1.0
        let point: CGPoint
        if let c = input.point("coordinate") {
            point = try driver.screenshotToGlobal(c)
        } else {
            point = await MainActor.run { Self.frontWindowCenter() } ?? ComputerDriver.currentCursor()
        }
        // Scroll events go to the window under the pointer: put it there (tagged, not a takeover).
        if let move = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
            move.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        let maxS = Double(input.int("max_seconds") ?? 600)
        AutoScroller.shared.start(at: point, pxPerSecond: px * dir, maxSeconds: maxS)
        return .ok("Scrolling \(dir > 0 ? "down" : "up") \(speed.replacingOccurrences(of: "_", with: " ")) in the background; it stops at the end of the page or when the user takes over. Finish now.")
    }

    @MainActor static func frontWindowCenter() -> CGPoint? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let win = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }),
              let b = win[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b) else { return nil }
        return CGPoint(x: r.midX, y: r.midY + 40)
    }
}
