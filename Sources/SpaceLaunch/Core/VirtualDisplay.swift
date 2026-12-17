import AppKit
import ApplicationServices
import ObjectiveC
import ScreenCaptureKit

/// A hidden virtual display (private CoreGraphics `CGVirtualDisplay`, looked up at runtime) where
/// SpaceLaunch can park an app's window and work on it — captured with ScreenCaptureKit, driven
/// with background_click / background_key / AX — while the user keeps their own screens.
/// The display disappears when it's released or the process exits; `stop()` also moves parked
/// windows back first, and runs automatically on quit.
final class VirtualDisplay: @unchecked Sendable {
    static let shared = VirtualDisplay()

    private let lock = NSLock()
    private var display: AnyObject?
    private var _displayID: CGDirectDisplayID = 0
    private var quitObserver: Any?
    var displayID: CGDirectDisplayID { lock.withLock { _displayID } }

    struct Parked { let pid: pid_t; let window: AXUIElement; let original: CGRect; let title: String }
    private var _parked: [Parked] = []
    var parked: [Parked] { lock.withLock { _parked } }

    /// Thread-safe read of the current display id (0 = none) for the desktop map.
    nonisolated(unsafe) private(set) static var currentIDStorage: CGDirectDisplayID = 0
    nonisolated static var currentDisplayID: CGDirectDisplayID { currentIDStorage }

    var isRunning: Bool { lock.withLock { display != nil && _displayID != 0 } }
    var bounds: CGRect { isRunning ? CGDisplayBounds(displayID) : .null }

    static var apiAvailable: Bool {
        ["CGVirtualDisplayDescriptor", "CGVirtualDisplay", "CGVirtualDisplaySettings", "CGVirtualDisplayMode"]
            .allSatisfy { NSClassFromString($0) != nil }
    }

    // MARK: lifecycle

    /// Creates the display (idempotent). Size in points, 1x, so a capture is 1 px = 1 pt.
    @MainActor @discardableResult
    func start(width: Int = 1600, height: Int = 1000) throws -> CGDirectDisplayID {
        if isRunning { return displayID }
        // While the screen is locked the window server defers display removal (verified: displays
        // created while locked stayed online after release and even after the process exited).
        if Guards.shared.screenIsLocked() { throw ToolError("The screen is locked; not creating a virtual display.") }
        guard Self.apiAvailable,
              let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass: AnyClass = NSClassFromString("CGVirtualDisplayMode"),
              let displayClass: AnyClass = NSClassFromString("CGVirtualDisplay") else {
            throw ToolError("CGVirtualDisplay isn't available on this macOS.")
        }
        let desc = descClass.init()
        desc.setValue("SpaceLaunch Workspace", forKey: "name")
        desc.setValue(NSNumber(value: UInt32(width)), forKey: "maxPixelsWide")
        desc.setValue(NSNumber(value: UInt32(height)), forKey: "maxPixelsHigh")
        // ~110 ppi so macOS doesn't pick a scaled default.
        desc.setValue(NSValue(size: NSSize(width: Double(width) * 25.4 / 110, height: Double(height) * 25.4 / 110)), forKey: "sizeInMillimeters")
        let serial = UInt32.random(in: 0x1000...0xFFFF)
        desc.setValue(NSNumber(value: serial), forKey: "serialNum")
        desc.setValue(NSNumber(value: UInt32(0x5350)), forKey: "vendorID")      // "SP"
        desc.setValue(NSNumber(value: UInt32(0x4C43)), forKey: "productID")     // "LC"
        let handler: @convention(block) (AnyObject?, AnyObject?) -> Void = { _, _ in
            DispatchQueue.main.async { VirtualDisplay.shared.displayTerminated() }
        }
        desc.setValue(handler, forKey: "terminationHandler")
        let setQ = NSSelectorFromString("setDispatchQueue:")
        if desc.responds(to: setQ) {
            typealias SetQueue = @convention(c) (AnyObject, Selector, DispatchQueue) -> Void
            unsafeBitCast(desc.method(for: setQ), to: SetQueue.self)(desc, setQ, DispatchQueue.main)
        }

        guard let disp = Self.allocInit(displayClass, "initWithDescriptor:", { imp, obj, sel in
            typealias F = @convention(c) (Unmanaged<AnyObject>, Selector, AnyObject) -> Unmanaged<AnyObject>?
            return unsafeBitCast(imp, to: F.self)(obj, sel, desc)
        }) else { throw ToolError("macOS refused to create a virtual display.") }

        guard let mode = Self.allocInit(modeClass, "initWithWidth:height:refreshRate:", { imp, obj, sel in
            typealias F = @convention(c) (Unmanaged<AnyObject>, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?
            return unsafeBitCast(imp, to: F.self)(obj, sel, UInt32(width), UInt32(height), 60)
        }) else { throw ToolError("Couldn't create a display mode.") }
        let settings = settingsClass.init()
        settings.setValue(NSNumber(value: UInt32(0)), forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")
        let applySel = NSSelectorFromString("applySettings:")
        typealias Apply = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        guard let applyIMP = class_getMethodImplementation(displayClass, applySel),
              unsafeBitCast(applyIMP, to: Apply.self)(disp, applySel, settings) else {
            throw ToolError("The virtual display rejected its settings.")
        }
        let id = (disp.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0
        guard id != 0 else { throw ToolError("The virtual display has no display id.") }
        lock.withLock { display = disp; _displayID = id }
        Self.currentIDStorage = id
        if quitObserver == nil {
            quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
                if Thread.isMainThread { MainActor.assumeIsolated { _ = VirtualDisplay.shared.stop() } }
            }
        }
        LaunchLog.shared.event("vdisplay.start", ["id": Int(id), "w": width, "h": height])
        return id
    }

    /// Waits until the window server lists the display (≤ 3 s), then tucks it below-right of the
    /// other displays so the user's pointer rarely wanders onto it.
    func waitOnline(timeout: Double = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Self.onlineDisplays().contains(displayID), !CGDisplayBounds(displayID).isEmpty { tuck(); return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    private func tuck() {
        let others = Self.onlineDisplays().filter { $0 != displayID }.map { CGDisplayBounds($0) }
        guard let union = others.reduce(nil, { ($0 as CGRect?)?.union($1) ?? $1 }) else { return }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return }
        CGConfigureDisplayOrigin(cfg, displayID, Int32(union.maxX), Int32(union.maxY))
        if CGCompleteDisplayConfiguration(cfg, .forSession) != .success { CGCancelDisplayConfiguration(cfg) }
    }

    /// Moves parked windows back, then removes the display. Safe to call any time.
    @MainActor @discardableResult
    func stop() -> String {
        var notes: [String] = []
        let restored = moveAllBack()
        if restored > 0 { notes.append("moved \(restored) window\(restored == 1 ? "" : "s") back") }
        let (had, id): (Bool, CGDirectDisplayID) = lock.withLock {
            let r = (display != nil, _displayID)
            display = nil   // releasing the CGVirtualDisplay removes it
            _displayID = 0
            return r
        }
        if had {
            notes.append("removed display \(id)")
            LaunchLog.shared.event("vdisplay.stop", ["id": Int(id)])
        }
        Self.currentIDStorage = 0
        return notes.isEmpty ? "No virtual display was running." : notes.joined(separator: "; ").capitalizedFirst + "."
    }

    private func displayTerminated() {
        lock.withLock { display = nil; _displayID = 0; _parked.removeAll() }
        Self.currentIDStorage = 0
    }

    static func onlineDisplays() -> [CGDirectDisplayID] {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }

    /// alloc + a custom init through the runtime (init consumes the allocated object, returns +1).
    private static func allocInit(_ cls: AnyClass, _ initName: String,
                                  _ call: (OpaquePointer, Unmanaged<AnyObject>, Selector) -> Unmanaged<AnyObject>?) -> AnyObject? {
        let allocSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString(initName)
        guard let am = class_getClassMethod(cls, allocSel), let initIMP = class_getMethodImplementation(cls, initSel) else { return nil }
        typealias Alloc = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>
        let raw = unsafeBitCast(method_getImplementation(am), to: Alloc.self)(cls, allocSel)
        return call(initIMP, raw, initSel)?.takeRetainedValue()
    }

    // MARK: windows

    /// Moves `window` of `pid` onto the virtual display (records where it was).
    func park(pid: pid_t, window: AXUIElement) throws -> CGRect {
        guard isRunning else { throw ToolError("No virtual display; start it first.") }
        let vb = bounds
        guard let orig = Focus.frame(window) else { throw ToolError("Can't read that window's frame.") }
        let title = (DesktopMap.attr(window, kAXTitleAttribute) as? String) ?? ""
        lock.withLock {
            if !_parked.contains(where: { CFEqual($0.window, window) }) {
                _parked.append(Parked(pid: pid, window: window, original: orig, title: title))
            }
        }
        AXSafe.set(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        let size = CGSize(width: min(orig.width, vb.width - 40), height: min(orig.height, vb.height - 40))
        Self.setFrame(window, CGRect(origin: CGPoint(x: vb.minX + 20, y: vb.minY + 20), size: size))
        return Focus.frame(window) ?? .null
    }

    @discardableResult
    func moveBack(pid: pid_t?) -> Int {
        let todo: [Parked] = lock.withLock {
            let t = _parked.filter { pid == nil || $0.pid == pid }
            _parked.removeAll { pid == nil || $0.pid == pid }
            return t
        }
        for p in todo { Self.setFrame(p.window, p.original) }
        return todo.count
    }

    private func moveAllBack() -> Int { moveBack(pid: nil) }

    static func setFrame(_ w: AXUIElement, _ r: CGRect) {
        var pos = r.origin, size = r.size
        if let p = AXValueCreate(.cgPoint, &pos) { AXSafe.set(w, kAXPositionAttribute as CFString, p) }
        if let s = AXValueCreate(.cgSize, &size) { AXSafe.set(w, kAXSizeAttribute as CFString, s) }
        // Some apps clamp the first move to the old display; a second position set sticks.
        if let p = AXValueCreate(.cgPoint, &pos) { AXSafe.set(w, kAXPositionAttribute as CFString, p) }
    }

    func isOnVirtual(_ window: AXUIElement) -> Bool {
        guard isRunning, let f = Focus.frame(window) else { return false }
        return bounds.contains(CGPoint(x: f.midX, y: f.midY))
    }
}

/// Window capture with ScreenCaptureKit, for any window (parked, covered, on another display).
enum VDCapture {
    /// The CGWindowID for an AX window: private _AXUIElementGetWindow, else match by pid + frame.
    static func windowID(pid: pid_t, window: AXUIElement) -> CGWindowID? {
        if let id = BackgroundInput.windowID(of: window) { return id }
        guard let f = Focus.frame(window),
              let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if abs((b["X"] ?? 0) - f.minX) < 2, abs((b["Y"] ?? 0) - f.minY) < 2, abs((b["Width"] ?? 0) - f.width) < 2 {
                return w[kCGWindowNumber as String] as? CGWindowID
            }
        }
        return nil
    }

    /// Captures one window at 1 px per point (downscaled to ≤ maxEdge). Returns (image, scale px/pt).
    static func capture(windowID: CGWindowID, maxEdge: CGFloat = 1568) async throws -> (CGImage, CGFloat) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let w = content.windows.first(where: { $0.windowID == windowID }) else {
            throw ToolError("ScreenCaptureKit can't see that window (minimized, or Screen Recording not granted).")
        }
        let f = w.frame
        let scale = min(1, maxEdge / max(f.width, f.height, 1))
        let cfg = SCStreamConfiguration()
        cfg.width = max(1, Int(f.width * scale))
        cfg.height = max(1, Int(f.height * scale))
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        return (img, scale)
    }
}

/// virtual_display / move_window_to_virtual / capture_window.
final class VirtualDisplayTools: ToolProvider {
    init() {}

    let toolDefinitions: [JSON] = [
        customTool(
            name: "virtual_display",
            description: "A hidden extra display only SpaceLaunch uses, to work in an app without covering the user's screens. start creates it, stop moves parked windows back and removes it, status reports it. Windows there are driven with background_click / background_key / background_type / ax tools and seen with capture_window.",
            properties: [
                "action": ["type": "string", "enum": ["start", "stop", "status"]] as JSON,
            ],
            required: ["action"]),
        customTool(
            name: "move_window_to_virtual",
            description: "Move an app's window onto the hidden virtual display (starting it if needed) and return a capture of it, so you can work there in the background while the user keeps their screen. back=true returns the app's parked windows to where they were.",
            properties: [
                "app": ["type": "string"] as JSON,
                "title": ["type": "string", "description": "Part of the window title (default: main window)."] as JSON,
                "back": ["type": "boolean"] as JSON,
            ],
            required: ["app"]),
        customTool(
            name: "capture_window",
            description: "Capture one app window as an image, even if it's covered, in the background or on the virtual display. The image is 1 pixel per window point (unless the note gives a scale), so its x,y work directly as background_click coordinates.",
            properties: [
                "app": ["type": "string"] as JSON,
                "title": ["type": "string", "description": "Part of the window title (default: main window)."] as JSON,
            ],
            required: ["app"]),
    ]

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && ["virtual_display", "move_window_to_virtual", "capture_window"].contains(name)
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        switch name {
        case "virtual_display":
            switch input.string("action") ?? "status" {
            case "start":
                let id = try await MainActor.run { try VirtualDisplay.shared.start() }
                let online = await VirtualDisplay.shared.waitOnline()
                let b = await MainActor.run { VirtualDisplay.shared.bounds }
                return online ? .ok("Virtual display \(id) is up: \(Int(b.width))x\(Int(b.height)) at (\(Int(b.minX)),\(Int(b.minY))) in screen points (top-left origin). Park windows with move_window_to_virtual.")
                    : .error("Created virtual display \(id) but the window server hasn't brought it online.")
            case "stop":
                return .ok(await MainActor.run { VirtualDisplay.shared.stop() })
            default:
                let (running, b, parked) = await MainActor.run {
                    (VirtualDisplay.shared.isRunning, VirtualDisplay.shared.bounds, VirtualDisplay.shared.parked.map { "\(NSRunningApplication(processIdentifier: $0.pid)?.localizedName ?? "?") \"\($0.title)\"" })
                }
                return .ok(running ? "Virtual display at (\(Int(b.minX)),\(Int(b.minY))) \(Int(b.width))x\(Int(b.height)); parked: \(parked.isEmpty ? "none" : parked.joined(separator: ", "))."
                           : "No virtual display running.")
            }
        case "move_window_to_virtual":
            guard let q = input.string("app"), let app = FocusTools.runningApp(q) else { throw ToolError("\(input.string("app") ?? "That app") isn't running.") }
            let pid = app.processIdentifier
            if input.bool("back") == true {
                let n = await MainActor.run { VirtualDisplay.shared.moveBack(pid: pid) }
                return .ok(n == 0 ? "No parked windows of \(app.localizedName ?? q)." : "Moved \(n) window\(n == 1 ? "" : "s") of \(app.localizedName ?? q) back.")
            }
            try Guards.shared.checkBeforeInput()
            guard let win = BackgroundInput.window(pid: pid, title: input.string("title")) else {
                throw ToolError("\(app.localizedName ?? q) has no window\(input.string("title").map { " titled like \"\($0)\"" } ?? "").")
            }
            _ = try await MainActor.run { try VirtualDisplay.shared.start() }
            guard await VirtualDisplay.shared.waitOnline() else { throw ToolError("The virtual display didn't come online.") }
            let frame = try await MainActor.run { try VirtualDisplay.shared.park(pid: pid, window: win) }
            let on = await MainActor.run { VirtualDisplay.shared.isOnVirtual(win) }
            guard on else {
                await MainActor.run { _ = VirtualDisplay.shared.moveBack(pid: pid) }
                throw ToolError("\(app.localizedName ?? q) refused to move its window (it stayed at \(Int(frame.minX)),\(Int(frame.minY))).")
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
            let note = "\(app.localizedName ?? q)'s window is on the virtual display (\(Int(frame.width))x\(Int(frame.height)) pt). Work on it with background_click (x,y in this image) / background_key / background_type; capture_window to look again; move_window_to_virtual back=true when done."
            guard let wid = VDCapture.windowID(pid: pid, window: win),
                  let (img, scale) = try? await VDCapture.capture(windowID: wid), let jpeg = FileTools.jpeg(img) else {
                return .ok(note + " (Capture failed; check Screen Recording.)")
            }
            return .image(jpeg, note: note + (scale < 1 ? " Image scale \(String(format: "%.2f", scale)) px per point." : ""))
        case "capture_window":
            guard let q = input.string("app"), let app = FocusTools.runningApp(q) else { throw ToolError("\(input.string("app") ?? "That app") isn't running.") }
            guard let win = BackgroundInput.window(pid: app.processIdentifier, title: input.string("title")),
                  let wid = VDCapture.windowID(pid: app.processIdentifier, window: win) else {
                throw ToolError("\(app.localizedName ?? q) has no capturable window.")
            }
            let (img, scale) = try await VDCapture.capture(windowID: wid)
            guard let jpeg = FileTools.jpeg(img) else { throw ToolError("Couldn't encode the capture.") }
            let title = (DesktopMap.attr(win, kAXTitleAttribute) as? String) ?? ""
            return .image(jpeg, note: "\(app.localizedName ?? q) \"\(title)\" (\(img.width)x\(img.height))" + (scale < 1 ? ", scale \(String(format: "%.2f", scale)) px per point: divide by it for background_click." : ", 1 px = 1 pt."))
        default:
            throw ToolError("Unknown tool \(name)")
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
