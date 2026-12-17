import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Model

/// Accessibility description of one UI element (what was clicked, or where text was typed).
/// Replay finds the element again by these fields, so they're the stable ones: role, labels,
/// identifier and window; the frame is only a hint for the pixel fallback.
struct ElementDescription: Codable, Equatable {
    var role: String?
    var subrole: String?
    var title: String?
    /// AXDescription (the accessibility label).
    var label: String?
    var help: String?
    var identifier: String?
    var placeholder: String?
    /// Short value (text of a static text / cell); never recorded for secure fields.
    var value: String?
    /// Nearest labelled ancestor (toolbar, group, sheet…).
    var parentLabel: String?
    var windowTitle: String?
    var bundleID: String?
    var appName: String?
    /// Global frame, top-left origin: [x, y, w, h].
    var frame: [Double]?
    var windowFrame: [Double]?

    /// The best human label for the element.
    var bestLabel: String? {
        for s in [title, label, placeholder, help, (role == "AXStaticText" || role == "AXCell") ? value : nil] {
            if let s, !s.isEmpty { return s }
        }
        return nil
    }

    var hasLabels: Bool {
        [title, label, placeholder, help, identifier].contains { !($0 ?? "").isEmpty }
            || ((role == "AXStaticText" || role == "AXCell") && !(value ?? "").isEmpty)
    }

    var roleName: String {
        guard let role else { return "element" }
        let r = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        return r.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression).lowercased()
    }

    /// "button “Save” (id saveButton) in window “Untitled” of TextEdit".
    var summary: String {
        var s = roleName
        if let l = bestLabel { s += " “\(l)”" }
        if let id = identifier, !id.isEmpty { s += " (id \(id))" }
        if let p = parentLabel, !p.isEmpty { s += " in “\(p)”" }
        if let w = windowTitle, !w.isEmpty { s += " in window “\(w)”" }
        if let a = appName ?? bundleID { s += " of \(a)" }
        return s
    }
}

/// One recorded (or replayable) step. Skill files store their replay as a list of these; `text`
/// may contain `{{input}}` placeholders.
struct TeachStep: Codable, Equatable {
    enum Kind: String, Codable {
        case click, doubleClick = "double_click", rightClick = "right_click"
        case type, key, scroll, openApp = "open_app", wait
    }
    var kind: Kind
    /// Seconds since the recording started.
    var t: Double = 0
    var bundleID: String?
    var appName: String?
    var windowTitle: String?
    var element: ElementDescription?
    /// Global point, top-left origin.
    var point: [Double]?
    /// Point relative to the window's top-left corner (survives the window moving).
    var offset: [Double]?
    var text: String?
    /// xdotool-style combo for `key`, e.g. "cmd+s", "Return".
    var keys: String?
    /// Scroll amount in lines, positive = down.
    var scrollLines: Int?
    var seconds: Double?
    /// Typed into a password field (text replaced by a placeholder).
    var secure: Bool?

    var description: String {
        switch kind {
        case .click, .doubleClick, .rightClick:
            let verb = kind == .click ? "Click" : kind == .doubleClick ? "Double-click" : "Right-click"
            if let e = element { return "\(verb) the \(e.summary)" }
            let p = point.map { " at (\(Int($0[0])), \($0[1]))" } ?? ""
            return "\(verb)\(p) in \(appName ?? bundleID ?? "the app")"
        case .type:
            let target = element.map { " into the \($0.summary)" } ?? ""
            return "Type “\(text ?? "")”\(target)"
        case .key: return "Press \(keys ?? "?")" + (appName.map { " in \($0)" } ?? "")
        case .scroll:
            let n = scrollLines ?? 0
            return "Scroll \(n >= 0 ? "down" : "up") \(abs(n)) lines" + (appName.map { " in \($0)" } ?? "")
        case .openApp: return "Switch to \(appName ?? bundleID ?? "the app")"
        case .wait: return "Wait \(seconds ?? 1) s"
        }
    }
}

// MARK: - AX helpers (shared by the recorder and skill replay)

enum TeachAX {
    static let actionableRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem", "AXPopUpButton",
        "AXMenuButton", "AXLink", "AXCell", "AXRow", "AXTab", "AXTextField", "AXTextArea", "AXComboBox",
        "AXSearchField", "AXSecureTextField", "AXSlider", "AXDisclosureTriangle", "AXIncrementor",
        "AXColorWell", "AXSegmentedControl", "AXDockItem",
    ]

    static func copy(_ el: AXUIElement, _ attr: String) -> AnyObject? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v
    }

    static func string(_ el: AXUIElement, _ attr: String) -> String? {
        guard let s = copy(el, attr) as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(120))
    }

    static func element(_ v: AnyObject?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func frame(_ el: AXUIElement) -> CGRect? { Focus.frame(el) }

    static func pid(_ el: AXUIElement) -> pid_t? {
        var p: pid_t = 0
        return AXUIElementGetPid(el, &p) == .success ? p : nil
    }

    static func actions(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success, let a = names as? [String] else { return [] }
        return a
    }

    /// Batched attribute read (one IPC round trip).
    static func multi(_ el: AXUIElement, _ attrs: [String]) -> [AnyObject?] {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, attrs as CFArray, [], &out) == .success,
              let arr = out as? [AnyObject], arr.count == attrs.count else {
            return attrs.map { _ in nil }
        }
        return arr.map { v in
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
    }

    static let describeAttrs = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
        kAXIdentifierAttribute, kAXPlaceholderValueAttribute, kAXValueAttribute,
        kAXPositionAttribute, kAXSizeAttribute,
    ] as [String]

    static func clean(_ v: AnyObject?) -> String? {
        guard let s = v as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(120))
    }

    static func rect(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let p = position, let s = size, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    /// Fields of one element, without the window/app context (cheap; used by the replay search).
    static func fields(_ el: AXUIElement) -> ElementDescription {
        let v = multi(el, describeAttrs)
        var d = ElementDescription()
        d.role = clean(v[0]); d.subrole = clean(v[1]); d.title = clean(v[2]); d.label = clean(v[3])
        d.help = clean(v[4]); d.identifier = clean(v[5]); d.placeholder = clean(v[6])
        if d.role != "AXSecureTextField", let s = clean(v[7]), s.count <= 80 { d.value = s }
        if let r = rect(position: v[8], size: v[9]) { d.frame = [r.minX, r.minY, r.width, r.height] }
        return d
    }

    static func window(of el: AXUIElement) -> AXUIElement? {
        if let w = element(copy(el, kAXWindowAttribute)) { return w }
        // Some elements (menus, sheets) don't report AXWindow: climb.
        var cur = el
        for _ in 0..<30 {
            guard let p = element(copy(cur, kAXParentAttribute)) else { return nil }
            if (copy(p, kAXRoleAttribute) as? String) == kAXWindowRole { return p }
            cur = p
        }
        return nil
    }

    /// Full description: fields + window + app + nearest labelled ancestor.
    static func describe(_ el: AXUIElement) -> ElementDescription {
        var d = fields(el)
        if let w = window(of: el) {
            d.windowTitle = string(w, kAXTitleAttribute)
            if let f = frame(w) { d.windowFrame = [f.minX, f.minY, f.width, f.height] }
        }
        if let pid = pid(el), let app = NSRunningApplication(processIdentifier: pid) {
            d.bundleID = app.bundleIdentifier
            d.appName = app.localizedName
        }
        var cur = el
        for _ in 0..<6 {
            guard let p = element(copy(cur, kAXParentAttribute)) else { break }
            let role = copy(p, kAXRoleAttribute) as? String
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            if let l = string(p, kAXTitleAttribute) ?? string(p, kAXDescriptionAttribute) { d.parentLabel = l; break }
            cur = p
        }
        return d
    }

    /// The element worth describing for a click at `p`: climbs from a bare text/image to its
    /// actionable ancestor (button, cell, link…), keeping the child's text as the label.
    static func element(at p: CGPoint) -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.8)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &hit) == .success, let el = hit else { return nil }
        return el
    }

    static func describe(at p: CGPoint) -> ElementDescription? {
        guard let hit = element(at: p) else { return nil }
        return onOwner(hit) { describeHit(hit) }
    }

    /// Our own process's AX elements are served in-process by AppKit, correctly only on the main
    /// thread: hop there for them (never blocks on another app).
    static func onOwner<T>(_ el: AXUIElement, _ body: () -> T) -> T {
        if pid(el) == getpid(), !Thread.isMainThread { return DispatchQueue.main.sync(execute: body) }
        return body()
    }

    /// Climbs from a bare text/image to its actionable ancestor, keeping the child's text as label.
    static func describeHit(_ hit: AXUIElement) -> ElementDescription {
        let role = copy(hit, kAXRoleAttribute) as? String ?? ""
        if actionableRoles.contains(role) { return describe(hit) }
        var cur = hit
        for _ in 0..<3 {
            guard let parent = element(copy(cur, kAXParentAttribute)) else { break }
            let pr = copy(parent, kAXRoleAttribute) as? String ?? ""
            if pr == kAXWindowRole || pr == kAXApplicationRole { break }
            if actionableRoles.contains(pr) {
                var d = describe(parent)
                if d.bestLabel == nil {
                    let child = fields(hit)
                    d.label = child.title ?? child.label ?? child.value
                }
                return d
            }
            cur = parent
        }
        return describe(hit)
    }

    static func focusedElement() -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.8)
        return element(copy(sys, kAXFocusedUIElementAttribute))
    }
}

// MARK: - Recorder

/// Records the user's real clicks, keys, scrolls and app switches through a listen-only event tap
/// (it never blocks or changes events), with an AX description of the element at each click and
/// typed text grouped into segments. Stops on the stop hotkey (⌃⌥⌘T by default), the menu, or
/// voice ("done teaching", via `TeachSession`).
final class TeachRecorder: @unchecked Sendable {
    static let shared = TeachRecorder()

    /// Tests: also record SpaceLaunch-tagged synthetic events / events in SpaceLaunch's own windows.
    var includeSynthetic = false
    var includeOwnApp = false
    /// The stop hotkey: key code + required modifiers (exact match on ⌃⌥⇧⌘).
    var stopKeyCode: Int64 = Int64(kVK_ANSI_T)
    var stopFlags: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
    /// Called on the main thread when the stop hotkey is pressed.
    var onStopHotkey: (() -> Void)?

    private let lock = NSLock()
    private var _steps: [TeachStep] = []
    private var typingIndex: Int?
    private var _recording = false
    private var startedAt = Date()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var appObserver: NSObjectProtocol?
    private let axQueue = DispatchQueue(label: "spacelaunch.teach.ax", qos: .userInitiated)
    private static let spaceReturnReplayTag: Int64 = 0x5350_4143

    var isRecording: Bool { lock.withLock { _recording } }
    var steps: [TeachStep] { lock.withLock { _steps } }

    /// Starts recording. Returns false if the event tap can't be created (no Accessibility).
    @discardableResult
    func start() -> Bool {
        if isRecording { return true }
        lock.withLock {
            _steps = []; typingIndex = nil; _recording = true; startedAt = Date()
        }
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << CGEventMask($1.rawValue)) }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        // HID level: sees the hardware events before session-level taps (SpaceReturn holds and
        // replays Space at session level, which would otherwise show up twice).
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                        eventsOfInterest: mask,
                                        callback: { _, type, event, refcon in
                                            if let refcon {
                                                let me = Unmanaged<TeachRecorder>.fromOpaque(refcon).takeUnretainedValue()
                                                me.tapped(type: type, event: event)
                                            }
                                            return Unmanaged.passUnretained(event)
                                        }, userInfo: refcon) else {
            lock.withLock { _recording = false }
            LaunchLog.shared.event("teach.tap_failed")
            return false
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.appActivated(app)
        }
        LaunchLog.shared.event("teach.start")
        return true
    }

    /// Stops recording and returns the cleaned-up steps (waits for pending AX lookups).
    func stop() async -> [TeachStep] {
        guard isRecording else { return TeachRecorder.clean(steps) }
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil
        if let o = appObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        appObserver = nil
        await drainAX()
        let raw: [TeachStep] = lock.withLock { _recording = false; typingIndex = nil; return _steps }
        LaunchLog.shared.event("teach.stop", ["steps": raw.count])
        return TeachRecorder.clean(raw)
    }

    /// Waits until every queued AX lookup has filled in its step.
    func drainAX() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in axQueue.async { c.resume() } }
    }

    /// Begins a recording without an event tap (tests feed events through `ingest`).
    func beginManual() {
        lock.withLock { _steps = []; typingIndex = nil; _recording = true; startedAt = Date() }
    }

    func endManual() async -> [TeachStep] {
        await drainAX()
        let raw: [TeachStep] = lock.withLock { _recording = false; typingIndex = nil; return _steps }
        return TeachRecorder.clean(raw)
    }

    // MARK: event → step

    private func tapped(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        ingest(event, type: type)
    }

    /// Converts one event into a step (or extends the current one). Public for the self-test.
    func ingest(_ event: CGEvent, type: CGEventType) {
        guard isRecording else { return }
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if tag == Self.spaceReturnReplayTag { return }
        if tag == Guards.syntheticEventTag && !includeSynthetic { return }
        let t = Date().timeIntervalSince(lock.withLock { startedAt })
        let loc = event.location

        switch type {
        case .leftMouseDown, .rightMouseDown:
            endTyping()
            let clicks = event.getIntegerValueField(.mouseEventClickState)
            if type == .leftMouseDown, clicks >= 2, upgradeToDoubleClick(at: loc, t: t) { return }
            let kind: TeachStep.Kind = type == .rightMouseDown ? .rightClick : .click
            let index = append(TeachStep(kind: kind, t: t, point: [loc.x, loc.y]))
            let ownPID = getpid(), includeOwn = includeOwnApp
            axQueue.async { [weak self] in
                guard let self else { return }
                let hitPID = TeachAX.element(at: loc).flatMap(TeachAX.pid) ?? Self.windowOwner(at: loc)?.processIdentifier
                if !includeOwn, hitPID == ownPID {
                    self.update(index) { $0.kind = .wait; $0.seconds = 0; $0.element = nil }   // dropped by clean()
                    return
                }
                let desc = TeachAX.describe(at: loc)
                self.update(index) { s in
                    s.element = desc
                    s.bundleID = desc?.bundleID ?? Self.windowOwner(at: loc)?.bundleIdentifier
                    s.appName = desc?.appName ?? Self.windowOwner(at: loc)?.localizedName
                    s.windowTitle = desc?.windowTitle
                    if let wf = desc?.windowFrame { s.offset = [loc.x - wf[0], loc.y - wf[1]] }
                }
            }

        case .scrollWheel:
            endTyping()
            let lines = -Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))   // wheel up = positive
            guard lines != 0 else { return }
            let merged: Bool = lock.withLock {
                if let last = _steps.last, last.kind == .scroll, t - last.t < 1.2 {
                    _steps[_steps.count - 1].scrollLines = (last.scrollLines ?? 0) + lines
                    _steps[_steps.count - 1].t = t
                    return true
                }
                return false
            }
            if merged { return }
            let index = append(TeachStep(kind: .scroll, t: t, point: [loc.x, loc.y], scrollLines: lines))
            axQueue.async { [weak self] in
                let owner = Self.windowOwner(at: loc)
                self?.update(index) { s in
                    s.bundleID = owner?.bundleIdentifier; s.appName = owner?.localizedName
                    if let wf = Self.windowFrame(at: loc) { s.offset = [loc.x - wf.minX, loc.y - wf.minY] }
                }
            }

        case .keyDown:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
            if code == stopKeyCode, flags == stopFlags {
                DispatchQueue.main.async { [weak self] in self?.onStopHotkey?() }
                return
            }
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0, Self.isModified(flags) { return }
            if let ch = Self.typedText(event, code: code, flags: flags) {
                typeChar(ch, t: t)
            } else if code == Int64(kVK_Delete), !flags.contains(.maskCommand), !flags.contains(.maskAlternate), deleteTypedChar() {
                return
            } else {
                endTyping()
                let combo = Self.comboName(code: code, flags: flags, event: event)
                let front = NSWorkspace.shared.frontmostApplication
                append(TeachStep(kind: .key, t: t, bundleID: front?.bundleIdentifier, appName: front?.localizedName, keys: combo))
            }

        default:
            break
        }
    }

    private func appActivated(_ app: NSRunningApplication) {
        guard isRecording, let bid = app.bundleIdentifier else { return }
        if !includeOwnApp, app.processIdentifier == getpid() { return }
        endTyping()
        let t = Date().timeIntervalSince(lock.withLock { startedAt })
        append(TeachStep(kind: .openApp, t: t, bundleID: bid, appName: app.localizedName))
    }

    // MARK: typing segments

    private func typeChar(_ ch: String, t: Double) {
        let startNew: Int? = lock.withLock {
            if let i = typingIndex, i < _steps.count {
                _steps[i].text = (_steps[i].text ?? "") + ch
                return nil
            }
            let front = NSWorkspace.shared.frontmostApplication
            _steps.append(TeachStep(kind: .type, t: t, bundleID: front?.bundleIdentifier, appName: front?.localizedName, text: ch))
            typingIndex = _steps.count - 1
            return _steps.count - 1
        }
        guard let index = startNew else { return }
        axQueue.async { [weak self] in
            guard let el = TeachAX.focusedElement() else { return }
            let d = TeachAX.onOwner(el) { TeachAX.describe(el) }
            self?.update(index) { s in
                s.element = d
                s.windowTitle = d.windowTitle
                if d.role == "AXSecureTextField" { s.secure = true }
                if let f = d.frame, let wf = d.windowFrame { s.offset = [f[0] + f[2] / 2 - wf[0], f[1] + f[3] / 2 - wf[1]] }
            }
        }
    }

    /// BackSpace inside the current segment edits it instead of becoming a step.
    private func deleteTypedChar() -> Bool {
        lock.withLock {
            guard let i = typingIndex, i < _steps.count, var text = _steps[i].text, !text.isEmpty else { return false }
            text.removeLast()
            _steps[i].text = text
            return true
        }
    }

    private func endTyping() { lock.withLock { typingIndex = nil } }

    private func upgradeToDoubleClick(at loc: CGPoint, t: Double) -> Bool {
        lock.withLock {
            guard let i = _steps.lastIndex(where: { $0.kind == .click }), i == _steps.count - 1,
                  let p = _steps[i].point, hypot(p[0] - loc.x, p[1] - loc.y) < 6, t - _steps[i].t < 0.8 else { return false }
            _steps[i].kind = .doubleClick
            return true
        }
    }

    @discardableResult
    private func append(_ s: TeachStep) -> Int {
        lock.withLock { _steps.append(s); return _steps.count - 1 }
    }

    private func update(_ i: Int, _ body: (inout TeachStep) -> Void) {
        lock.withLock { if i < _steps.count { body(&_steps[i]) } }
    }

    // MARK: key naming

    private static func isModified(_ f: CGEventFlags) -> Bool { f.contains(.maskCommand) || f.contains(.maskControl) }

    static let keyNames: [Int: String] = {
        var m: [Int: String] = [
            kVK_Return: "Return", kVK_ANSI_KeypadEnter: "Return", kVK_Tab: "Tab", kVK_Escape: "Escape",
            kVK_Delete: "BackSpace", kVK_ForwardDelete: "Delete", kVK_Space: "space",
            kVK_LeftArrow: "Left", kVK_RightArrow: "Right", kVK_UpArrow: "Up", kVK_DownArrow: "Down",
            kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Page_Up", kVK_PageDown: "Page_Down",
            kVK_ANSI_Minus: "minus", kVK_ANSI_Equal: "equal", kVK_ANSI_LeftBracket: "bracketleft",
            kVK_ANSI_RightBracket: "bracketright", kVK_ANSI_Semicolon: "semicolon", kVK_ANSI_Quote: "apostrophe",
            kVK_ANSI_Comma: "comma", kVK_ANSI_Period: "period", kVK_ANSI_Slash: "slash",
            kVK_ANSI_Backslash: "backslash", kVK_ANSI_Grave: "grave",
        ]
        let letters: [(Int, String)] = [
            (kVK_ANSI_A, "a"), (kVK_ANSI_B, "b"), (kVK_ANSI_C, "c"), (kVK_ANSI_D, "d"), (kVK_ANSI_E, "e"),
            (kVK_ANSI_F, "f"), (kVK_ANSI_G, "g"), (kVK_ANSI_H, "h"), (kVK_ANSI_I, "i"), (kVK_ANSI_J, "j"),
            (kVK_ANSI_K, "k"), (kVK_ANSI_L, "l"), (kVK_ANSI_M, "m"), (kVK_ANSI_N, "n"), (kVK_ANSI_O, "o"),
            (kVK_ANSI_P, "p"), (kVK_ANSI_Q, "q"), (kVK_ANSI_R, "r"), (kVK_ANSI_S, "s"), (kVK_ANSI_T, "t"),
            (kVK_ANSI_U, "u"), (kVK_ANSI_V, "v"), (kVK_ANSI_W, "w"), (kVK_ANSI_X, "x"), (kVK_ANSI_Y, "y"),
            (kVK_ANSI_Z, "z"), (kVK_ANSI_0, "0"), (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"), (kVK_ANSI_3, "3"),
            (kVK_ANSI_4, "4"), (kVK_ANSI_5, "5"), (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"), (kVK_ANSI_8, "8"),
            (kVK_ANSI_9, "9"),
        ]
        for (c, n) in letters { m[c] = n }
        let fk = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
        for (i, c) in fk.enumerated() { m[c] = "F\(i + 1)" }
        return m
    }()

    /// Keys that are never "typed text" even without modifiers.
    private static let specialKeys: Set<Int> = [
        kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape, kVK_Delete, kVK_ForwardDelete,
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
    ]

    /// The text a key press types, or nil if it's a shortcut / special key.
    static func typedText(_ e: CGEvent, code: Int64, flags: CGEventFlags) -> String? {
        if isModified(flags) || specialKeys.contains(Int(code)) { return nil }
        var len = 0
        var buf = [UniChar](repeating: 0, count: 8)
        e.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &len, unicodeString: &buf)
        guard len > 0 else { return nil }
        let s = String(utf16CodeUnits: buf, count: len)
        guard let scalar = s.unicodeScalars.first, !CharacterSet.controlCharacters.contains(scalar) else { return nil }
        return s
    }

    static func comboName(code: Int64, flags: CGEventFlags, event: CGEvent? = nil) -> String {
        var parts: [String] = []
        if flags.contains(.maskControl) { parts.append("ctrl") }
        if flags.contains(.maskAlternate) { parts.append("alt") }
        if flags.contains(.maskShift) { parts.append("shift") }
        if flags.contains(.maskCommand) { parts.append("cmd") }
        var key = keyNames[Int(code)]
        if key == nil, let event {
            var len = 0
            var buf = [UniChar](repeating: 0, count: 4)
            event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &len, unicodeString: &buf)
            if len > 0 { key = String(utf16CodeUnits: buf, count: len).lowercased() }
        }
        parts.append(key ?? "keycode\(code)")
        return parts.joined(separator: "+")
    }

    // MARK: window under a point (CGWindowList)

    private static func windowInfo(at p: CGPoint) -> [String: Any]? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return list.first { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0, let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { return false }
            return r.contains(p)
        }
    }

    static func windowOwner(at p: CGPoint) -> NSRunningApplication? {
        guard let pid = windowInfo(at: p)?[kCGWindowOwnerPID as String] as? Int32 else { return nil }
        return NSRunningApplication(processIdentifier: pid)
    }

    static func windowFrame(at p: CGPoint) -> CGRect? {
        guard let b = windowInfo(at: p)?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: b)
    }

    // MARK: cleanup

    /// Drops noise: empty/own-app placeholders, app switches caused by a click in that app,
    /// ⌘Tab presses (the open_app step covers them), duplicate consecutive switches, empty text.
    static func clean(_ raw: [TeachStep]) -> [TeachStep] {
        var out: [TeachStep] = []
        for (i, s) in raw.enumerated() {
            switch s.kind {
            case .wait where (s.seconds ?? 0) == 0: continue
            case .type where (s.text ?? "").isEmpty: continue
            case .key where s.keys == "cmd+Tab" || s.keys == "cmd+shift+Tab": continue
            case .openApp:
                // Activation caused by a click just before (or right after) in the same app.
                let near = raw[max(0, i - 2)..<min(raw.count, i + 2)].contains {
                    ($0.kind == .click || $0.kind == .doubleClick || $0.kind == .rightClick)
                        && $0.bundleID == s.bundleID && abs($0.t - s.t) < 1.0
                }
                if near { continue }
                if let last = out.last, last.kind == .openApp, last.bundleID == s.bundleID { continue }
            default: break
            }
            var step = s
            if step.secure == true { step.text = "{{password}}" }
            out.append(step)
        }
        return out
    }
}

// MARK: - Teach session (start → record → skill file)

/// Orchestrates "Teach SpaceLaunch…": start recording, stop (hotkey / menu / voice / tool),
/// turn the recording into a skill file with one cheap Claude call, save it.
final class TeachSession: @unchecked Sendable {
    static let shared = TeachSession()

    /// Caption/UI updates (main thread): "Recording… press ⌃⌥⌘T or say “done teaching”", etc.
    var onStatus: ((String) -> Void)?
    /// Called (main thread) after a skill is saved.
    var onSkillSaved: ((Skill) -> Void)?

    private let lock = NSLock()
    private var hint: String?
    private var finishing = false

    var isRecording: Bool { TeachRecorder.shared.isRecording }

    /// Starts a teaching recording. `name` is an optional working title ("send the weekly report").
    @discardableResult
    func start(name: String? = nil) -> Bool {
        lock.withLock { hint = name; finishing = false }
        TeachRecorder.shared.onStopHotkey = { [weak self] in
            Task { _ = await self?.finish() }
        }
        let ok = TeachRecorder.shared.start()
        let msg = ok ? "Watching. Do the task, then press ⌃⌥⌘T or say “done teaching”."
                     : "Couldn't start recording (Accessibility permission needed)."
        DispatchQueue.main.async { self.onStatus?(msg) }
        return ok
    }

    /// Stops the recording, generates and saves the skill. Returns nil if nothing was recorded.
    func finish(llm: Skills.LLM? = nil) async -> Skill? {
        let proceed: Bool = lock.withLock {
            if finishing { return false }
            finishing = true
            return true
        }
        guard proceed, TeachRecorder.shared.isRecording else { return nil }
        let steps = await TeachRecorder.shared.stop()
        let h = lock.withLock { hint }
        guard !steps.isEmpty else {
            DispatchQueue.main.async { self.onStatus?("Nothing was recorded.") }
            return nil
        }
        DispatchQueue.main.async { self.onStatus?("Learning \(steps.count) steps…") }
        let skill = await Skills.generate(from: steps, hint: h, llm: llm ?? Skills.claudeLLM())
        do {
            try Skills.save(skill)
            LaunchLog.shared.event("teach.saved", ["name": skill.name, "steps": skill.replay.count])
            DispatchQueue.main.async {
                self.onStatus?("Learned “\(skill.title)”. Say “\(skill.title)” any time.")
                self.onSkillSaved?(skill)
            }
            return skill
        } catch {
            DispatchQueue.main.async { self.onStatus?("Couldn't save the skill: \(error.localizedDescription)") }
            return nil
        }
    }

    /// Voice hook: call with each final transcript before routing it. Returns true if it was a
    /// "done teaching" command and was handled (don't send it to the agent).
    func handleUtterance(_ text: String) -> Bool {
        guard isRecording else { return false }
        let t = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        let stops = ["done teaching", "stop teaching", "finished teaching", "i'm done teaching", "that's it", "thats it",
                     "end teaching", "stop recording", "done recording", "i'm done", "all done"]
        guard stops.contains(where: { t == $0 || t.hasPrefix($0) || t.hasSuffix($0) }) else { return false }
        Task { _ = await finish() }
        return true
    }
}
