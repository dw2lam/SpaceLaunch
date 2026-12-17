import AppKit
import ApplicationServices

/// Records accessibility notifications from the apps SpaceLaunch acts on (focus, value, window,
/// layout, page-load...), on its own run-loop thread. Settle detection asks "did anything happen
/// since t?" instead of sleeping blindly.
final class AXActivity: @unchecked Sendable {
    static let shared = AXActivity()

    static let notifications: [String] = [
        kAXFocusedUIElementChangedNotification, kAXValueChangedNotification, kAXWindowCreatedNotification,
        kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXTitleChangedNotification,
        kAXSelectedTextChangedNotification, kAXSelectedChildrenChangedNotification, kAXMenuOpenedNotification,
        kAXMenuClosedNotification, kAXSheetCreatedNotification, kAXUIElementDestroyedNotification,
        kAXWindowMovedNotification, kAXWindowResizedNotification, kAXRowCountChangedNotification,
        "AXLayoutChanged", "AXLoadComplete", "AXExpandedChanged",
    ]

    struct Event { let t: UInt64; let pid: pid_t; let name: String }

    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var observers: [pid_t: (obs: AXObserver, used: UInt64)] = [:]
    private var events: [Event] = []

    private init() {
        let ready = DispatchSemaphore(value: 0)
        let t = Thread { [weak self] in
            self?.lock.withLock { self?.runLoop = CFRunLoopGetCurrent() }
            // A far-future timer keeps the run loop alive while there are no observers yet
            // (a run loop with no sources returns at once and would spin).
            let keepAlive = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 1e9, 1e9, 0, 0) { _ in }
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), keepAlive, .defaultMode)
            ready.signal()
            while true { CFRunLoopRunInMode(.defaultMode, 3600, false) }
        }
        t.name = "SpaceLaunch.AXActivity"
        t.qualityOfService = .userInteractive
        t.start()
        ready.wait()
    }

    /// Start observing `pid` (no-op if already observed). Cheap after the first call per app.
    func watch(_ pid: pid_t) {
        guard pid > 0, AXIsProcessTrusted() else { return }
        let existing = lock.withLock { () -> Bool in
            if observers[pid] != nil { observers[pid]!.used = Mono.now; return true }
            return false
        }
        if existing { return }
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, _, name, refcon in
            guard let refcon else { return }
            let pid = pid_t(Int(bitPattern: refcon))
            AXActivity.shared.record(pid: pid, name: name as String)
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let obs else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        let refcon = UnsafeMutableRawPointer(bitPattern: Int(pid))
        for n in Self.notifications {
            _ = AXObserverAddNotification(obs, app, n as CFString, refcon)
        }
        let src = AXObserverGetRunLoopSource(obs)
        var evicted: [AXObserver] = []
        let rl: CFRunLoop? = lock.withLock {
            observers[pid] = (obs, Mono.now)
            // Keep at most 8 apps; drop the least recently used and dead ones.
            for (p, _) in observers where NSRunningApplication(processIdentifier: p) == nil {
                if let o = observers.removeValue(forKey: p) { evicted.append(o.obs) }
            }
            while observers.count > 8, let oldest = observers.min(by: { $0.value.used < $1.value.used }) {
                observers.removeValue(forKey: oldest.key); evicted.append(oldest.value.obs)
            }
            return runLoop
        }
        if let rl {
            CFRunLoopAddSource(rl, src, .defaultMode)
            for o in evicted { CFRunLoopRemoveSource(rl, AXObserverGetRunLoopSource(o), .defaultMode) }
            CFRunLoopWakeUp(rl)
        }
    }

    func record(pid: pid_t, name: String) {
        let now = Mono.now
        lock.withLock {
            events.append(Event(t: now, pid: pid, name: name))
            if events.count > 400 { events.removeFirst(events.count - 400) }
        }
    }

    func events(from: UInt64, to: UInt64 = .max) -> [Event] {
        lock.withLock { events.filter { $0.t > from && $0.t <= to } }
    }
}

/// What the user would notice about the frontmost app: which app/window, what has focus, and
/// the focused element's value. Compared before/after an action for the effect report (A5).
struct UISnapshot: Equatable {
    var pid: pid_t = 0
    var app = ""
    var windowTitle: String?
    var windowCount = 0
    var focusedRole: String?
    var focusedLabel: String?
    /// Prefix of the focused element's value (nil if none or unreadable).
    var focusedValue: String?
    var focusedValueLength = 0
    var focusedElement: AXUIElement?

    static func == (a: UISnapshot, b: UISnapshot) -> Bool {
        a.pid == b.pid && a.windowTitle == b.windowTitle && a.windowCount == b.windowCount && a.focusedRole == b.focusedRole
            && a.focusedLabel == b.focusedLabel && a.focusedValue == b.focusedValue && a.focusedValueLength == b.focusedValueLength
    }

    var focusDescription: String {
        var s = focusedRole ?? "nothing"
        if let l = focusedLabel, !l.isEmpty { s += " \"\(l.prefix(40))\"" }
        return s
    }

    /// Reads the frontmost app's state over AX (each read times out after 0.25 s).
    static func capture() -> UISnapshot {
        var s = UISnapshot()
        guard let front = NSWorkspace.shared.frontmostApplication else { return s }
        s.pid = front.processIdentifier
        s.app = front.localizedName ?? "app"
        guard AXIsProcessTrusted() else { return s }
        let app = AXUIElementCreateApplication(s.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        if let w: AXUIElement = AXRead.element(app, kAXFocusedWindowAttribute) {
            s.windowTitle = AXRead.string(w, kAXTitleAttribute)
        }
        s.windowCount = AXRead.count(app, kAXWindowsAttribute)
        if let f: AXUIElement = AXRead.element(app, kAXFocusedUIElementAttribute) {
            s.focusedElement = f
            let role = AXRead.string(f, kAXRoleAttribute)
            let sub = AXRead.string(f, kAXSubroleAttribute)
            s.focusedRole = role
            s.focusedLabel = AXRead.label(f)
            if role != "AXSecureTextField" && sub != "AXSecureTextField" {
                let n = AXRead.int(f, kAXNumberOfCharactersAttribute)
                if let n, n > 20_000 {
                    s.focusedValueLength = n
                } else if let v = AXRead.string(f, kAXValueAttribute) {
                    s.focusedValue = String(v.prefix(4000))
                    s.focusedValueLength = v.utf16.count
                } else if let num: NSNumber = AXRead.value(f, kAXValueAttribute) {
                    s.focusedValue = num.stringValue
                }
            }
        }
        return s
    }
}

/// Small AX read helpers (nil on any failure).
enum AXRead {
    static func value<T>(_ el: AXUIElement, _ attr: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }
    static func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func string(_ el: AXUIElement, _ attr: String) -> String? { value(el, attr) as String? }
    static func int(_ el: AXUIElement, _ attr: String) -> Int? { (value(el, attr) as NSNumber?)?.intValue }
    static func count(_ el: AXUIElement, _ attr: String) -> Int {
        var n: CFIndex = 0
        return AXUIElementGetAttributeValueCount(el, attr as CFString, &n) == .success ? n : 0
    }
    static func label(_ el: AXUIElement) -> String? {
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute, "AXIdentifier"] {
            if let s = string(el, a)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        }
        return nil
    }
    static func range(_ el: AXUIElement, _ attr: String) -> CFRange? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        return AXValueGetValue(v as! AXValue, .cfRange, &r) ? r : nil
    }
    static func frame(_ el: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &s) == .success,
              let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }
    static func isSettable(_ el: AXUIElement, _ attr: String) -> Bool {
        var b: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(el, attr as CFString, &b) == .success && b.boolValue
    }
    /// True if `el` sits inside web content (Chrome/Safari/Electron pages).
    static func isInWebArea(_ el: AXUIElement) -> Bool {
        var cur: AXUIElement? = el
        for _ in 0..<40 {
            guard let c = cur else { return false }
            if string(c, kAXRoleAttribute) == "AXWebArea" { return true }
            cur = element(c, kAXParentAttribute)
        }
        return false
    }
}

/// "Wait until the UI has settled" (A4): replaces fixed sleeps after actions. An action is
/// settled when neither the app (AX notifications) nor the screen (FrameStream changes) has
/// moved for `quiet`, with a timeout (1.5 s, 3 s after a navigation). Background animation that
/// was already going before the action (a playing video, a spinner, a ticking clock) is ignored.
enum Settle {
    struct Probe {
        let start: UInt64
        let before: UISnapshot
        let frameLive: Bool
        /// Where the screen was already animating just before the action.
        let animated: FrameStream.Mask?
        /// AX notification names that were already firing repeatedly before the action.
        let noisy: Set<String>
        let browser: Bool
    }

    struct Result {
        let waitedMs: Int
        let timedOut: Bool
        let axEvents: [String]
        /// nil when the frame stream wasn't running (screen not checked).
        let screenChanged: Bool?
        let after: UISnapshot
    }

    static let browserBundles: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.apple.Safari", "company.thebrowser.Browser",
        "com.microsoft.edgemac", "org.mozilla.firefox", "com.brave.Browser", "org.chromium.Chromium",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "app.zen-browser.zen",
    ]

    /// Call right before posting an action's events.
    static func begin(driver: ComputerDriver?, snapshot: Bool = true) -> Probe {
        let start = Mono.now
        let front = NSWorkspace.shared.frontmostApplication
        if let pid = front?.processIdentifier { AXActivity.shared.watch(pid) }
        var live = false
        var animated: FrameStream.Mask?
        if let driver {
            driver.startFrameStream()
            live = FrameStream.shared.isRunning
            if live { animated = FrameStream.shared.animatedMask(from: start &- 700_000_000, to: start) }
        }
        let pre = AXActivity.shared.events(from: start &- 700_000_000, to: start)
        var counts: [String: Int] = [:]
        for e in pre { counts[e.name, default: 0] += 1 }
        let noisy = Set(counts.filter { $0.value >= 3 }.map(\.key))
        return Probe(start: start, before: snapshot ? UISnapshot.capture() : UISnapshot(), frameLive: live,
                     animated: animated, noisy: noisy, browser: browserBundles.contains(front?.bundleIdentifier ?? ""))
    }

    static var quietNs: UInt64 { UInt64(ComputerDriver.actionSpeed.quietMs) * 1_000_000 }

    /// Waits until the UI is quiet. `navigation` allows 3 s instead of 1.5 s.
    static func until(_ p: Probe, navigation: Bool = false, timeout: Double? = nil, snapshot: Bool = true) async -> Result {
        let actionEnd = Mono.now
        let limit = UInt64((timeout ?? (navigation ? 3.0 : 1.5)) * 1e9)
        let quiet = quietNs
        var lastFront = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        var lastSignal = actionEnd
        var timedOut = false
        let ignoring = p.animated
        while true {
            if Guards.shared.isStopped || Task.isCancelled { break }
            let now = Mono.now
            // App switched (e.g. the click activated another app): observe the new one too.
            if let fp = NSWorkspace.shared.frontmostApplication?.processIdentifier, fp != lastFront {
                lastFront = fp
                AXActivity.shared.watch(fp)
                lastSignal = max(lastSignal, now)
            }
            if let t = AXActivity.shared.events(from: p.start).filter({ !p.noisy.contains($0.name) }).last?.t { lastSignal = max(lastSignal, t) }
            if p.frameLive, let t = FrameStream.shared.significantChanges(since: p.start, ignoring: ignoring).last { lastSignal = max(lastSignal, t) }
            if now > lastSignal && now - lastSignal >= quiet { break }
            if now - actionEnd >= limit { timedOut = true; break }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        let axNames = AXActivity.shared.events(from: p.start).filter { !p.noisy.contains($0.name) }.map(\.name)
        var screen: Bool?
        if p.frameLive { screen = FrameStream.shared.significantChanges(since: p.start, ignoring: ignoring).count > 0 }
        return Result(waitedMs: Mono.ms(Mono.since(actionEnd)), timedOut: timedOut, axEvents: axNames,
                      screenChanged: screen, after: snapshot ? UISnapshot.capture() : UISnapshot())
    }

    /// One short line describing what the action changed (A5).
    static func effect(_ p: Probe, _ r: Result) -> String {
        let a = p.before, b = r.after
        var parts: [String] = []
        if a.pid != b.pid, b.pid != 0 {
            parts.append("frontmost app \(a.app.isEmpty ? "?" : a.app) → \(b.app)")
        } else if a.windowTitle != b.windowTitle {
            parts.append("window \"\((a.windowTitle ?? "").prefix(50))\" → \"\((b.windowTitle ?? "").prefix(50))\"")
        }
        if a.pid == b.pid, b.windowCount > a.windowCount { parts.append("a new window opened") }
        if a.pid == b.pid, b.windowCount < a.windowCount { parts.append("a window closed") }
        let sameElement: Bool = {
            guard let x = a.focusedElement, let y = b.focusedElement else { return a.focusedElement == nil && b.focusedElement == nil }
            return CFEqual(x, y)
        }()
        if !sameElement || a.focusedRole != b.focusedRole || a.focusedLabel != b.focusedLabel {
            if b.focusedRole != nil { parts.append("focus → \(b.focusDescription)") }
        } else if a.focusedValue != b.focusedValue || a.focusedValueLength != b.focusedValueLength {
            if let v = b.focusedValue, v.count <= 60, (a.focusedValue?.count ?? 0) <= 60 {
                parts.append("\(b.focusedRole ?? "focused") value \"\(a.focusedValue ?? "")\" → \"\(v)\"")
            } else {
                parts.append("\(b.focusedRole ?? "focused") value changed (\(a.focusedValueLength) → \(b.focusedValueLength) chars)")
            }
        }
        let ax = Set(r.axEvents)
        if ax.contains("AXLoadComplete") { parts.append("page finished loading") }
        if ax.contains(kAXMenuOpenedNotification) { parts.append("a menu opened") }
        if ax.contains(kAXSheetCreatedNotification) { parts.append("a sheet/dialog opened") }
        if parts.isEmpty {
            if r.screenChanged == true { parts.append("screen changed") }
            else if !r.axEvents.isEmpty { parts.append("UI updated (\(Array(ax).prefix(3).map { $0.replacingOccurrences(of: "AX", with: "") }.joined(separator: ", ")))") }
            else if r.screenChanged == false { return "Effect: nothing changed (no UI or screen change)." }
            else { return "Effect: no UI change detected." }
        }
        let tail = r.timedOut ? " (still changing after \(String(format: "%.1f", Double(r.waitedMs) / 1000)) s)" : ""
        return "Effect: " + parts.joined(separator: "; ") + "." + tail
    }
}
