import AppKit
import ApplicationServices

/// Accessibility-tree tools: a compact, pruned text snapshot of an app's UI with short, STABLE ids,
/// plus id-based press / set-value / focus, menu-bar selection by title path, a set-of-marks
/// `look`, on-device OCR and full window text.
///
/// All AX work runs on one private serial queue (never the main thread); the id registry is only
/// touched there.
final class AXTools: ToolProvider {
    /// Maps a Quartz global point (top-left origin, y down) to screenshot pixels, or nil if
    /// the point is not on the captured display.
    private let toScreenshot: (CGPoint) -> CGPoint?
    /// The computer driver: screenshots for set-of-marks and real clicks for elements without an
    /// AX press action. Optional so the tools still work (text-only) without it.
    var driver: ComputerDriver?
    /// Icon captioning (P3). Replaceable for tests.
    var captions: IconCaptions = .shared
    /// Off switch for icon captioning (no API calls at all when false).
    var captionsEnabled = true

    private let queue = DispatchQueue(label: "pilot.ax", qos: .userInitiated)
    /// Stable ids across snapshots. Queue-confined.
    private let registry = IDRegistry()
    /// Pids whose Chromium/Electron accessibility we already set up. Queue-confined.
    private var chromiumSetup: Set<pid_t> = []
    /// Browser pids where we already tried the AXEnhancedUserInterface fallback. Queue-confined.
    private var enhancedTried: Set<pid_t> = []
    /// Captions found for elements by frame (pid|rounded global frame), for re-created elements. Queue-confined.
    private var frameCaptions: [String: String] = [:]

    /// OCR text targets (t1…) from the latest OCR run: global point + pid.
    private let ocrLock = NSLock()
    private var ocrTargets: [String: (point: CGPoint, pid: pid_t, text: String)] = [:]
    /// Pids with a caption pass running.
    private var captioning: Set<pid_t> = []

    /// Timing of the last snapshot (ms), for logs and benchmarks. Queue-written.
    private(set) var lastSnapshotMs: Double = 0

    init(toScreenshot: @escaping (CGPoint) -> CGPoint?, driver: ComputerDriver? = nil) {
        self.toScreenshot = toScreenshot
        self.driver = driver
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    }

    /// Convenience: everything mapped through `driver`.
    convenience init(driver: ComputerDriver) {
        self.init(toScreenshot: { [driver] p in driver.globalToScreenshot(p) }, driver: driver)
    }

    private static let names: Set<String> = ["ax_snapshot", "ax_press", "ax_set_value", "ax_focus", "menu_select", "look", "ocr", "read_window"]

    let toolDefinitions: [JSON] = [
        customTool(
            name: "ax_snapshot",
            description: "List an app's UI from the macOS Accessibility tree as compact text, one element per line: `id role \"label\" @x,y [state]`. Ids (e1…) are stable: the same element keeps its id across snapshots, so reuse them. @x,y is the center in screenshot pixels, for a computer-click fallback. Icon buttons without a title are labeled from their tooltip (help), identifier (id) or an icon caption (icon). Much faster and cheaper than a screenshot: prefer it. When the tree is nearly empty (canvas, game) or a query finds nothing, OCR text lines `t1 \"text\" @x,y` are appended. Use `query` to find specific elements in big UIs.",
            properties: [
                "app": ["type": "string", "description": "App name or bundle id. Default: the frontmost app."] as JSON,
                "max_elements": ["type": "integer", "description": "Element cap. Default 150, max 400."] as JSON,
                "query": ["type": "string", "description": "Only list elements whose label, value, tooltip or role contains this text (case-insensitive)."] as JSON,
                "marked_screenshot": ["type": "boolean", "description": "Also return a screenshot with each actionable element of the front window tagged with its id number (tag 14 = e14). Use for icon-heavy toolbars."] as JSON,
                "ocr": ["type": "boolean", "description": "Also OCR the app's front window and append its text lines (automatic when the tree is nearly empty)."] as JSON,
            ],
            required: []),
        customTool(
            name: "ax_press",
            description: "Press (click) an element by id: eN from ax_snapshot/look, or tN from OCR text lines. Uses the element's accessibility press action (works even when covered); for web links, images and groups without one, it scrolls the element into view and really clicks its center. Never opens a context menu unless context_menu is true. Reports the new focused window if one appears.",
            properties: [
                "id": ["type": "string", "description": "Element id, e.g. \"e12\" or \"t3\"."] as JSON,
                "context_menu": ["type": "boolean", "description": "true: open the element's context menu (AXShowMenu) instead of pressing it."] as JSON,
            ],
            required: ["id"]),
        customTool(
            name: "ax_set_value",
            description: "Replace the text of a text field, text area or combo box (or a slider's value) by id. Faster than typing. Some web/React fields ignore it; then use ax_focus and the computer tool's type action.",
            properties: [
                "id": ["type": "string"] as JSON,
                "text": ["type": "string", "description": "The full new value."] as JSON,
            ],
            required: ["id", "text"]),
        customTool(
            name: "ax_focus",
            description: "Give keyboard focus to an element by id, activating its app and raising its window. For a window id, raises that window. Use before typing or key presses.",
            properties: ["id": ["type": "string"] as JSON],
            required: ["id"]),
        customTool(
            name: "menu_select",
            description: "Choose a menu-bar item by its title path, e.g. [\"File\",\"Export…\"] or [\"View\",\"Sort By\",\"Name\"]. Brings the app to the front first (default: frontmost app) and fails if it can't. Case-insensitive; \"...\" equals \"…\". On a miss, lists the available titles.",
            properties: [
                "path": ["type": "array", "items": ["type": "string"] as JSON, "minItems": 1,
                         "description": "Menu titles from the menu bar down."] as JSON,
                "app": ["type": "string", "description": "App name or bundle id. Default: the frontmost app."] as JSON,
            ],
            required: ["path"]),
        customTool(
            name: "look",
            description: "One look at an app: its ax_snapshot text plus a screenshot where every actionable element of the front window carries its id as a numbered tag (tag 14 = e14), with icon-only buttons named. Use it when you need to see what icons look like AND get ids to ax_press, e.g. unfamiliar toolbars. OCR text is added when the tree is thin.",
            properties: [
                "app": ["type": "string", "description": "App name or bundle id. Default: the frontmost app."] as JSON,
            ],
            required: []),
        customTool(
            name: "ocr",
            description: "Read the text visible in an app's front window (or a screenshot region) with fast on-device OCR. Returns lines `t1 \"text\" @x,y` (screenshot pixels); ax_press accepts the t-ids (clicks the text's center). For canvas, game, video or custom-drawn UIs where ax_snapshot finds little.",
            properties: [
                "app": ["type": "string", "description": "App name or bundle id. Default: the frontmost app."] as JSON,
                "query": ["type": "string", "description": "Only return lines containing this text (case-insensitive)."] as JSON,
                "region": ["type": "array", "items": ["type": "number"] as JSON, "minItems": 4, "maxItems": 4,
                           "description": "Optional [x0, y0, x1, y1] in screenshot pixels: read this part of the screen instead of a window."] as JSON,
            ],
            required: []),
        customTool(
            name: "read_window",
            description: "Return ALL the text of an app's focused window from the Accessibility tree, including parts scrolled out of view (emails, articles, documents, chats, web pages), in reading order. Use it to read or summarize instead of scrolling and screenshotting.",
            properties: [
                "app": ["type": "string", "description": "App name or bundle id. Default: the frontmost app."] as JSON,
                "full_text": ["type": "boolean", "description": "Default true. false: only the text currently visible on screen."] as JSON,
                "max_chars": ["type": "integer", "description": "Character cap. Default and max 20000."] as JSON,
            ],
            required: []),
    ]

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && AXTools.names.contains(name)
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        guard AXIsProcessTrusted() || name == "ocr" else {
            throw ToolError("SpaceLaunch doesn't have Accessibility permission, so it can't read or drive app UIs. Ask the user to enable SpaceLaunch in System Settings › Privacy & Security › Accessibility; until then use screenshots with computer clicks.")
        }
        let started = CFAbsoluteTimeGetCurrent()
        defer {
            LaunchLog.shared.event("tool", ["tool": name, "ms": Int((CFAbsoluteTimeGetCurrent() - started) * 1000)])
        }
        switch name {
        case "ax_snapshot":
            let maxEl = min(max(input.int("max_elements") ?? 150, 10), 400)
            let query = input.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let app = try resolveApp(input.string("app"))
            return try await snapshotTool(app: app, maxElements: maxEl, query: (query?.isEmpty ?? true) ? nil : query,
                                          marked: input.bool("marked_screenshot") ?? false,
                                          forceOCR: input.bool("ocr") ?? false, awaitCaptions: false)

        case "look":
            let app = try resolveApp(input.string("app"))
            return try await snapshotTool(app: app, maxElements: 150, query: nil, marked: true, forceOCR: false, awaitCaptions: true)

        case "ocr":
            return try await ocrTool(input)

        case "read_window":
            let app = try resolveApp(input.string("app"))
            let full = input.bool("full_text") ?? true
            let cap = min(max(input.int("max_chars") ?? 20_000, 500), 20_000)
            let pid = app.processIdentifier
            let name = app.localizedName ?? "the app"
            guard let r = try await onAX({ WindowText.read(pid: pid, fullText: full, maxChars: cap) }) else {
                throw ToolError("\(name) has no window to read (or isn't answering Accessibility requests). Use ocr or a screenshot.")
            }
            var head = "window: \"\(clean(r.title, 80))\" (\(name))"
            if let u = r.url { head += " url=\(clean(u, 120))" }
            head += " — \(r.totalChars) chars" + (full ? " (all text, including scrolled-off parts)" : " (visible text only)")
            var text = head + "\n\n" + (r.text.isEmpty ? "(no text found in the Accessibility tree — try ocr)" : r.text)
            if r.truncated { text += "\n… truncated at \(cap) of \(r.totalChars) characters." }
            if r.budgetHit { text += "\n… (stopped early: very large window; text may be incomplete)" }
            LaunchLog.shared.event("read_window", ["app": app.bundleIdentifier ?? "?", "chars": r.totalChars, "visited": r.visited])
            return .ok(text)

        case "ax_press":
            let id = try requireID(input)
            if id.hasPrefix("t") { return try await pressOCRTarget(id) }
            let contextMenu = input.bool("context_menu") ?? false
            try Guards.shared.checkBeforeInput()
            let center = try await onAX { try self.center(of: id) }
            if let center { await showTarget(id, at: center) }
            try Guards.shared.checkBeforeInput()
            let own = await isOwn(id)
            switch try await onAX(main: own, { try self.press(id, contextMenu: contextMenu) }) {
            case .done(let s): return .ok(s)
            case .needsClick(let why): return try await clickFallback(id, why: why)
            }

        case "ax_set_value":
            let id = try requireID(input)
            guard let text = input.string("text") else { throw ToolError("Missing `text`.") }
            try Guards.shared.checkBeforeInput()
            let own = await isOwn(id)
            return .ok(try await onAX(main: own) { try self.setValue(id, text) })

        case "ax_focus":
            let id = try requireID(input)
            try Guards.shared.checkBeforeInput()
            let pid = try await onAX { try self.pidOf(id) }
            let front = await Focus.ensureFrontmost(pid: pid)
            let msg = try await onAX(main: pid == getpid()) { try self.focus(id) }
            return .ok(front ? msg : msg + " (Warning: couldn't bring its app to the front; keys may go elsewhere.)")

        case "menu_select":
            guard let path = input.stringArray("path")?.map({ $0.trimmingCharacters(in: .whitespaces) }).filter({ !$0.isEmpty }),
                  !path.isEmpty else { throw ToolError("`path` must be a non-empty array of menu titles.") }
            let app = try resolveApp(input.string("app"))
            try Guards.shared.checkBeforeInput()
            guard await Focus.ensureFrontmost(pid: app.processIdentifier) else {
                throw ToolError("Couldn't bring \(app.localizedName ?? "the app") to the front, so its menu bar isn't active. Nothing was selected. Try focus_window or open_app, then menu_select again.")
            }
            return .ok(try await onAX(main: app.processIdentifier == getpid()) { try self.menuSelect(app: app, path: path) })

        default:
            throw ToolError("Unknown tool \(name)")
        }
    }

    // MARK: - Plumbing

    /// Runs `body` on the AX queue. `main`: run it on the main thread (still serialized behind the
    /// AX queue) — needed when the target is SpaceLaunch itself: AX calls into our own process run
    /// in-process on the calling thread, and AppKit's accessibility code must run on main.
    private func onAX<T>(main: Bool = false, _ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                if main && !Thread.isMainThread {
                    DispatchQueue.main.sync {
                        do { cont.resume(returning: try body()) } catch { cont.resume(throwing: error) }
                    }
                } else {
                    do { cont.resume(returning: try body()) } catch { cont.resume(throwing: error) }
                }
            }
        }
    }

    /// True if the id belongs to SpaceLaunch's own process.
    /// Shows where an AX press lands. In the frontmost app the real cursor glides there (one
    /// cursor on screen); in a background app the user's cursor is left alone and the ghost shows it.
    private func showTarget(_ id: String, at center: CGPoint) async {
        AvatarGuide.visit(center)
        let pid = (try? await onAX { self.registry.entries[id]?.pid }) ?? nil
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let driver, let pid, pid == front, pid != getpid() {
            try? await driver.glide(to: center)
        } else {
            await Overlay.shared.animateGhost(to: center)
        }
    }

    private func isOwn(_ id: String) async -> Bool {
        (try? await onAX { self.registry.entries[id]?.pid == getpid() }) ?? false
    }

    private func requireID(_ input: JSON) throws -> String {
        guard let raw = input.string("id")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            throw ToolError("Missing `id`.")
        }
        return raw.hasPrefix("e") || raw.hasPrefix("t") ? raw : "e" + raw
    }

    /// App by name / bundle id, or `pid:1234` / `pid 1234`. Default: the frontmost app.
    private func resolveApp(_ query: String?) throws -> NSRunningApplication {
        if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            let lower = q.lowercased()
            if lower.hasPrefix("pid") || Int(lower) != nil {
                let digits = lower.drop(while: { !$0.isNumber })
                if let n = Int32(digits), let app = NSRunningApplication(processIdentifier: n) { return app }
            }
            guard let app = SystemTools.findRunningApp(q) else {
                throw ToolError("\(q) isn't running. Use open_app first.")
            }
            return app
        }
        guard let app = SystemTools.frontmostTargetApp() else { throw ToolError("Couldn't determine the frontmost app.") }
        return app
    }

    private static func isAlive(_ el: AXUIElement) -> Bool {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role) != .invalidUIElement
    }

    /// Queue-only: the element for an id. Stale ids (element destroyed and rebuilt, e.g. web
    /// content or a re-created view) are re-resolved by walking the app again and matching on
    /// role, label, identifier and position.
    private func element(_ id: String) throws -> AXUIElement {
        guard let e = registry.entries[id] else {
            throw ToolError("Unknown id \(id): no snapshot has listed it. Take an ax_snapshot (or use query) to get ids.")
        }
        if Self.isAlive(e.el) { return e.el }
        if let app = NSRunningApplication(processIdentifier: e.pid), !app.isTerminated {
            let appEl = AXUIElementCreateApplication(e.pid)
            AXUIElementSetMessagingTimeout(appEl, 0.5)
            let queries: [String?] = e.label.isEmpty ? [nil] : [nil, e.label.lowercased()]
            for q in queries {
                _ = try? buildSnapshot(appEl: appEl, app: app, maxElements: 400, query: q)
                if let now = registry.entries[id], Self.isAlive(now.el) {
                    LaunchLog.shared.event("ax_reresolve", ["id": id, "ok": true])
                    return now.el
                }
            }
        }
        LaunchLog.shared.event("ax_reresolve", ["id": id, "ok": false])
        let what = e.label.isEmpty ? e.role : "\(e.role) \"\(e.label)\""
        throw ToolError("\(id) (\(what)) is gone — its window or view closed or changed. Take a new ax_snapshot.")
    }

    private func pidOf(_ id: String) throws -> pid_t {
        let el = try element(id)
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return pid
    }

    private func describe(_ id: String) -> String {
        guard let e = registry.entries[id] else { return id }
        let label = e.label.isEmpty ? (e.caption ?? "") : e.label
        return label.isEmpty ? "\(id) \(e.role)" : "\(id) \(e.role) \"\(label)\""
    }

    // MARK: - Snapshot tool (text + OCR + marks + captions)

    private func snapshotTool(app: NSRunningApplication, maxElements: Int, query: String?, marked: Bool,
                              forceOCR: Bool, awaitCaptions: Bool) async throws -> ToolOutput {
        var meta = try await onAX { try self.snapshot(app: app, maxElements: maxElements, query: query) }

        // P3: icon captions. `look` waits for them (bounded); ax_snapshot runs them in the background
        // so the next snapshot has them.
        if captionsEnabled && !meta.uncaptioned.isEmpty {
            if awaitCaptions {
                let m = meta
                let caps = await withTimeout(seconds: 6) { await self.captionPass(m) } ?? [:]
                meta.applyCaptions(caps)
            } else {
                let m = meta
                Task.detached(priority: .utility) { _ = await self.captionPass(m) }
            }
        }

        var body = meta.body
        // P4: OCR fallback when the tree is thin, the query missed, or on request.
        let thin = meta.hasWindows && meta.contentCount < 3
        if forceOCR || thin || (query != nil && meta.queryMissed) {
            do {
                let (lines, shot) = try await OCR.readWindow(pid: app.processIdentifier)
                let r = OCR.render(lines, query: forceOCR || thin ? nil : query, toScreenshot: toScreenshot, max: 120)
                setOCRTargets(r.targets, pid: app.processIdentifier, lines: lines)
                if !r.text.isEmpty {
                    body.append("OCR text of window \"\(clean(shot.title, 60))\" (ax_press accepts t-ids):")
                    body += r.text
                } else if query != nil {
                    body.append("(OCR found no \"\(query!)\" in the front window either)")
                }
            } catch let e as ToolError {
                body.append("(OCR unavailable: \(e.message))")
            } catch {
                body.append("(OCR unavailable: \(error.localizedDescription))")
            }
        }

        var image: Data?
        if marked {
            if let driver {
                do {
                    let jpeg = try await driver.captureScreenshot()
                    let marks = meta.marks.compactMap { m -> Marks.Mark? in
                        guard let a = toScreenshot(CGPoint(x: m.frame.minX, y: m.frame.minY)),
                              let b = toScreenshot(CGPoint(x: m.frame.maxX - 0.5, y: m.frame.maxY - 0.5)) else { return nil }
                        return Marks.Mark(id: m.id, rect: CGRect(x: a.x, y: a.y, width: max(1, b.x - a.x), height: max(1, b.y - a.y)))
                    }
                    image = try Marks.draw(on: jpeg, marks: marks)
                    body.append("(screenshot attached: tag N marks element eN; \(marks.count) of the front window's controls are tagged)")
                } catch let e as ToolError {
                    body.append("(marked screenshot unavailable: \(e.message))")
                }
            } else {
                body.append("(marked screenshot unavailable in this context)")
            }
        }
        let text = (meta.header + body).joined(separator: "\n")
        return ToolOutput(text: text, imageJPEG: image)
    }

    private func withTimeout<T: Sendable>(seconds: Double, _ op: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await op() }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Crops the still-unlabeled icon buttons out of a window capture and names them (cache, then
    /// one Haiku call). Records captions in the registry. Returns id → caption.
    private func captionPass(_ meta: SnapshotMeta) async -> [String: String] {
        let pid = meta.pid
        let started = ocrLock.withLock { captioning.insert(pid).inserted }
        guard started else { return [:] }
        defer { _ = ocrLock.withLock { captioning.remove(pid) } }
        guard let shot = try? await WindowCapture.captureFront(pid: pid) else { return [:] }
        var items: [IconCaptions.Item] = []
        var frames: [String: CGRect] = [:]
        for u in meta.uncaptioned.prefix(IconCaptions.maxPerCall) {
            guard shot.frame.insetBy(dx: -1, dy: -1).contains(u.frame), let img = WindowCapture.crop(shot, global: u.frame) else { continue }
            items.append(IconCaptions.Item(id: u.id, image: img, identifier: u.identifier))
            frames[u.id] = u.frame
        }
        guard !items.isEmpty else { return [:] }
        let caps = await captions.captions(bundle: meta.bundle, appName: meta.appName, items: items)
        if !caps.isEmpty {
            _ = try? await onAX {
                for (id, c) in caps {
                    self.registry.setCaption(id, c) // "" = asked, no answer: don't ask again
                    if !c.isEmpty, let f = frames[id] { self.frameCaptions[AXTools.frameKey(pid, f)] = c }
                }
                if self.frameCaptions.count > 2000 { self.frameCaptions.removeAll() }
            }
        }
        return caps.filter { !$0.value.isEmpty }
    }

    static func frameKey(_ pid: pid_t, _ f: CGRect) -> String {
        "\(pid)|\(Int((f.minX / 4).rounded()))|\(Int((f.minY / 4).rounded()))|\(Int((f.width / 4).rounded()))|\(Int((f.height / 4).rounded()))"
    }

    // MARK: - OCR tool

    private func setOCRTargets(_ t: [String: CGPoint], pid: pid_t, lines: [OCR.Line]) {
        let texts = Dictionary(lines.map { ("\($0.center.x),\($0.center.y)", $0.text) }, uniquingKeysWith: { a, _ in a })
        ocrLock.withLock {
            ocrTargets = t.mapValues { (point: $0, pid: pid, text: texts["\($0.x),\($0.y)"] ?? "") }
        }
    }

    private func ocrTool(_ input: JSON) async throws -> ToolOutput {
        let query = input.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let q = (query?.isEmpty ?? true) ? nil : query
        if let r = input["region"] as? [Any], r.count == 4 {
            let v = r.compactMap { ($0 as? NSNumber)?.doubleValue }
            guard v.count == 4, v[2] > v[0], v[3] > v[1] else { throw ToolError("region must be [x0, y0, x1, y1] with x1 > x0 and y1 > y0.") }
            guard let driver else { throw ToolError("Region OCR isn't available here; use ocr with an app instead.") }
            let a = try driver.screenshotToGlobal(CGPoint(x: v[0], y: v[1]))
            let b = try driver.screenshotToGlobal(CGPoint(x: min(v[2], Double(driver.screenshotSize.width) - 0.01),
                                                          y: min(v[3], Double(driver.screenshotSize.height) - 0.01)))
            let lines = try await OCR.readRegion(CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y))
            let pid = SystemTools.frontmostTargetApp()?.processIdentifier ?? 0
            let r = OCR.render(lines, query: q, toScreenshot: toScreenshot)
            setOCRTargets(r.targets, pid: pid, lines: lines)
            let head = "OCR of region [\(v.map { String(Int($0)) }.joined(separator: ", "))]: \(r.targets.count) line\(r.targets.count == 1 ? "" : "s")" + (q.map { " containing \"\($0)\"" } ?? "")
            return .ok(([head] + (r.text.isEmpty ? ["(no text found)"] : r.text)).joined(separator: "\n"))
        }
        let app = try resolveApp(input.string("app"))
        let t0 = CFAbsoluteTimeGetCurrent()
        let (lines, shot) = try await OCR.readWindow(pid: app.processIdentifier)
        let r = OCR.render(lines, query: q, toScreenshot: toScreenshot)
        setOCRTargets(r.targets, pid: app.processIdentifier, lines: lines)
        LaunchLog.shared.event("ocr", ["app": app.bundleIdentifier ?? "?", "lines": lines.count, "ms": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)])
        let head = "OCR of \(app.localizedName ?? "app") window \"\(clean(shot.title, 60))\": \(r.targets.count) line\(r.targets.count == 1 ? "" : "s")" + (q.map { " containing \"\($0)\"" } ?? "") + " (ax_press accepts t-ids)"
        return .ok(([head] + (r.text.isEmpty ? ["(no text found)"] : r.text)).joined(separator: "\n"))
    }

    private func pressOCRTarget(_ id: String) async throws -> ToolOutput {
        guard let t = ocrLock.withLock({ ocrTargets[id] }) else {
            throw ToolError("Unknown text id \(id): run ocr (or ax_snapshot) again to get t-ids.")
        }
        guard let driver else { throw ToolError("Can't click here; use the computer tool's left_click at the line's @x,y.") }
        guard let p = toScreenshot(t.point) else { throw ToolError("\(id) is on another display; take a screenshot there first.") }
        if t.pid > 0, !Focus.isFrontmost(t.pid) { _ = await Focus.ensureFrontmost(pid: t.pid) }
        try Guards.shared.checkBeforeInput()
        _ = try await driver.run(name: "left_click", input: ["coordinate": [Double(p.x), Double(p.y)]])
        return .ok("Clicked \(id) \"\(clean(t.text, 60))\" at (\(Int(p.x.rounded())), \(Int(p.y.rounded()))).")
    }

    // MARK: - Snapshot

    private func snapshot(app: NSRunningApplication, maxElements: Int, query: String?) throws -> SnapshotMeta {
        let t0 = CFAbsoluteTimeGetCurrent()
        let pid = app.processIdentifier
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        let appName = app.localizedName ?? "pid \(pid)"
        let bundleID = app.bundleIdentifier ?? "?"

        // P6: Chromium / Electron build their AX tree only on request. AXManualAccessibility is
        // enough for current Chrome; AXEnhancedUserInterface (which upsets window managers and
        // animations) is only a fallback for browsers whose web area stays empty.
        let kind = AXTools.chromiumKind(app)
        var justEnabled = false
        if !chromiumSetup.contains(pid) {
            chromiumSetup.insert(pid)
            if let kind {
                AXSafe.set(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                if kind == .browser, !NSWorkspace.shared.isVoiceOverEnabled,
                   axBool(appEl, "AXEnhancedUserInterface") == true {
                    // Left on by an older SpaceLaunch: switch it back off.
                    AXSafe.set(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
                }
                justEnabled = true
            }
        }
        func looksEmpty(_ r: SnapshotResult) -> Bool {
            guard r.hasWindows else { return false }
            return kind == .browser ? (!r.incomplete && r.webContent < 2) : r.contentCount < 3
        }

        var result = try buildSnapshot(appEl: appEl, app: app, maxElements: maxElements, query: query)
        // Freshly enabled Chromium trees fill in asynchronously: retry briefly if it looks empty.
        var tries = 0
        while justEnabled && query == nil && looksEmpty(result) && tries < 3 {
            tries += 1
            Thread.sleep(forTimeInterval: 0.25)
            result = try buildSnapshot(appEl: appEl, app: app, maxElements: maxElements, query: query)
        }
        if kind == .browser, query == nil, looksEmpty(result), !enhancedTried.contains(pid) {
            enhancedTried.insert(pid)
            AXSafe.set(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            for _ in 0..<3 {
                Thread.sleep(forTimeInterval: 0.25)
                result = try buildSnapshot(appEl: appEl, app: app, maxElements: maxElements, query: query)
                if !looksEmpty(result) { break }
            }
            let helped = !looksEmpty(result)
            if !helped && !NSWorkspace.shared.isVoiceOverEnabled {
                AXSafe.set(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
            }
            LaunchLog.shared.event("ax_enhanced_fallback", ["app": bundleID, "helped": helped])
        }

        var header: [String] = ["app: \(appName) (\(bundleID)) pid \(pid)" + (app.isHidden ? " [hidden]" : "")]
        header.append(result.windowHeader)
        header.append("focused element: " + result.focusedLine)
        if let menu = result.menuHint { header.append(menu) }

        var body = result.lines
        var missed = false
        if let query {
            if body.isEmpty { body.append("(no elements match \"\(query)\" — try a shorter query or no query)"); missed = true }
        } else if !result.hasWindows {
            body.append(app.isHidden ? "(app is hidden — no visible windows)" : "(no visible windows — use open_app to bring one up, or menu_select)")
        } else if result.contentCount < 3 {
            body.append("(Accessibility tree is essentially empty: this UI is custom-drawn (game, canvas, or unsupported toolkit). OCR text follows if any; otherwise use a screenshot and computer clicks.)")
        }
        if let note = result.truncationNote { body.append(note) }

        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        lastSnapshotMs = ms
        LaunchLog.shared.event("ax_snapshot", [
            "app": bundleID, "ms": Int(ms), "visited": result.visited, "emitted": result.ids.count,
            "retries": tries, "query": query ?? "", "unlabeled": result.uncaptioned.count,
        ])
        return SnapshotMeta(pid: pid, bundle: bundleID, appName: appName, hasWindows: result.hasWindows,
                            contentCount: result.contentCount, queryMissed: missed, header: header, body: body,
                            marks: result.marks, uncaptioned: result.uncaptioned)
    }

    /// What a snapshot produced, for the async parts (OCR, marks, captions).
    struct SnapshotMeta {
        struct Unlabeled {
            let id: String
            let frame: CGRect        // global points
            let identifier: String?
            let line: Int            // index into body
            let prefix: Int          // characters of `indent id role` on that line
        }
        let pid: pid_t
        let bundle: String
        let appName: String
        let hasWindows: Bool
        let contentCount: Int
        let queryMissed: Bool
        let header: [String]
        var body: [String]
        let marks: [(id: String, frame: CGRect)]
        let uncaptioned: [Unlabeled]

        /// Writes captions into the already-rendered lines.
        mutating func applyCaptions(_ caps: [String: String]) {
            for u in uncaptioned {
                guard let c = caps[u.id], u.line < body.count else { continue }
                let line = body[u.line]
                guard line.count >= u.prefix else { continue }
                // Drop a role-description placeholder label if one was shown.
                var rest = String(line.dropFirst(u.prefix))
                if rest.hasPrefix(" \""), let end = rest.range(of: "\" (role)") { rest = String(rest[end.upperBound...]) }
                body[u.line] = String(line.prefix(u.prefix)) + " \"\(clean(c, 40))\" (icon)" + rest
            }
        }
    }

    private struct SnapshotResult {
        var lines: [String] = []
        var ids: [String: AXUIElement] = [:]
        var windowHeader = ""
        var focusedLine = "none"
        var menuHint: String?
        var truncationNote: String?
        var hasWindows = false
        var contentCount = 0 // emitted non-window elements
        var webContent = 0   // emitted elements inside web areas
        var incomplete = false // element cap or walk budget hit
        var visited = 0
        var marks: [(id: String, frame: CGRect)] = []
        var uncaptioned: [SnapshotMeta.Unlabeled] = []
    }

    private func buildSnapshot(appEl: AXUIElement, app: NSRunningApplication, maxElements: Int, query: String?) throws -> SnapshotResult {
        var out = SnapshotResult()
        let pid = app.processIdentifier
        let walker = AXWalker(maxElements: maxElements, query: query?.lowercased(),
                              visitCap: query == nil ? max(2500, maxElements * 12) : 8000,
                              budget: query == nil ? 1.2 : 2.0)

        // Top-level: open menus, focused window, other windows.
        let appAttrs = axMulti(appEl, [kAXFocusedWindowAttribute, kAXWindowsAttribute, kAXFocusedUIElementAttribute,
                                       kAXMenuBarAttribute, kAXChildrenAttribute])
        guard let appAttrs else {
            throw ToolError("\(app.localizedName ?? "The app") isn't responding to Accessibility requests (busy or hung). Try again shortly, or use a screenshot.")
        }
        let focusedWindow = asElement(appAttrs[0])
        var windows = (appAttrs[1] as? [AXUIElement]) ?? []
        let focusedEl = asElement(appAttrs[2])
        let menuBar = asElement(appAttrs[3])
        let appChildren = (appAttrs[4] as? [AXUIElement]) ?? []

        if let fw = focusedWindow {
            windows.removeAll { CFEqual($0, fw) }
            windows.insert(fw, at: 0)
        } else if windows.isEmpty {
            // Some apps (and accessory apps) list windows only as children.
            windows = appChildren.filter { axString($0, kAXRoleAttribute) == kAXWindowRole }
        }
        // Open context/pop-up menus hang off the application element.
        var roots: [AXUIElement] = []
        for c in appChildren where axString(c, kAXRoleAttribute) == kAXMenuRole { roots.append(c) }
        roots += windows
        // Marks go on the front-most things: open menus and the focused (else first) window.
        let markRootCount = roots.count - windows.count + (windows.isEmpty ? 0 : 1)

        let screens = AXTools.displayBounds()
        var windowTitles: [(String, Bool, AXUIElement)] = []
        var nodes: [(AXNode, Bool)] = []
        for (i, root) in roots.enumerated() {
            if axBool(root, kAXMinimizedAttribute) == true { continue } // hidden in the Dock
            guard let node = walker.build(root, depth: 0, clip: screens) else { continue }
            if node.role == kAXWindowRole {
                windowTitles.append((node.title, focusedWindow.map { CFEqual($0, root) } ?? false, root))
            }
            nodes.append((node, i < markRootCount))
        }
        out.visited = walker.visited
        out.hasWindows = !windowTitles.isEmpty

        // Render, assigning stable ids.
        registry.begin()
        let renderer = AXRenderer(maxElements: maxElements, query: query?.lowercased(), toScreenshot: toScreenshot, focused: focusedEl)
        renderer.assign = { [registry] n, keyLabel in
            registry.assign(el: n.el, pid: pid, key: AXRenderer.key(n, keyLabel), generic: keyLabel.isEmpty && n.identifier.isEmpty,
                            frame: n.frame, role: n.role, label: keyLabel)
        }
        renderer.captionTried = { [registry] id in registry.captionTried(id) }
        renderer.captionFor = { [registry] n in
            if let c = registry.caption(for: n.el), !c.isEmpty { return c }
            if let f = n.frame, let c = self.frameCaptions[AXTools.frameKey(pid, f)] { return c }
            if let ident = AXRenderer.usableIdentifier(n.identifier),
               let c = self.captions.cached(bundle: app.bundleIdentifier ?? "?", key: IconCaptions.identifierKey(ident)) { return c }
            return nil
        }
        for (node, markable) in nodes {
            renderer.markable = markable
            renderer.render(node, depth: 0, seen: [])
        }
        out.lines = renderer.lines
        out.ids = renderer.ids
        out.contentCount = renderer.contentCount
        out.webContent = renderer.webContent
        out.incomplete = renderer.capped || walker.budgetHit || walker.candidates >= maxElements
        out.marks = Array(renderer.marks.prefix(Marks.maxMarks))
        out.uncaptioned = renderer.uncaptioned

        // Header: windows.
        func windowLabel(_ w: (String, Bool, AXUIElement)) -> String {
            let id = renderer.ids.first(where: { CFEqual($0.value, w.2) })?.key
            return (id.map { "\($0) " } ?? "") + "\"\(clean(w.0, 60))\""
        }
        if let f = windowTitles.first(where: { $0.1 }) {
            let others = windowTitles.filter { !$0.1 }
            out.windowHeader = "focused window: \(windowLabel(f))" + (others.isEmpty ? "" : "; other windows: " + others.map(windowLabel).joined(separator: ", "))
        } else if !windowTitles.isEmpty {
            out.windowHeader = "focused window: none; windows: " + windowTitles.map(windowLabel).joined(separator: ", ")
        } else {
            out.windowHeader = "windows: none"
        }

        // Header: focused element.
        if let fe = focusedEl {
            if let id = renderer.focusedID {
                out.focusedLine = id
            } else {
                let role = axString(fe, kAXRoleAttribute) ?? "?"
                out.focusedLine = role == kAXApplicationRole ? "none" : "\(role) (not listed)"
            }
        }

        // Header: menu bar hint.
        if let mb = menuBar, let items = axChildren(mb) {
            let titles = items.dropFirst().compactMap { axString($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
            if !titles.isEmpty { out.menuHint = "menu bar: " + titles.joined(separator: ", ") + " (use menu_select)" }
        }

        if renderer.capped {
            out.truncationNote = "… stopped at \(maxElements) elements; \(query == nil ? "use query to find something specific or" : "") raise max_elements to see more."
        } else if walker.budgetHit {
            out.truncationNote = "… tree walk stopped early (size/time budget); use query to search deeper."
        }
        return out
    }

    /// Union-free list of active display rects in Quartz global coordinates.
    static func displayBounds() -> [CGRect] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(max(count, 1)))
        CGGetActiveDisplayList(count, &ids, &count)
        let rects = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        return rects.isEmpty ? [CGRect(x: -100_000, y: -100_000, width: 200_000, height: 200_000)] : rects
    }

    enum ChromiumKind { case browser, electron }

    /// Detects Chromium browsers and Electron/CEF apps by their bundled frameworks.
    static func chromiumKind(_ app: NSRunningApplication) -> ChromiumKind? {
        guard let url = app.bundleURL else { return nil }
        let fw = url.appendingPathComponent("Contents/Frameworks")
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: fw.path) else { return nil }
        if items.contains(where: { $0.hasPrefix("Electron Framework") || $0.hasPrefix("Chromium Embedded Framework") }) {
            return .electron
        }
        if items.contains(where: { $0.hasSuffix(" Framework.framework") && ($0.contains("Chrom") || $0.contains("Browser") || $0.contains("Edge") || $0.contains("Vivaldi") || $0.contains("Opera") || $0.contains("Arc")) }) {
            return .browser
        }
        return nil
    }

    // MARK: - Actions

    private func center(of id: String) throws -> CGPoint? {
        let el = try element(id)
        return frameOf(el).flatMap { $0.width > 0 && $0.height > 0 ? CGPoint(x: $0.midX, y: $0.midY) : nil }
    }

    private enum PressOutcome { case done(String), needsClick(String) }

    /// True if the element sits inside web content (Chrome/Safari/Electron page).
    private func isInWebArea(_ el: AXUIElement) -> Bool {
        var cur: AXUIElement? = el
        for _ in 0..<40 {
            guard let c = cur else { return false }
            let role = axString(c, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" { return true }
            if role == kAXWindowRole || role == kAXApplicationRole { return false }
            cur = asElement(axCopy(c, kAXParentAttribute))
        }
        return false
    }

    private func press(_ id: String, contextMenu: Bool) throws -> PressOutcome {
        let el = try element(id)
        let before = focusSignature()
        let actions = axActions(el)
        if contextMenu {
            guard actions.contains(kAXShowMenuAction) else {
                let at = frameOf(el).flatMap { toScreenshot(CGPoint(x: $0.midX, y: $0.midY)) }
                throw ToolError("\(describe(id)) has no context-menu action." + (at.map { " Right-click it with the computer tool at (\(Int($0.x.rounded())), \(Int($0.y.rounded())))." } ?? ""))
            }
            let err = AXSafe.perform(el, kAXShowMenuAction as CFString)
            guard err == .success || err == .cannotComplete else {
                throw ToolError("Opening the context menu of \(describe(id)) failed (AX error \(err.rawValue)).")
            }
            return .done("Opened the context menu of \(describe(id)); take an ax_snapshot to see its items." + changeNote(since: before))
        }
        // Never AXShowMenu here: on web links it opens the context menu instead of following them.
        let order = [kAXPressAction, kAXConfirmAction, kAXPickAction]
        var used: String?
        var busy = false
        /// An action that returned an error which doesn't prove it didn't run (e.g. kAXErrorFailure).
        var ambiguous: (String, AXError)?
        func definitelyNotRun(_ e: AXError) -> Bool {
            [.actionUnsupported, .attributeUnsupported, .illegalArgument, .invalidUIElement, .notImplemented, .noValue].contains(e)
        }
        for action in order where actions.contains(action) {
            let err = AXSafe.perform(el, action as CFString)
            if err == .success { used = action; break }
            // A modal (sheet, alert, save panel) blocks the app's reply: the action usually ran.
            if err == .cannotComplete { used = action; busy = true; break }
            if !definitelyNotRun(err) { ambiguous = (action, err); break }
        }
        if used == nil && ambiguous == nil && actions.isEmpty && !isInWebArea(el) {
            let err = AXSafe.perform(el, kAXPressAction as CFString)
            if err == .success || err == .cannotComplete { used = kAXPressAction }
            else if !definitelyNotRun(err) { ambiguous = (kAXPressAction, err) }
        }
        if used == nil, let (action, err) = ambiguous {
            // It may well have run: clicking now could press it twice. Let the model look first.
            let note = changeNote(since: before)
            if !note.isEmpty { used = action } else {
                throw ToolError("Tried \(action) on \(describe(id)) but the app answered with AX error \(err.rawValue); it may or may not have happened. Check with ax_snapshot or a screenshot before pressing again.")
            }
        }
        if used == nil {
            if isSettable(el, kAXSelectedAttribute),
                      AXSafe.set(el, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                return .done("Selected \(describe(id))." + changeNote(since: before))
            } else {
                return .needsClick("no press action; actions: \(actions.isEmpty ? "none" : actions.joined(separator: ", "))")
            }
        }
        let verb = used == kAXPressAction ? "Pressed" : "Performed \(used!) on"
        var pressPID: pid_t = 0
        AXUIElementGetPid(el, &pressPID)
        UndoLog.shared.notePress(label: describe(id), role: (axCopy(el, kAXRoleAttribute) as? String) ?? "", pid: pressPID)
        let busyNote = busy ? " (the app was slow to answer; it may have opened a dialog)" : ""
        return .done("\(verb) \(describe(id))\(busyNote)." + changeNote(since: before))
    }

    private static func fmt(_ r: CGRect?) -> String {
        guard let r else { return "none" }
        return "x=\(Int(r.minX)) y=\(Int(r.minY)) w=\(Int(r.width)) h=\(Int(r.height)) (points)"
    }

    /// A2: element without an AX press action: scroll it into view, re-read its frame and really
    /// click its center through the computer driver.
    private func clickFallback(_ id: String, why: String) async throws -> ToolOutput {
        let own = await isOwn(id)
        let info = try await onAX(main: own) { () -> (frame: CGRect?, window: CGRect?, pid: pid_t, desc: String, before: String) in
            let el = try self.element(id)
            var pid: pid_t = 0
            AXUIElementGetPid(el, &pid)
            if self.axActions(el).contains("AXScrollToVisible") {
                AXSafe.perform(el, "AXScrollToVisible" as CFString)
                Thread.sleep(forTimeInterval: 0.15)
            }
            let win = asElement(axCopy(el, kAXWindowAttribute)).flatMap(frameOf)
            return (frameOf(el), win, pid, self.describe(id), self.focusSignature())
        }
        guard let f = info.frame, f.width >= 1, f.height >= 1 else {
            throw ToolError("\(info.desc) can't be pressed (\(why)) and has no on-screen size (frame \(Self.fmt(info.frame))), so it can't be clicked either. It may be hidden or collapsed; take a new ax_snapshot.")
        }
        var visible = f
        if let w = info.window {
            visible = f.intersection(w)
            if visible.isNull || visible.width < 1 || visible.height < 1 {
                throw ToolError("\(info.desc) is scrolled out of its window (frame \(Self.fmt(f))). Scroll it into view, then try again.")
            }
        }
        let c = CGPoint(x: visible.midX, y: visible.midY)
        guard AXTools.displayBounds().contains(where: { $0.contains(c) }) else {
            throw ToolError("\(info.desc) is off screen (frame \(Self.fmt(f))). Scroll or move its window into view first.")
        }
        guard let driver else {
            let at = toScreenshot(c).map { " Click it with the computer tool at (\(Int($0.x.rounded())), \(Int($0.y.rounded())))." } ?? ""
            throw ToolError("\(info.desc) can't be pressed (\(why)).\(at)")
        }
        guard let p = toScreenshot(c) else {
            throw ToolError("\(info.desc) is on another display (frame \(Self.fmt(f))). Take a screenshot of that display first.")
        }
        if !Focus.isFrontmost(info.pid) { _ = await Focus.ensureFrontmost(pid: info.pid) }
        // Make sure nothing from another app covers it.
        let me = getpid()
        if let hit = try await onAX({ self.hitPID(at: c) }), hit != info.pid, hit != me {
            let name = NSRunningApplication(processIdentifier: hit)?.localizedName ?? "another app"
            throw ToolError("\(info.desc) is covered by \(name) at (\(Int(p.x.rounded())), \(Int(p.y.rounded()))). Bring its window forward (focus_window), then press again.")
        }
        try Guards.shared.checkBeforeInput()
        _ = try await driver.run(name: "left_click", input: ["coordinate": [Double(p.x), Double(p.y)]])
        let note = try await onAX { self.changeNote(since: info.before) }
        LaunchLog.shared.event("ax_press.click", ["id": id, "why": why])
        return .ok("Clicked \(info.desc) at (\(Int(p.x.rounded())), \(Int(p.y.rounded()))) (it has no accessibility press action, so this was a real click).\(note)")
    }

    private func hitPID(at p: CGPoint) -> pid_t? {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success, let el else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return pid > 0 ? pid : nil
    }

    private func setValue(_ id: String, _ text: String) throws -> String {
        let el = try element(id)
        AXSafe.set(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard isSettable(el, kAXValueAttribute) else {
            throw ToolError("\(describe(id))'s value isn't settable. Use ax_focus on it, then the computer tool's type action.")
        }
        // Numeric controls take numbers.
        var newValue: CFTypeRef = text as CFString
        if let current = axCopy(el, kAXValueAttribute), current is NSNumber, !(current is String),
           let d = Double(text.trimmingCharacters(in: .whitespaces)) {
            newValue = NSNumber(value: d)
        }
        let err = AXSafe.set(el, kAXValueAttribute as CFString, newValue)
        guard err == .success || err == .cannotComplete else {
            throw ToolError("Setting \(describe(id)) failed (AX error \(err.rawValue)). Use ax_focus, then the computer tool's type action.")
        }
        let readBack = axCopy(el, kAXValueAttribute).map(valueString) ?? ""
        let expected = (newValue as? NSNumber).map { valueString($0) } ?? text
        if readBack == expected {
            return "Set \(describe(id)) to \"\(clean(text, 80))\"."
        }
        return "Set \(describe(id)), but it now reads \"\(clean(readBack, 80))\" (the app may have reformatted or rejected it; if it didn't take, use ax_focus + type)."
    }

    private func focus(_ id: String) throws -> String {
        let el = try element(id)
        let role = axString(el, kAXRoleAttribute) ?? ""
        if role == kAXWindowRole {
            AXSafe.set(el, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXSafe.perform(el, kAXRaiseAction as CFString)
            return "Raised window \(describe(id))."
        }
        if let win = asElement(axCopy(el, kAXWindowAttribute)) {
            AXSafe.set(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXSafe.perform(win, kAXRaiseAction as CFString)
        }
        let err = AXSafe.set(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if err != .success && err != .cannotComplete {
            if axBool(el, kAXFocusedAttribute) == true { return "Focused \(describe(id))." }
            throw ToolError("\(describe(id)) can't take focus (AX error \(err.rawValue)). Click it instead (ax_press or a computer click).")
        }
        return "Focused \(describe(id))."
    }

    // MARK: - Menus

    /// Normalizes a menu title for matching: lowercase, "..." == "…", trailing ellipsis dropped.
    static func normalizeMenuTitle(_ s: String) -> String {
        var t = s.lowercased().replacingOccurrences(of: "…", with: "...").trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix(".") { t.removeLast() }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Index of the best match for `query` in `titles`: exact (normalized) first, then prefix.
    static func menuMatchIndex(_ query: String, in titles: [String]) -> Int? {
        let q = normalizeMenuTitle(query)
        guard !q.isEmpty else { return nil }
        let norm = titles.map(normalizeMenuTitle)
        if let i = norm.firstIndex(of: q) { return i }
        return norm.firstIndex(where: { !$0.isEmpty && $0.hasPrefix(q) })
    }

    private struct MenuItem { let el: AXUIElement; let title: String; let enabled: Bool }

    private func menuItems(_ container: AXUIElement) -> [MenuItem] {
        (axChildren(container) ?? []).compactMap { el in
            guard let v = axMulti(el, [kAXTitleAttribute, kAXEnabledAttribute]) else { return nil }
            let title = (v[0] as? String) ?? ""
            if title.isEmpty { return nil } // separators
            return MenuItem(el: el, title: title, enabled: (v[1] as? Bool) ?? true)
        }
    }

    private func submenu(of item: AXUIElement) -> AXUIElement? {
        (axChildren(item) ?? []).first { axString($0, kAXRoleAttribute) == kAXMenuRole }
    }

    /// The app is already frontmost (run() ensures it via Focus.ensureFrontmost).
    private func menuSelect(app: NSRunningApplication, path: [String]) throws -> String {
        let pid = app.processIdentifier
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        let appName = app.localizedName ?? "the app"

        guard let bar = asElement(axCopy(appEl, kAXMenuBarAttribute)) else {
            throw ToolError("\(appName) has no accessible menu bar.")
        }
        let before = focusSignature()

        var container = bar
        var openedTop: AXUIElement? // top-level menu-bar item we opened (to close on a miss)
        var trail: [String] = []
        var trailItems: [AXUIElement] = []

        func closeOpened() {
            guard let top = openedTop else { return }
            if let m = submenu(of: top) { AXSafe.perform(m, kAXCancelAction as CFString) }
        }
        /// Opens a menu item (menu-bar item or submenu parent) so lazily built menus populate.
        func open(_ item: AXUIElement, isTop: Bool) {
            AXSafe.perform(item, kAXPressAction as CFString)
            if isTop { openedTop = item }
            Thread.sleep(forTimeInterval: 0.08)
        }

        for (level, query) in path.enumerated() {
            var items = menuItems(container)
            var parentItem: AXUIElement?
            if level > 0 { parentItem = trailItems.last }

            // Lazily built menu: open it to populate.
            if items.isEmpty, level > 0, let parent = parentItem {
                if openedTop == nil, let top = trailItems.first { open(top, isTop: true) }
                if level > 1 { open(parent, isTop: false) }
                if let m = submenu(of: parent) { container = m }
                items = menuItems(container)
            }

            guard let idx = AXTools.menuMatchIndex(query, in: items.map(\.title)) else {
                closeOpened()
                let place = trail.isEmpty ? "the menu bar" : trail.joined(separator: " › ")
                let avail = items.prefix(60).map(\.title).joined(separator: ", ")
                throw ToolError("No menu item \"\(query)\" in \(place) of \(appName). Available: \(avail.isEmpty ? "(none)" : avail)")
            }
            var item = items[idx]
            trail.append(item.title)
            trailItems.append(item.el)

            if level == path.count - 1 {
                // Closed menus may hold stale enabled state: open the top menu to revalidate.
                if !item.enabled && openedTop == nil, level > 0, let top = trailItems.first {
                    open(top, isTop: true)
                    item = MenuItem(el: item.el, title: item.title, enabled: axBool(item.el, kAXEnabledAttribute) ?? false)
                }
                if !item.enabled {
                    closeOpened()
                    throw ToolError("\(trail.joined(separator: " › ")) is disabled in \(appName) right now.")
                }
                let err = AXSafe.perform(item.el, kAXPressAction as CFString)
                if err != .success && err != .cannotComplete {
                    closeOpened()
                    throw ToolError("Couldn't press \(trail.joined(separator: " › ")) (AX error \(err.rawValue)).")
                }
                return "Selected \(trail.joined(separator: " › ")) in \(appName)." + changeNote(since: before)
            }

            guard let sub = submenu(of: item.el) else {
                closeOpened()
                throw ToolError("\(trail.joined(separator: " › ")) has no submenu, so \"\(path[level + 1])\" can't be under it.")
            }
            container = sub
        }
        return "Nothing selected."
    }

    // MARK: - Change detection

    /// "App — window title" of whatever is frontmost right now.
    private func focusSignature() -> String {
        guard let front = NSWorkspace.shared.frontmostApplication else { return "" }
        let el = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(el, 0.25)
        var title = ""
        if let w = asElement(axCopy(el, kAXFocusedWindowAttribute)) { title = axString(w, kAXTitleAttribute) ?? "" }
        return "\(front.localizedName ?? "?") — \"\(clean(title, 80))\""
    }

    /// Polls briefly for a focused-window change after an action.
    private func changeNote(since before: String) -> String {
        for delay in [0.08, 0.12] {
            Thread.sleep(forTimeInterval: delay)
            let now = focusSignature()
            if now != before && !now.isEmpty { return " Focused window is now \(now)." }
        }
        return ""
    }

    fileprivate func axActions(_ el: AXUIElement) -> [String] { ApplicationServices_axActions(el) }

    // MARK: - Test hooks

    /// The element currently registered for an id (nil if unknown). For self-tests.
    func testElement(_ id: String) async -> AXUIElement? {
        try? await onAX { self.registry.entries[id]?.el }
    }
}

// MARK: - Stable ids (A3)

private struct ElementRef: Hashable {
    let el: AXUIElement
    static func == (a: ElementRef, b: ElementRef) -> Bool { CFEqual(a.el, b.el) }
    func hash(into h: inout Hasher) { h.combine(CFHash(el)) }
}

/// Keeps the same id for the same element across snapshots: first by AX object identity, then
/// (for rebuilt elements: web content, re-created views) by (pid, role, subrole, identifier, label)
/// plus the nearest previous position. Queue-confined.
private final class IDRegistry {
    struct Entry {
        var el: AXUIElement
        var pid: pid_t
        var key: String
        var frame: CGRect?
        var role: String
        var label: String
        var seq: Int
        var caption: String?
    }

    private(set) var entries: [String: Entry] = [:]
    private var byElement: [ElementRef: String] = [:]
    private var byKey: [String: [String]] = [:]
    private var claimed: Set<String> = []
    private var nextID = 1
    private var seq = 0

    func begin() { seq += 1; claimed = [] }

    /// nil: never captioned; "": asked, no answer; else the caption.
    func caption(for el: AXUIElement) -> String? {
        byElement[ElementRef(el: el)].flatMap { entries[$0]?.caption }
    }

    func captionTried(_ id: String) -> Bool { entries[id]?.caption != nil }

    func setCaption(_ id: String, _ c: String) { entries[id]?.caption = c }

    private static func distance(_ a: CGRect?, _ b: CGRect?) -> CGFloat {
        guard let a, let b else { return (a == nil && b == nil) ? 0 : .greatestFiniteMagnitude }
        return hypot(a.midX - b.midX, a.midY - b.midY) + abs(a.width - b.width) + abs(a.height - b.height)
    }

    func assign(el: AXUIElement, pid: pid_t, key rawKey: String, generic: Bool, frame: CGRect?, role: String, label: String) -> String {
        let key = "\(pid)|" + rawKey
        let ref = ElementRef(el: el)
        if let id = byElement[ref], !claimed.contains(id), var e = entries[id] {
            if e.key != key {
                byKey[e.key]?.removeAll { $0 == id }
                byKey[key, default: []].append(id)
                e.key = key
            }
            e.frame = frame; e.seq = seq; e.label = label; e.role = role
            entries[id] = e
            claimed.insert(id)
            return id
        }
        if let cands = byKey[key] {
            let open = cands.filter { !claimed.contains($0) }
            var best: (id: String, d: CGFloat)?
            for id in open {
                guard let e = entries[id] else { continue }
                let d = Self.distance(e.frame, frame)
                if best == nil || d < best!.d { best = (id, d) }
            }
            if let best, best.d <= (generic ? 24 : 80) || (!generic && cands.count == 1), var e = entries[best.id] {
                byElement.removeValue(forKey: ElementRef(el: e.el))
                e.el = el; e.frame = frame; e.seq = seq; e.label = label; e.role = role
                entries[best.id] = e
                byElement[ref] = best.id
                claimed.insert(best.id)
                return best.id
            }
        }
        let id = "e\(nextID)"
        nextID += 1
        entries[id] = Entry(el: el, pid: pid, key: key, frame: frame, role: role, label: label, seq: seq)
        byElement[ref] = id
        byKey[key, default: []].append(id)
        claimed.insert(id)
        prune()
        return id
    }

    private func prune() {
        guard entries.count > 2500 else { return }
        let old = entries.sorted { $0.value.seq < $1.value.seq }.prefix(entries.count - 1500)
        for (id, e) in old where !claimed.contains(id) {
            entries.removeValue(forKey: id)
            byElement.removeValue(forKey: ElementRef(el: e.el))
            byKey[e.key]?.removeAll { $0 == id }
            if byKey[e.key]?.isEmpty == true { byKey.removeValue(forKey: e.key) }
        }
    }
}

// MARK: - Tree walking

private let snapshotAttributes: [String] = [
    kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
    kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute,
    kAXSelectedAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute, kAXIdentifierAttribute,
]
private let snapshotAttributesCF = snapshotAttributes as CFArray

private final class AXNode {
    let el: AXUIElement
    var role = "", subrole = "", title = "", desc = "", placeholder = "", help = "", identifier = ""
    var value: AnyObject?
    var enabled = true, focused = false, selected = false
    var frame: CGRect?
    var url: String?
    var children: [AXNode] = []
    init(_ el: AXUIElement) { self.el = el }
}

/// Roles that are worth listing even without a label: Claude can act on them.
private let actionableRoles: Set<String> = [
    kAXButtonRole, kAXTextFieldRole, kAXTextAreaRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
    kAXComboBoxRole, kAXMenuButtonRole, "AXLink", kAXSliderRole, kAXIncrementorRole, kAXDisclosureTriangleRole,
    kAXColorWellRole, "AXDateField", "AXTimeField", kAXMenuItemRole, "AXTab", "AXDockItem", "AXSearchField", "AXSegment",
    "AXToggle", "AXSwitch", "AXStepper",
]
/// Icon-style controls worth captioning when they have no label at all.
private let captionableRoles: Set<String> = [
    kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole, "AXLink",
    "AXToggle", "AXSwitch", "AXSegment", "AXTab", kAXMenuItemRole,
]
/// Text-bearing items that are listed when they have a label (own or from their children).
private let itemRoles: Set<String> = [kAXRowRole, kAXCellRole, "AXHeading", "AXOutlineRow"]
/// Informative indicators listed when they carry a value or label.
private let indicatorRoles: Set<String> = [kAXProgressIndicatorRole, "AXLevelIndicator", kAXValueIndicatorRole, "AXBusyIndicator", "AXRelevanceIndicator"]
/// Containers printed as headers.
private let containerRoles: Set<String> = [kAXWindowRole, kAXSheetRole, kAXDrawerRole, "AXPopover", kAXMenuRole, "AXWebArea"]
/// Subtrees that never hold anything useful.
private let skippedRoles: Set<String> = [kAXScrollBarRole, kAXGrowAreaRole, kAXSplitterRole, kAXMenuBarRole, kAXRulerRole, "AXRulerMarker"]
/// Roles that clip their descendants' visibility.
private let clippingRoles: Set<String> = [kAXWindowRole, kAXScrollAreaRole, "AXWebArea", kAXSheetRole]

private final class AXWalker {
    let maxElements: Int
    let query: String?
    let visitCap: Int
    let deadline: CFAbsoluteTime
    var visited = 0
    var candidates = 0
    var budgetHit = false

    init(maxElements: Int, query: String?, visitCap: Int, budget: Double) {
        self.maxElements = maxElements
        self.query = query
        self.visitCap = visitCap
        self.deadline = CFAbsoluteTimeGetCurrent() + budget
    }

    private var full: Bool { candidates >= maxElements + maxElements / 4 + 10 }

    /// Builds a pruned node tree. `clip` holds the rects an element must intersect to count as visible.
    func build(_ el: AXUIElement, depth: Int, clip: [CGRect]) -> AXNode? {
        if full { return nil }
        if visited >= visitCap || CFAbsoluteTimeGetCurrent() > deadline { budgetHit = true; return nil }
        visited += 1

        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, snapshotAttributesCF, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
              let v = raw as? [AnyObject], v.count == snapshotAttributes.count
        else { return nil }

        let n = AXNode(el)
        n.role = str(v[0]); n.subrole = str(v[1]); n.title = str(v[2]); n.desc = str(v[3])
        n.value = isErr(v[4]) ? nil : v[4]
        n.enabled = (v[5] as? Bool) ?? true
        n.focused = (v[6] as? Bool) ?? false
        n.selected = (v[10] as? Bool) ?? false
        n.placeholder = str(v[11])
        n.help = str(v[12])
        n.identifier = str(v[13])
        if skippedRoles.contains(n.role) { return nil }

        var pos = CGPoint.zero, size = CGSize.zero
        let hasPos = point(v[7], &pos), hasSize = sizeOf(v[8], &size)
        var childClip = clip
        if hasPos && hasSize {
            let f = CGRect(origin: pos, size: size)
            n.frame = f
            if f.width > 0 && f.height > 0 {
                // Offscreen (or scrolled out of its container): drop the whole subtree.
                if !clip.contains(where: { $0.intersects(f) }) { return nil }
                if clippingRoles.contains(n.role) {
                    childClip = clip.compactMap { let r = $0.intersection(f); return r.isNull || r.isEmpty ? nil : r }
                }
            }
        }
        if n.role == "AXWebArea" { n.url = (axCopy(el, kAXURLAttribute) as? URL)?.absoluteString }
        if isCandidate(n) { candidates += 1 }

        guard depth < 25 else { return n }
        var kids = (v[9] as? [AXUIElement]) ?? []
        if n.role == kAXTableRole || n.role == kAXOutlineRole,
           let rows = axCopy(el, kAXVisibleRowsAttribute) as? [AXUIElement] {
            kids = rows
        }
        for k in kids {
            if full || budgetHit { break }
            if let c = build(k, depth: depth + 1, clip: childClip) { n.children.append(c) }
        }
        return n
    }

    private func isCandidate(_ n: AXNode) -> Bool {
        if let q = query { return AXRenderer.matches(n, q) }
        if actionableRoles.contains(n.role) || containerRoles.contains(n.role) { return true }
        if n.role == kAXStaticTextRole { return !(AXRenderer.text(of: n)).isEmpty }
        if n.role == kAXImageRole { return !n.title.isEmpty || !n.desc.isEmpty }
        return itemRoles.contains(n.role)
    }
}

// MARK: - Rendering

private final class AXRenderer {
    let maxElements: Int
    let query: String?
    let toScreenshot: (CGPoint) -> CGPoint?
    let focusedEl: AXUIElement?
    /// Gives the element its (stable) id. `keyLabel` is the label before captions/role descriptions.
    var assign: (AXNode, String) -> String = { _, _ in "e0" }
    /// A known icon caption for an unlabeled element.
    var captionFor: (AXNode) -> String? = { _ in nil }
    /// Whether captioning was already attempted for an id.
    var captionTried: (String) -> Bool = { _ in false }
    /// Whether elements rendered now belong to the front-most window/menu (set-of-marks).
    var markable = false

    var lines: [String] = []
    var ids: [String: AXUIElement] = [:]
    var focusedID: String?
    var contentCount = 0
    var webContent = 0
    var capped = false
    var marks: [(id: String, frame: CGRect)] = []
    var uncaptioned: [AXTools.SnapshotMeta.Unlabeled] = []
    private var inWeb = false

    init(maxElements: Int, query: String?, toScreenshot: @escaping (CGPoint) -> CGPoint?, focused: AXUIElement?) {
        self.maxElements = maxElements
        self.query = query
        self.toScreenshot = toScreenshot
        self.focusedEl = focused
    }

    static func text(of n: AXNode) -> String {
        if n.role == kAXStaticTextRole {
            if let s = n.value.map(valueString), !s.isEmpty { return s }
        }
        return !n.title.isEmpty ? n.title : n.desc
    }

    static func matches(_ n: AXNode, _ q: String) -> Bool {
        if n.role.lowercased().contains(q) || n.subrole.lowercased().contains(q) { return true }
        if n.title.lowercased().contains(q) || n.desc.lowercased().contains(q) || n.placeholder.lowercased().contains(q) { return true }
        if n.help.lowercased().contains(q) { return true }
        if !n.identifier.isEmpty, n.identifier.lowercased().contains(q) || humanize(n.identifier).contains(q) { return true }
        if let v = n.value.map(valueString), v.lowercased().contains(q) { return true }
        return false
    }

    static func key(_ n: AXNode, _ keyLabel: String) -> String {
        "\(n.role)|\(n.subrole)|\(n.identifier)|\(keyLabel)"
    }

    /// An AXIdentifier worth showing: not AppKit's auto-generated `_NS:123`, numbers or UUIDs.
    static func usableIdentifier(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count >= 3, t.count <= 60, !t.hasPrefix("_NS:"), !t.hasPrefix("NS"), t.contains(where: \.isLetter) else { return nil }
        let hexish = t.filter { $0.isHexDigit || $0 == "-" }.count
        if hexish == t.count && t.count >= 16 { return nil } // UUID / hash
        let digits = t.filter(\.isNumber).count
        if digits * 2 > t.count { return nil }
        return t
    }

    /// "sketchButton" / "sketch_button" / "toolbar.sketch" → "sketch button" / "toolbar sketch".
    static func humanize(_ s: String) -> String {
        var out = ""
        var prev: Character?
        for ch in s {
            if ch == "_" || ch == "-" || ch == "." || ch == ":" || ch == "/" {
                if !out.hasSuffix(" ") { out.append(" ") }
            } else if ch.isUppercase, let p = prev, p.isLowercase || p.isNumber {
                out.append(" "); out.append(ch)
            } else {
                out.append(ch)
            }
            prev = ch
        }
        return out.lowercased().split(separator: " ").joined(separator: " ")
    }

    /// Text gathered from descendants, for unlabeled buttons, links, rows and cells.
    /// Image descriptions ("folder") are used only when there is no real text (`fromImages`).
    private func descendantText(_ n: AXNode) -> (parts: [String], fromImages: Bool) {
        var texts: [String] = [], images: [String] = []
        var budget = 80
        func walk(_ n: AXNode) {
            for c in n.children where budget > 0 && texts.count < 6 {
                switch c.role {
                case kAXStaticTextRole, kAXTextFieldRole:
                    let t = clean(c.role == kAXStaticTextRole ? AXRenderer.text(of: c) : (c.value.map(valueString) ?? c.title), 80)
                    if !t.isEmpty && !texts.contains(t) { texts.append(t); budget -= t.count }
                case kAXImageRole:
                    let t = clean(c.desc.isEmpty ? c.title : c.desc, 40)
                    if !t.isEmpty && images.count < 2 && !images.contains(t) { images.append(t) }
                default: break
                }
                walk(c)
            }
        }
        walk(n)
        return texts.isEmpty ? (images, true) : (texts, false)
    }

    private func emit(_ n: AXNode, depth: Int, label: String, keyLabel: String, source: String?) -> String? {
        if ids.count >= maxElements { capped = true; return nil }
        let id = assign(n, keyLabel)
        ids[id] = n.el
        if n.role != kAXWindowRole { contentCount += 1 }
        if inWeb && n.role != "AXWebArea" { webContent += 1 }
        if let f = focusedEl, focusedID == nil, CFEqual(f, n.el) { focusedID = id }

        var s = String(repeating: "  ", count: min(depth, 12)) + id + " " + roleName(n)
        let prefix = s.count
        if !label.isEmpty { s += " \"\(label)\"" }
        if let source, !label.isEmpty { s += " (\(source))" }

        // Value / state.
        var flags: [String] = []
        switch n.role {
        case kAXCheckBoxRole, "AXSwitch", "AXToggle":
            if let num = n.value as? NSNumber { if num.intValue == 1 { flags.append("checked") } else if num.intValue == 2 { flags.append("mixed") } }
        case kAXRadioButtonRole:
            if let num = n.value as? NSNumber, num.intValue == 1 { flags.append("selected") }
        case kAXDisclosureTriangleRole:
            if let num = n.value as? NSNumber { flags.append(num.intValue == 1 ? "expanded" : "collapsed") }
        case kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField", "AXDateField", "AXTimeField":
            if n.subrole == kAXSecureTextFieldSubrole { flags.append("secure") }
            else {
                let v = n.value.map(valueString) ?? ""
                if !v.isEmpty { s += " value=\"\(clean(v, 80))\"" }
                else if !n.placeholder.isEmpty && n.placeholder != label { s += " placeholder=\"\(clean(n.placeholder, 50))\"" }
            }
        case kAXPopUpButtonRole, kAXMenuButtonRole, kAXSliderRole, kAXIncrementorRole, kAXProgressIndicatorRole, "AXLevelIndicator", kAXValueIndicatorRole:
            if let v = n.value.map(valueString), !v.isEmpty, v != label { s += " value=\"\(clean(v, 80))\"" }
        case "AXWebArea":
            if let u = n.url { s += " url=\(clean(u, 80))" }
        default: break
        }

        let hasFrame = n.frame.map { $0.width > 0 && $0.height > 0 } ?? false
        if n.role != kAXWindowRole && !containerRoles.contains(n.role), hasFrame, let f = n.frame,
           let p = toScreenshot(CGPoint(x: f.midX, y: f.midY)) {
            s += " @\(Int(p.x.rounded())),\(Int(p.y.rounded()))"
        }
        if !n.enabled && (actionableRoles.contains(n.role) || itemRoles.contains(n.role)) { flags.append("disabled") }
        if n.focused { flags.append("focused") }
        if n.selected && !flags.contains("selected") { flags.append("selected") }
        if !flags.isEmpty { s += " " + flags.map { "[\($0)]" }.joined(separator: " ") }

        // Set-of-marks and captioning bookkeeping.
        if markable, hasFrame, let f = n.frame, actionableRoles.contains(n.role) || itemRoles.contains(n.role) {
            marks.append((id, f))
        }
        let titleBarButton = [kAXCloseButtonSubrole, kAXMinimizeButtonSubrole, kAXZoomButtonSubrole, kAXFullScreenButtonSubrole].contains(n.subrole)
        if keyLabel.isEmpty, source != "icon", !titleBarButton, !captionTried(id), captionableRoles.contains(n.role), hasFrame, let f = n.frame,
           f.width >= 6, f.height >= 6, f.width <= 120, f.height <= 120 {
            uncaptioned.append(.init(id: id, frame: f, identifier: AXRenderer.usableIdentifier(n.identifier),
                                     line: lines.count, prefix: prefix))
        }
        lines.append(s)
        return id
    }

    private func roleName(_ n: AXNode) -> String {
        let short: [String: String] = [
            kAXCloseButtonSubrole: "close", kAXMinimizeButtonSubrole: "minimize", kAXZoomButtonSubrole: "zoom",
            kAXFullScreenButtonSubrole: "fullscreen", kAXSearchFieldSubrole: "search", kAXSecureTextFieldSubrole: "secure",
            "AXTabButton": "tab", "AXSwitch": "switch", "AXToggle": "toggle", kAXSortButtonSubrole: "sort",
            kAXDialogSubrole: "dialog", kAXSystemDialogSubrole: "dialog", kAXFloatingWindowSubrole: "floating",
        ]
        if let s = short[n.subrole], s != "secure" { return "\(n.role):\(s)" }
        return n.role
    }

    /// A role description that says more than the role itself ("toggle button" for AXButton).
    private func informativeRoleDescription(_ n: AXNode) -> String? {
        guard let rd = axString(n.el, kAXRoleDescriptionAttribute)?.trimmingCharacters(in: .whitespaces), !rd.isEmpty else { return nil }
        let squashed = rd.lowercased().replacingOccurrences(of: " ", with: "")
        let roleWord = n.role.hasPrefix("AX") ? String(n.role.dropFirst(2)).lowercased() : n.role.lowercased()
        if squashed == roleWord || squashed == "button" { return nil }
        return clean(rd, 40)
    }

    /// `inItem`: inside a listed row/cell/button/link, whose icons are noise.
    func render(_ n: AXNode, depth: Int, seen: Set<String>, inItem: Bool = false) {
        if capped { return }
        var inItem = inItem
        var seen = seen
        var childDepth = depth

        var label = clean(n.role == kAXStaticTextRole ? AXRenderer.text(of: n) : (n.title.isEmpty ? n.desc : n.title), 80)
        var source: String?
        var show = false
        let role = n.role
        let zero = n.frame.map { $0.width <= 0 || $0.height <= 0 } ?? false
        let known = { (s: String) in seen.contains(s.lowercased()) }

        if containerRoles.contains(role) {
            show = role != kAXMenuRole || !n.children.isEmpty
        } else if role == kAXTextFieldRole, !n.focused, let v = n.value.map(valueString), !v.isEmpty, known(clean(v, 80)) {
            show = false // e.g. Finder's file-name field: its row already shows the text
        } else if actionableRoles.contains(role) || itemRoles.contains(role) {
            show = !zero
        } else if role == kAXStaticTextRole {
            show = !label.isEmpty && !zero && !known(label)
        } else if role == kAXImageRole {
            show = !inItem && !label.isEmpty && !zero && !known(label) && !["image", "icon"].contains(label.lowercased())
        } else if indicatorRoles.contains(role) {
            show = !zero && (!label.isEmpty || n.value != nil)
        } else if [kAXTableRole, kAXOutlineRole, kAXListRole, kAXBrowserRole, kAXGroupRole, kAXTabGroupRole, kAXRadioGroupRole].contains(role)
                    || role == "AXCollection" || role == "AXGrid" {
            // Layout containers: listed only when they carry a title of their own.
            label = clean(n.title, 80)
            show = !label.isEmpty && !zero && !known(label)
        } else if role == kAXSplitGroupRole || role == kAXScrollAreaRole || role == kAXLayoutAreaRole || role == kAXLayoutItemRole
                    || role == kAXToolbarRole || role == kAXUnknownRole || role == kAXMatteRole || role.isEmpty {
            show = false
        } else {
            // Anything else is informative only when labeled.
            show = !label.isEmpty && !zero && !known(label)
        }

        let labelable = actionableRoles.contains(role) || itemRoles.contains(role)
        // Unlabeled buttons/links/rows/cells borrow their children's text (a tooltip beats an
        // image's generic description).
        if show && label.isEmpty && !n.children.isEmpty && labelable {
            let (parts, fromImages) = descendantText(n)
            if role == kAXCellRole && !parts.isEmpty && parts.allSatisfy(known) {
                show = false // its row already shows this text
            } else if !(fromImages && !n.help.isEmpty) {
                label = clean(parts.joined(separator: " · "), 80)
                for p in parts { seen.insert(p.lowercased()) }
            }
        }
        // P1: tooltip (AXHelp), then a meaningful AXIdentifier.
        if show && labelable {
            let help = clean(n.help, 80)
            if label.isEmpty && !help.isEmpty {
                label = help; source = "help"
            } else if !label.isEmpty && label.count <= 2 && !label.contains(where: \.isLetter) && help.count > label.count + 2 {
                label = help; source = "help" // "+" → "New Note"
            }
            if label.isEmpty, let ident = AXRenderer.usableIdentifier(n.identifier) {
                label = AXRenderer.humanize(ident); source = "id"
            }
        }
        let keyLabel = label
        // Still nothing: a known icon caption (P3), else an informative role description.
        if show && label.isEmpty && actionableRoles.contains(role) {
            if let cap = captionFor(n) {
                label = clean(cap, 40); source = "icon"
            } else if captionableRoles.contains(role), n.subrole.isEmpty || n.subrole == "AXToggle" || n.subrole == "AXSwitch",
                      let rd = informativeRoleDescription(n) {
                label = rd; source = "role"
            }
        }
        if show && itemRoles.contains(role) && label.isEmpty && !n.selected {
            show = false // unlabeled, unselected row/cell: just descend
        }

        if show {
            if let q = query {
                // Search mode: flat list of matching elements (same labels and dedupe as the full view).
                if label.lowercased().contains(q) || AXRenderer.matches(n, q) {
                    guard emit(n, depth: 0, label: label, keyLabel: keyLabel, source: source) != nil else { return }
                }
            } else {
                guard emit(n, depth: depth, label: label, keyLabel: keyLabel, source: source) != nil else { return }
                childDepth = depth + 1
            }
            if !label.isEmpty { seen.insert(label.lowercased()) }
            if itemRoles.contains(role) || actionableRoles.contains(role) { inItem = true }
        }
        let wasWeb = inWeb
        if role == "AXWebArea" { inWeb = true }
        for c in n.children {
            if capped { break }
            render(c, depth: childDepth, seen: seen, inItem: inItem)
        }
        inWeb = wasWeb
    }
}

// MARK: - AX helpers

private func isErr(_ v: AnyObject) -> Bool {
    CFGetTypeID(v) == AXValueGetTypeID() && AXValueGetType(unsafeBitCast(v, to: AXValue.self)) == .axError
}

private func str(_ v: AnyObject) -> String {
    if let s = v as? String { return s }
    if let a = v as? NSAttributedString { return a.string }
    return ""
}

private func point(_ v: AnyObject, _ out: inout CGPoint) -> Bool {
    guard CFGetTypeID(v) == AXValueGetTypeID() else { return false }
    let av = unsafeBitCast(v, to: AXValue.self)
    return AXValueGetType(av) == .cgPoint && AXValueGetValue(av, .cgPoint, &out)
}

private func sizeOf(_ v: AnyObject, _ out: inout CGSize) -> Bool {
    guard CFGetTypeID(v) == AXValueGetTypeID() else { return false }
    let av = unsafeBitCast(v, to: AXValue.self)
    return AXValueGetType(av) == .cgSize && AXValueGetValue(av, .cgSize, &out)
}

private func axCopy(_ el: AXUIElement, _ attr: String) -> AnyObject? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v else { return nil }
    return v
}

private func axString(_ el: AXUIElement, _ attr: String) -> String? { axCopy(el, attr) as? String }
private func axBool(_ el: AXUIElement, _ attr: String) -> Bool? { axCopy(el, attr) as? Bool }
private func axChildren(_ el: AXUIElement) -> [AXUIElement]? { axCopy(el, kAXChildrenAttribute) as? [AXUIElement] }

private func asElement(_ v: AnyObject?) -> AXUIElement? {
    guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(v, to: AXUIElement.self)
}

/// Batched read; nil if the element is invalid or the app didn't answer. Missing attributes come back as NSNull.
private func axMulti(_ el: AXUIElement, _ attrs: [String]) -> [AnyObject]? {
    var raw: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(el, attrs as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
          let v = raw as? [AnyObject], v.count == attrs.count else { return nil }
    return v.map { isErr($0) ? NSNull() : $0 }
}

private func ApplicationServices_axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(el, &names) == .success else { return [] }
    return (names as? [String]) ?? []
}

private func isSettable(_ el: AXUIElement, _ attr: String) -> Bool {
    var settable: DarwinBoolean = false
    return AXUIElementIsAttributeSettable(el, attr as CFString, &settable) == .success && settable.boolValue
}

private func frameOf(_ el: AXUIElement) -> CGRect? {
    guard let v = axMulti(el, [kAXPositionAttribute, kAXSizeAttribute]) else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    guard point(v[0], &p), sizeOf(v[1], &s) else { return nil }
    return CGRect(origin: p, size: s)
}

private func valueString(_ v: AnyObject) -> String {
    if let s = v as? String { return s }
    if let a = v as? NSAttributedString { return a.string }
    if let n = v as? NSNumber {
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "1" : "0" }
        let d = n.doubleValue
        if d.rounded() == d && abs(d) < 1e15 { return String(Int64(d)) }
        return String(format: "%.2f", d)
    }
    if let u = v as? URL { return u.absoluteString }
    return ""
}

/// One line, trimmed, at most `max` characters.
private func clean(_ s: String, _ max: Int) -> String {
    var t = s
    if t.contains(where: { $0.isNewline }) {
        t = t.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ⏎ ")
    }
    t = t.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\"", with: "'")
    if t.count > max { t = String(t.prefix(max - 1)) + "…" }
    return t
}
