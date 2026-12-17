import AppKit
import CoreGraphics

/// Always-on safety guards. SpaceLaunch never pauses to ask for confirmation (fully autonomous by
/// the user's choice), so these are the floor:
///  - kill switch: Esc twice within 1 s, menu Stop, or "stop" by voice → `requestStop()`
///  - user takeover: any real (untagged) mouse click / keypress while a task runs pauses it
///  - lock-screen guard: no synthetic input while the screen is locked or the screensaver runs
///
/// Thread-safe; `checkBeforeInput()` is called from tool code on any thread before every
/// synthetic event.
final class Guards {
    static let shared = Guards()

    /// Written into `eventSourceUserData` on every CGEvent SpaceLaunch posts, so the takeover
    /// monitor can tell SpaceLaunch's events from the user's. ASCII "PILOT".
    static let syntheticEventTag: Int64 = 0x50494C4F54

    enum State: Equatable { case idle, running, pausedByUser, stopped }

    /// Called on the main thread whenever the state changes.
    var onStateChange: ((State) -> Void)?

    private let lock = NSLock()
    private var _state: State = .idle
    private var lastEscape: Date = .distantPast
    private var monitors: [Any] = []
    /// Ignore user input for a moment after SpaceLaunch posts an event (some apps echo events).
    private var lastSynthetic: Date = .distantPast

    var state: State { lock.lock(); defer { lock.unlock() }; return _state }

    /// Test hook: PILOT_SIMULATE_LOCKED=1 makes the lock guard behave as if the screen is locked.
    private let simulateLocked = ProcessInfo.processInfo.environment["PILOT_SIMULATE_LOCKED"] == "1"

    // MARK: lifecycle

    /// Installs global key/mouse monitors. Needs Accessibility permission to see other apps' events.
    func start() {
        guard monitors.isEmpty else { return }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown], handler: { [weak self] e in self?.handleKey(e) }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.keyDown], handler: { [weak self] e in self?.handleKey(e); return e }) {
            monitors.append(m)
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel], handler: { [weak self] e in
            self?.handleUserInput(e)
        }) {
            monitors.append(m)
        }
    }

    func beginTask() { set(.running) }
    func endTask() { set(.idle) }
    func requestStop() {
        AutoScroller.shared.stop("stop requested")
        if state == .running || state == .pausedByUser { set(.stopped) }
    }
    /// Resume after a user takeover.
    func resume() { if state == .pausedByUser { set(.running) } }

    var isStopped: Bool { state == .stopped }

    /// Call right before posting any synthetic input (CGEvent, AX action, AppleScript UI).
    /// Throws if the task was stopped, the user took over, or the screen is locked.
    func checkBeforeInput() throws {
        switch state {
        case .stopped: throw ToolError("Stopped by the user. Do not continue the task.")
        case .pausedByUser: throw ToolError("Paused: the user took over the mouse/keyboard. Wait; do not act.")
        default: break
        }
        if screenIsLocked() {
            throw ToolError("The screen is locked or the screensaver is running. No input was sent. Stop and report this.")
        }
        if let owner = Self.securityDialogOnScreen() {
            throw ToolError("A system password/security dialog (\(owner)) is open. SpaceLaunch never clicks or types into it, and no input was sent. Stop and tell the user to answer it.")
        }
    }

    /// Password and authorization prompts (keychain, admin password, Touch ID sheets) are owned by
    /// these system processes. Nothing may click or type while one is on screen.
    static let securityOwners: Set<String> = ["SecurityAgent", "coreautha", "coreauthd", "loginwindow", "authorizationhost", "LocalAuthenticationRemoteService"]

    static func securityDialogOnScreen() -> String? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard let owner = w[kCGWindowOwnerName as String] as? String, securityOwners.contains(owner),
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  ((b["Width"] as? Double) ?? 0) > 50, ((b["Height"] as? Double) ?? 0) > 50,
                  ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0.1 else { continue }
            // loginwindow also owns full-screen layers while unlocked (fast user switching); only its
            // dialog-sized windows count.
            if owner == "loginwindow", ((b["Width"] as? Double) ?? 0) > 1000 { continue }
            return owner
        }
        return nil
    }

    /// Record that SpaceLaunch just posted an event (called by the computer driver).
    func noteSyntheticEvent() {
        lock.lock(); lastSynthetic = Date(); lock.unlock()
    }

    // MARK: lock detection

    func screenIsLocked() -> Bool {
        if simulateLocked { return true }
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any] {
            if (dict["CGSSessionScreenIsLocked"] as? Bool) == true { return true }
            if (dict["kCGSSessionOnConsoleKey"] as? Bool) == false { return true }
        }
        let saver = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.apple.ScreenSaver.Engine" }
        return saver
    }

    // MARK: private

    private func set(_ s: State) {
        lock.lock()
        let changed = _state != s
        _state = s
        lock.unlock()
        if changed {
            LaunchLog.shared.event("guard", ["state": "\(s)"])
            DispatchQueue.main.async { self.onStateChange?(s) }
        }
    }

    private func isSynthetic(_ e: NSEvent) -> Bool {
        if let cg = e.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == Guards.syntheticEventTag { return true }
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastSynthetic) < 0.15
    }

    private func handleKey(_ e: NSEvent) {
        if isSynthetic(e) { return }
        if e.keyCode == 53 { // Escape
            let now = Date()
            lock.lock()
            let double = now.timeIntervalSince(lastEscape) < 1.0
            lastEscape = now
            lock.unlock()
            if double { requestStop(); return }
        }
        handleUserInput(e)
    }

    /// When the user last touched the mouse/keyboard while a task was paused for them.
    private var lastUserInput = Date.distantPast
    private var autoResumeTimer: Timer?

    private func handleUserInput(_ e: NSEvent) {
        guard state == .running || state == .pausedByUser, !isSynthetic(e) else { return }
        if e.type == .keyDown && e.keyCode == 53 { return } // first Esc of a double-Esc
        lock.lock(); lastUserInput = Date(); lock.unlock()
        guard state == .running else { return }
        set(.pausedByUser)
        // Hands off while the user is busy, then carry on by itself once they've been idle a
        // moment (no need to say "continue").
        DispatchQueue.main.async {
            self.autoResumeTimer?.invalidate()
            self.autoResumeTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] t in
                guard let self else { t.invalidate(); return }
                guard self.state == .pausedByUser else { t.invalidate(); return }
                self.lock.lock(); let idle = Date().timeIntervalSince(self.lastUserInput); self.lock.unlock()
                if idle > 1.5 { t.invalidate(); self.resume() }
            }
        }
    }
}
