import AppKit
import ApplicationServices
import Darwin

/// Non-UI system tools: launching apps and URLs, AppleScript, shell, clipboard, memory, and a
/// cheap "what's frontmost" probe. All custom tools (toolset nil).
final class SystemTools: ToolProvider {
    init() {}

    private static let names: Set<String> = [
        "open_app", "open_url", "media_key", "run_applescript", "shell", "read_clipboard", "write_clipboard", "remember", "frontmost",
    ]

    /// Built once so the array is identical on every request (prompt caching).
    let toolDefinitions: [JSON] = [
        customTool(
            name: "open_app",
            description: "Launch or switch to an app by name (\"Safari\") or bundle id (\"com.apple.Safari\"). Brings it frontmost, waits up to 4 s for a window and returns its title.",
            properties: ["name": ["type": "string", "description": "App name or bundle id."] as JSON],
            required: ["name"]),
        customTool(
            name: "open_url",
            description: "Open a URL in its default app, or in `app` if given: http(s) pages, mailto:, tel:, sms:, facetime:, and app deep links (spotify:, x-apple.systempreferences:, …). javascript:, data: and file: URLs are refused.",
            properties: [
                "url": ["type": "string", "description": "Full URL including the scheme."] as JSON,
                "app": ["type": "string", "description": "Optional app name or bundle id to open it with."] as JSON,
            ],
            required: ["url"]),
        customTool(
            name: "media_key",
            description: "Press a media key, exactly like the keyboard's: controls whatever is playing (Spotify, Music, YouTube in a browser, podcasts). Instant and needs no permission. Use this for play/pause/skip/volume instead of AppleScript.",
            properties: [
                "key": ["type": "string", "enum": ["play_pause", "next", "previous", "volume_up", "volume_down", "mute"]] as JSON,
                "times": ["type": "integer", "description": "How many presses (volume steps). Default 1, max 16."] as JSON,
            ],
            required: ["key"]),
        customTool(
            name: "run_applescript",
            description: "Run a ONE-LINE AppleScript app command with osascript (e.g. tell application \"Spotify\" to play). For single direct commands only; anything that chooses, closes, deletes or moves on-screen items is done in the UI instead. macOS asks the user once per app the first time.",
            properties: [
                "script": ["type": "string", "description": "AppleScript source."] as JSON,
                "timeout_s": ["type": "integer", "description": "Seconds before it is killed. Default 20, max 60."] as JSON,
            ],
            required: ["script"]),
        customTool(
            name: "shell",
            description: "Run a command in zsh (login shell, cwd = home, no stdin). Returns the exit code, stdout and stderr (each truncated to ~6000 chars). Not for interactive programs. Background jobs must redirect their output (`cmd >/dev/null 2>&1 &`).",
            properties: [
                "command": ["type": "string", "description": "The zsh command line."] as JSON,
                "timeout_s": ["type": "integer", "description": "Seconds before the process group is killed. Default 30, max 120."] as JSON,
            ],
            required: ["command"]),
        customTool(
            name: "read_clipboard",
            description: "Return the clipboard's text (first 8000 chars), or describe what it holds if it isn't text.",
            properties: [:],
            required: []),
        customTool(
            name: "write_clipboard",
            description: "Replace the clipboard contents with plain text.",
            properties: ["text": ["type": "string"] as JSON],
            required: ["text"]),
        customTool(
            name: "remember",
            description: "Save a durable fact or preference about the user for future sessions (e.g. 'Screenshots go in ~/Desktop/Shots'). Use sparingly.",
            properties: ["fact": ["type": "string"] as JSON],
            required: ["fact"]),
        customTool(
            name: "frontmost",
            description: "Return the frontmost app (name, bundle id), its focused window title, the running apps, and whether the screen is locked. Very cheap.",
            properties: [:],
            required: []),
    ]

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && SystemTools.names.contains(name)
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        let started = CFAbsoluteTimeGetCurrent()
        defer {
            LaunchLog.shared.event("tool", ["tool": name, "ms": Int((CFAbsoluteTimeGetCurrent() - started) * 1000)])
        }
        switch name {
        case "open_app": return try await openApp(input)
        case "open_url": return try await openURL(input)
        case "media_key": return try await mediaKey(input)
        case "run_applescript": return try await runAppleScript(input)
        case "shell": return try await shell(input)
        case "read_clipboard": return await readClipboard()
        case "write_clipboard": return try await writeClipboard(input)
        case "remember": return try await remember(input)
        case "frontmost": return frontmost()
        default: throw ToolError("Unknown tool \(name)")
        }
    }

    // MARK: - media_key

    private func mediaKey(_ input: JSON) async throws -> ToolOutput {
        let codes: [String: Int] = ["play_pause": 16, "next": 17, "previous": 18,
                                    "volume_up": 0, "volume_down": 1, "mute": 7]
        guard let name = input.string("key"), let code = codes[name] else { throw ToolError("Unknown media key.") }
        let times = max(1, min(16, input.int("times") ?? 1))
        try Guards.shared.checkBeforeInput()
        await MainActor.run {
            for _ in 0..<times {
                for down in [true, false] {
                    let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
                    let data1 = (code << 16) | ((down ? 0xa : 0xb) << 8)
                    guard let e = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                                     timestamp: 0, windowNumber: 0, context: nil,
                                                     subtype: 8, data1: data1, data2: -1),
                          let cg = e.cgEvent else { continue }
                    cg.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
                    Guards.shared.noteSyntheticEvent()
                    cg.post(tap: .cghidEventTap)
                }
            }
        }
        return .ok("Pressed \(name.replacingOccurrences(of: "_", with: "/"))\(times > 1 ? " ×\(times)" : "").")
    }

    // MARK: - open_app

    private func openApp(_ input: JSON) async throws -> ToolOutput {
        guard let query = input.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            throw ToolError("Missing `name`.")
        }
        try Guards.shared.checkBeforeInput()
        guard let url = SystemTools.resolveAppURL(query) else {
            throw ToolError("No app found for \"\(query)\". Try its exact name as shown in /Applications, or its bundle id.")
        }
        LaunchLog.shared.event("open_app", ["query": query, "url": url.path])
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app: NSRunningApplication
        do {
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        } catch {
            throw ToolError("Couldn't open \(url.lastPathComponent): \(error.localizedDescription)")
        }
        let name = app.localizedName ?? url.deletingPathExtension().lastPathComponent
        let pid = app.processIdentifier

        // Wait (≤ 4 s) for a window, then bring it forward and VERIFY (activation is only a request).
        let deadline = Date().addingTimeInterval(4)
        var title: String?, hasWindow = false
        while true {
            (hasWindow, title) = SystemTools.windowInfo(pid: pid)
            if hasWindow || Date() > deadline { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let front = await Focus.ensureFrontmost(pid: pid, window: nil)
        (hasWindow, title) = SystemTools.windowInfo(pid: pid)
        if !front {
            let actual = NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app"
            return .error("Opened \(name), but it did NOT come to the front: \(actual) is still frontmost, so keys and typing would go there. "
                          + "Click inside \(name)'s window to focus it, or use background_key / background_type.")
        }
        var msg = "Opened \(name)"
        if hasWindow {
            msg += " — frontmost (verified), window " + (title.map { "\"\($0)\"" } ?? "(untitled)") + "."
        } else {
            msg += " — frontmost (verified), but no window after 4 s (it may be a menu-bar app, or still launching)."
        }
        return .ok(msg)
    }

    // MARK: - open_url

    /// Pure validation, exposed for tests. Returns the parsed URL or a refusal reason.
    static func validateURL(_ raw: String) -> Result<URL, ToolError> {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return .failure(ToolError("Missing `url`.")) }
        guard let url = URL(string: s) ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? ""),
              let scheme = url.scheme?.lowercased(), !scheme.isEmpty
        else {
            return .failure(ToolError("Refused: \"\(s)\" has no URL scheme. Use a full URL such as https://\(s)."))
        }
        let blocked: Set<String> = ["javascript", "data", "file", "vbscript", "blob"]
        if blocked.contains(scheme) {
            return .failure(ToolError("Refused: \(scheme): URLs are not allowed. Use open_app, shell or Finder for local files."))
        }
        return .success(url)
    }

    private func openURL(_ input: JSON) async throws -> ToolOutput {
        let url: URL
        switch SystemTools.validateURL(input.string("url") ?? "") {
        case .success(let u): url = u
        case .failure(let e): throw e
        }
        let appQuery = input.string("app")?.trimmingCharacters(in: .whitespacesAndNewlines)
        var appURL: URL?
        if let q = appQuery, !q.isEmpty {
            guard let a = SystemTools.resolveAppURL(q) else { throw ToolError("No app found for \"\(q)\".") }
            appURL = a
        } else {
            guard let a = NSWorkspace.shared.urlForApplication(toOpen: url) else {
                throw ToolError("No installed app handles \(url.scheme ?? "") URLs.")
            }
            appURL = a
        }
        try Guards.shared.checkBeforeInput()
        LaunchLog.shared.event("open_url", ["url": url.absoluteString, "app": appURL?.path ?? ""])
        let bundleID = appURL.flatMap { Bundle(url: $0)?.bundleIdentifier }
        let titleBefore = bundleID.flatMap { SystemTools.focusedWindowTitle(bundleID: $0) }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            if let appURL {
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
            } else {
                _ = try await NSWorkspace.shared.open(url, configuration: config)
            }
        } catch {
            throw ToolError("Couldn't open \(url.absoluteString): \(error.localizedDescription)")
        }
        let appName = appURL.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? "default app"
        // Wait for the page: until the window title changes (up to 3 s), then a short settle.
        var title: String? = nil
        if let bundleID {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let t = SystemTools.focusedWindowTitle(bundleID: bundleID), !t.isEmpty, t != titleBefore {
                    title = t
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            title = SystemTools.focusedWindowTitle(bundleID: bundleID) ?? title
        }
        var msg = "Opened \(url.absoluteString) in \(appName)" + (title.map { " — window \"\($0)\"" } ?? "") + ". It has loaded; no need to wait."
        // Verify the handling app is really in front (http/app links), so following keys don't go astray.
        if let bundleID, let target = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            if await Focus.ensureFrontmost(pid: target.processIdentifier, window: nil) {
                msg += " \(target.localizedName ?? appName) is frontmost (verified)."
            } else {
                let actual = NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app"
                return .error(msg + " But \(target.localizedName ?? appName) did NOT come to the front (\(actual) is frontmost), so keys would go to \(actual). Click inside its window first.")
            }
        }
        return .ok(msg)
    }

    /// The focused window's title for a running app (Accessibility).
    static func focusedWindowTitle(bundleID: String) -> String? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return nil }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXFocusedWindowAttribute as CFString, &win) == .success, let w = win else { return nil }
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success else { return nil }
        return title as? String
    }

    // MARK: - run_applescript

    private func runAppleScript(_ input: JSON) async throws -> ToolOutput {
        guard let script = input.string("script"), !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError("Missing `script`.")
        }
        let timeout = Double(min(max(input.int("timeout_s") ?? 20, 1), 60))
        try Guards.shared.checkBeforeInput()
        LaunchLog.shared.event("applescript", ["chars": script.count])
        let r = try await SysProcess.run("/usr/bin/osascript", [], stdin: Data(script.utf8), cwd: NSHomeDirectory(), timeout: timeout)
        if r.timedOut {
            throw ToolError("AppleScript timed out after \(Int(timeout)) s and was killed. It may be waiting on a dialog or an Automation permission prompt.")
        }
        if r.cancelled { throw ToolError("AppleScript was cancelled.") }
        if r.exitCode != 0 {
            let err = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if err.contains("-1743") || err.contains("Not authorized") || err.contains("-1744") {
                throw ToolError("macOS blocked AppleScript for this app (the user declined Automation permission). Don't retry: use its URL schemes, menu shortcuts, the Accessibility tools or clicks instead.")
            }
            throw ToolError("AppleScript error: " + (err.isEmpty ? "exit \(r.exitCode)" : clip(err, 4000)))
        }
        let out = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return .ok(out.isEmpty ? "(no result)" : clip(out, 8000))
    }

    // MARK: - shell

    private func shell(_ input: JSON) async throws -> ToolOutput {
        guard let command = input.string("command"), !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError("Missing `command`.")
        }
        let timeout = Double(min(max(input.int("timeout_s") ?? 30, 1), 120))
        try Guards.shared.checkBeforeInput()
        LaunchLog.shared.event("shell", ["command": String(command.prefix(500))])
        let r = try await SysProcess.run("/bin/zsh", ["-lc", command], stdin: nil, cwd: NSHomeDirectory(), timeout: timeout)
        var parts: [String] = []
        if r.timedOut {
            parts.append("timed out after \(Int(timeout)) s — process group killed")
        } else if r.cancelled {
            parts.append("cancelled — process group killed")
        } else if let sig = r.signal {
            parts.append("killed by signal \(sig)")
        } else {
            parts.append("exit \(r.exitCode)")
        }
        let out = r.stdout.trimmingCharacters(in: .newlines)
        let err = r.stderr.trimmingCharacters(in: .newlines)
        if !out.isEmpty { parts.append("stdout:\n" + clip(out, 6000)) }
        if !err.isEmpty { parts.append("stderr:\n" + clip(err, 6000)) }
        if out.isEmpty && err.isEmpty { parts.append("(no output)") }
        let text = parts.joined(separator: "\n")
        return ToolOutput(text: text, isError: r.timedOut || r.cancelled)
    }

    // MARK: - clipboard

    private func readClipboard() async -> ToolOutput {
        await MainActor.run {
            let pb = NSPasteboard.general
            if let s = pb.string(forType: .string) {
                if s.isEmpty { return .ok("(clipboard holds an empty string)") }
                if s.count > 8000 {
                    return .ok(String(s.prefix(8000)) + "\n…[truncated; \(s.count) chars total]")
                }
                return .ok(s)
            }
            if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                return .ok("Clipboard holds \(urls.count) file(s): " + urls.prefix(20).map(\.path).joined(separator: ", "))
            }
            let types = (pb.types ?? []).map(\.rawValue)
            if types.isEmpty { return .ok("The clipboard is empty.") }
            return .ok("The clipboard holds non-text content (types: \(types.prefix(8).joined(separator: ", "))).")
        }
    }

    private func writeClipboard(_ input: JSON) async throws -> ToolOutput {
        guard let text = input.string("text") else { throw ToolError("Missing `text`.") }
        try Guards.shared.checkBeforeInput()
        LaunchLog.shared.event("write_clipboard", ["chars": text.count])
        let ok = await MainActor.run { () -> Bool in
            let pb = NSPasteboard.general
            pb.clearContents()
            return pb.setString(text, forType: .string)
        }
        if !ok { throw ToolError("Couldn't write the clipboard.") }
        return .ok("Clipboard set (\(text.count) chars).")
    }

    // MARK: - remember

    private func remember(_ input: JSON) async throws -> ToolOutput {
        guard let fact = input.string("fact")?.trimmingCharacters(in: .whitespacesAndNewlines), !fact.isEmpty else {
            throw ToolError("Missing `fact`.")
        }
        await MainActor.run { Settings.shared.addMemory(fact) }
        LaunchLog.shared.event("remember", ["fact": fact])
        return .ok("Saved.")
    }

    // MARK: - frontmost

    private func frontmost() -> ToolOutput {
        let ws = NSWorkspace.shared
        var lines: [String] = []
        if let app = SystemTools.frontmostTargetApp() {
            let (hasWindow, title) = SystemTools.windowInfo(pid: app.processIdentifier)
            lines.append("frontmost: \(app.localizedName ?? "?") (\(app.bundleIdentifier ?? "no bundle id"))")
            lines.append("focused window: " + (title.map { "\"\($0)\"" } ?? (hasWindow ? "(title unavailable)" : "none")))
            if app.processIdentifier != ws.frontmostApplication?.processIdentifier {
                lines.append("(SpaceLaunch's own panel is frontmost; this is the app behind it)")
            }
        } else {
            lines.append("frontmost: unknown")
        }
        let me = ProcessInfo.processInfo.processIdentifier
        let running = ws.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != me }
            .compactMap(\.localizedName)
        lines.append("running apps: " + running.joined(separator: ", "))
        lines.append("screen locked: \(Guards.shared.screenIsLocked() ? "yes" : "no")")
        return .ok(lines.joined(separator: "\n"))
    }

    // MARK: - Shared helpers (also used by AXTools)

    /// The app the user is working in. If SpaceLaunch itself is frontmost (its panel has focus),
    /// returns the owner of the topmost normal window instead.
    static func frontmostTargetApp() -> NSRunningApplication? {
        let me = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != me { return front }
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in list {
                guard (w[kCGWindowLayer as String] as? Int) == 0,
                      let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                      let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular
                else { continue }
                return app
            }
        }
        return front
    }

    /// Finds a running app by bundle id or name (case-insensitive; exact before prefix).
    static func findRunningApp(_ query: String) -> NSRunningApplication? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let qName = q.hasSuffix(".app") ? String(q.dropLast(4)) : q
        guard !q.isEmpty else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != me && !$0.isTerminated }
            .sorted { ($0.activationPolicy == .regular ? 0 : 1) < ($1.activationPolicy == .regular ? 0 : 1) }
        if let a = apps.first(where: { $0.bundleIdentifier?.lowercased() == q }) { return a }
        if let a = apps.first(where: { $0.localizedName?.lowercased() == qName }) { return a }
        if let a = apps.first(where: { $0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == qName }) { return a }
        return apps.first(where: { $0.activationPolicy == .regular && ($0.localizedName?.lowercased().hasPrefix(qName) ?? false) })
    }

    /// Resolves an app name, bundle id or .app path to an application bundle URL.
    static func resolveAppURL(_ query: String) -> URL? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let fm = FileManager.default
        if q.hasPrefix("/") || q.hasPrefix("~") {
            let p = (q as NSString).expandingTildeInPath
            if p.hasSuffix(".app"), fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        }
        if q.contains("."), !q.contains(" "), let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: q) { return u }
        if let running = findRunningApp(q), let u = running.bundleURL { return u }

        let name = (q.lowercased().hasSuffix(".app") ? String(q.dropLast(4)) : q).lowercased()
        let home = fm.homeDirectoryForCurrentUser.path
        let dirs = ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities",
                    "\(home)/Applications", "/System/Library/CoreServices", "/System/Volumes/Preboot/Cryptexes/App/System/Applications"]
        var prefixHit: URL?
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let base = String(item.dropLast(4)).lowercased()
                if base == name { return URL(fileURLWithPath: dir).appendingPathComponent(item) }
                if prefixHit == nil, base.hasPrefix(name) { prefixHit = URL(fileURLWithPath: dir).appendingPathComponent(item) }
            }
        }
        if let prefixHit { return prefixHit }
        // Last resort: Spotlight, by display name.
        let escaped = name.replacingOccurrences(of: "\"", with: "")
        if let out = SysProcess.runSync("/usr/bin/mdfind",
                                        ["kMDItemContentType == \"com.apple.application-bundle\" && kMDItemDisplayName == \"\(escaped)*\"cd"],
                                        timeout: 2) {
            let paths = out.split(separator: "\n").map(String.init).filter { $0.hasSuffix(".app") }
            if let best = paths.min(by: { $0.count < $1.count }) { return URL(fileURLWithPath: best) }
        }
        return nil
    }

    /// Brings an app forward. `activate()` alone is unreliable from a background agent app
    /// (cooperative activation), so also set AXFrontmost when AX is trusted.
    static func bringToFront(_ app: NSRunningApplication) {
        if app.isHidden { app.unhide() }
        if AXIsProcessTrusted() {
            let el = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(el, 0.5)
            AXSafe.set(el, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        app.activate()
    }

    /// (has a visible window, focused/frontmost window title) for a pid.
    static func windowInfo(pid: pid_t) -> (Bool, String?) {
        if AXIsProcessTrusted() {
            let el = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(el, 0.5)
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXFocusedWindowAttribute as CFString, &v) == .success, let w = v,
               CFGetTypeID(w) == AXUIElementGetTypeID() {
                var t: CFTypeRef?
                AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &t)
                let title = (t as? String).flatMap { $0.isEmpty ? nil : $0 }
                return (true, title)
            }
            var ws: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &ws) == .success,
               let arr = ws as? [AXUIElement], let first = arr.first {
                var t: CFTypeRef?
                AXUIElementCopyAttributeValue(first, kAXTitleAttribute as CFString, &t)
                return (true, (t as? String).flatMap { $0.isEmpty ? nil : $0 })
            }
        }
        // Fallback: CGWindowList (names need Screen Recording permission; may be nil).
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
                let name = (w[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return (true, name)
            }
        }
        return (false, nil)
    }
}

/// Keeps the first and last `max/2` characters of a long string.
private func clip(_ s: String, _ max: Int) -> String {
    guard s.count > max else { return s }
    let half = max / 2
    return String(s.prefix(half)) + "\n…[\(s.count - max) chars omitted]…\n" + String(s.suffix(half))
}

// MARK: - Process runner

/// posix_spawn-based runner: own process group (so a timeout kills the whole tree),
/// stdin from /dev/null or a pipe, both outputs drained concurrently with a size cap.
final class SysProcess {
    struct Result {
        var exitCode: Int32 = -1
        var signal: Int32?
        var stdout = ""
        var stderr = ""
        var timedOut = false
        var cancelled = false
    }

    /// Bounded byte sink: keeps the first and last 256 KB.
    private final class Sink {
        private let lock = NSLock()
        private var head = Data(), tail = Data()
        private var total = 0
        private let cap = 256 * 1024
        func append(_ d: Data) {
            lock.lock(); defer { lock.unlock() }
            total += d.count
            var rest = d[...]
            if head.count < cap {
                let take = min(cap - head.count, rest.count)
                head.append(rest.prefix(take))
                rest = rest.dropFirst(take)
            }
            if !rest.isEmpty {
                tail.append(contentsOf: rest)
                if tail.count > cap * 2 { tail = Data(tail.suffix(cap)) }
            }
        }
        var string: String {
            lock.lock(); defer { lock.unlock() }
            let kept = head.count + tail.count
            if total <= kept { return String(decoding: head + tail, as: UTF8.self) }
            return String(decoding: head, as: UTF8.self) + "\n…[\(total - kept) bytes omitted]…\n" + String(decoding: tail, as: UTF8.self)
        }
    }

    private let lock = NSLock()
    private var pid: pid_t = 0
    private var exited = false
    private var timedOut = false
    private var cancelled = false
    private let out = Sink(), err = Sink()

    static func run(_ path: String, _ args: [String], stdin: Data?, cwd: String?, timeout: TimeInterval) async throws -> Result {
        let p = SysProcess()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
                do {
                    try p.start(path, args, stdin: stdin, cwd: cwd, timeout: timeout) { cont.resume(returning: $0) }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        } onCancel: {
            p.kill(cancel: true)
        }
    }

    /// Blocking convenience for short helper commands. Returns stdout, or nil on failure.
    static func runSync(_ path: String, _ args: [String], timeout: TimeInterval) -> String? {
        let p = SysProcess()
        let sem = DispatchSemaphore(value: 0)
        var result: Result?
        do {
            try p.start(path, args, stdin: nil, cwd: nil, timeout: timeout) { result = $0; sem.signal() }
        } catch { return nil }
        sem.wait()
        guard let r = result, r.exitCode == 0 else { return nil }
        return r.stdout
    }

    private func kill(cancel: Bool) {
        lock.lock()
        let target = pid, done = exited
        if cancel { cancelled = true } else { timedOut = true }
        lock.unlock()
        guard target > 0, !done else { return }
        killpg(target, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let done = self.exited; self.lock.unlock()
            if !done { killpg(target, SIGKILL) }
        }
    }

    private func start(_ path: String, _ args: [String], stdin: Data?, cwd: String?, timeout: TimeInterval,
                       completion: @escaping (Result) -> Void) throws {
        var outPipe: [Int32] = [-1, -1], errPipe: [Int32] = [-1, -1], inPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0, pipe(&errPipe) == 0 else { throw ToolError("pipe() failed: errno \(errno)") }
        if stdin != nil { guard pipe(&inPipe) == 0 else { throw ToolError("pipe() failed: errno \(errno)") } }

        var fa: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        if stdin != nil {
            posix_spawn_file_actions_adddup2(&fa, inPipe[0], 0)
        } else {
            posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&fa, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&fa, errPipe[1], 2)
        if let cwd { posix_spawn_file_actions_addchdir(&fa, cwd) }

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attr, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for s in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGCHLD, SIGALRM, SIGUSR1, SIGUSR2] { sigaddset(&defaults, s) }
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var noMask = sigset_t()
        sigemptyset(&noMask)
        posix_spawnattr_setsigmask(&attr, &noMask)

        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }

        var child: pid_t = 0
        let rc = posix_spawn(&child, path, &fa, &attr, argv, environ)
        close(outPipe[1]); close(errPipe[1])
        if stdin != nil { close(inPipe[0]) }
        guard rc == 0 else {
            close(outPipe[0]); close(errPipe[0])
            if stdin != nil { close(inPipe[1]) }
            throw ToolError("Couldn't start \(path): \(String(cString: strerror(rc)))")
        }
        lock.lock(); pid = child; lock.unlock()

        // Drain both pipes.
        let eof = DispatchGroup()
        var handles: [FileHandle] = []
        for (fd, sink) in [(outPipe[0], out), (errPipe[0], err)] {
            let h = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            eof.enter()
            h.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; eof.leave() } else { sink.append(d) }
            }
            handles.append(h)
        }
        // Feed stdin.
        if let stdin {
            let w = inPipe[1]
            _ = fcntl(w, F_SETNOSIGPIPE, 1)
            DispatchQueue.global().async {
                stdin.withUnsafeBytes { buf in
                    var off = 0
                    while off < buf.count {
                        let n = write(w, buf.baseAddress! + off, buf.count - off)
                        if n <= 0 { if errno == EINTR { continue }; break }
                        off += n
                    }
                }
                close(w)
            }
        }
        // Timeout.
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.kill(cancel: false) }
        // Wait for exit, then for the pipes (short grace: background children may hold them open).
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var status: Int32 = 0
            while waitpid(child, &status, 0) == -1 && errno == EINTR {}
            lock.lock(); exited = true; lock.unlock()
            if eof.wait(timeout: .now() + 0.5) == .timedOut {
                // A background child still holds the pipes: stop reading, close a bit later
                // so no in-flight handler reads a closed descriptor.
                for h in handles { h.readabilityHandler = nil }
                let fds = (outPipe[0], errPipe[0])
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { close(fds.0); close(fds.1) }
            } else {
                close(outPipe[0]); close(errPipe[0])
            }

            var r = Result()
            let sig = status & 0x7f
            if sig == 0 { r.exitCode = (status >> 8) & 0xff } else { r.signal = sig; r.exitCode = 128 + sig }
            r.stdout = out.string
            r.stderr = err.string
            lock.lock(); r.timedOut = timedOut; r.cancelled = cancelled; lock.unlock()
            completion(r)
        }
    }
}
