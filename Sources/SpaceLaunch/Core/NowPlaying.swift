import AppKit
import Foundation

/// System-wide "Now Playing" from MediaRemote (the same source as Control Center's media widget),
/// so it covers Spotify, Music, podcasts AND browser tabs (YouTube in Chrome/Safari), with no
/// AppleScript permission. Since macOS 15.4 only Apple-signed processes may read MediaRemote, so
/// this runs ungive/mediaremote-adapter: `/usr/bin/perl` (a platform binary) loads a tiny helper
/// framework and streams JSON lines. Vendored in Resources/mediaremote-adapter (BSD-3-Clause).
///
/// Never blocks the main thread: the stream is read on a background queue and `latest` is a
/// locked snapshot.
final class NowPlaying: @unchecked Sendable {
    static let shared = NowPlaying()

    struct Info: Equatable {
        var bundleID: String
        var parentBundleID: String?
        var title: String
        var artist: String?
        var album: String?
        var playing: Bool
        var elapsed: Double?
        var duration: Double?
        var timestamp: Date?
        var playbackRate: Double?
        var pid: pid_t?
        /// MediaRemote command ids the player reports as enabled (0 play, 1 pause, 2 toggle, 4 next, 5 previous, …).
        var commands: [Int]?

        /// Elapsed time right now (extrapolated while playing).
        var elapsedNow: Double? {
            guard let elapsed else { return nil }
            guard playing, let timestamp else { return elapsed }
            let e = elapsed + Date().timeIntervalSince(timestamp) * max(playbackRate ?? 1, 0)
            return duration.map { min(e, $0) } ?? e
        }

        var appName: String {
            for id in [parentBundleID, bundleID].compactMap({ $0 }) {
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first, let n = app.localizedName { return n }
                if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                    return FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")
                }
            }
            return bundleID
        }
    }

    enum Command: String, CaseIterable {
        case play, pause, toggle, next, previous
        var id: Int { switch self { case .play: 0; case .pause: 1; case .toggle: 2; case .next: 4; case .previous: 5 } }
    }

    private let lock = NSLock()
    private var process: Process?
    private var state: [String: Any] = [:]
    private var buffer = Data()
    private var _updates = 0
    private var _lastLine: Date?
    private var _error: String?
    private var stopping = false
    private var quitObserver: Any?
    private let queue = DispatchQueue(label: "spacelaunch.nowplaying")

    // MARK: paths

    /// Folder holding mediaremote-adapter.pl and MediaRemoteAdapter.framework: inside the app
    /// bundle when packaged, else the repo's Resources folder (dev builds / tests).
    static var adapterDir: URL? {
        var candidates: [URL] = []
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("mediaremote-adapter")) }
        // Sources/SpaceLaunch/Core/NowPlaying.swift → repo root.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repo.appendingPathComponent("Resources/mediaremote-adapter"))
        candidates.append(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Developer/SpaceLaunch/Resources/mediaremote-adapter"))
        return candidates.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("mediaremote-adapter.pl").path)
                && FileManager.default.fileExists(atPath: $0.appendingPathComponent("MediaRemoteAdapter.framework").path)
        }
    }

    private static func baseArgs() -> [String]? {
        guard let dir = adapterDir else { return nil }
        return [dir.appendingPathComponent("mediaremote-adapter.pl").path,
                dir.appendingPathComponent("MediaRemoteAdapter.framework").path]
    }

    // MARK: stream

    /// A crashed SpaceLaunch leaves its adapter running (reparented to launchd). Stop those
    /// from THIS bundle only (matched by the script path), never another copy's live adapter.
    private static func reapOrphans(_ base: [String]) {
        guard let script = base.first(where: { $0.hasSuffix(".pl") }) else { return }
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,ppid=,command="]
        let out = Pipe(); ps.standardOutput = out; ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), parts[1] == "1",
                  parts[2].contains(script) else { continue }
            kill(pid, SIGTERM)
        }
    }

    /// Starts the stream once (idempotent, cheap to call often). Restarts it if it died, at most
    /// every 30 s.
    func start() {
        lock.lock()
        if process?.isRunning == true || stopping { lock.unlock(); return }
        if let last = lastStartAttempt, Date().timeIntervalSince(last) < 30 { lock.unlock(); return }
        lastStartAttempt = Date()
        lock.unlock()
        guard let base = Self.baseArgs() else {
            lock.withLock { _error = "mediaremote-adapter not found (Resources/mediaremote-adapter)" }
            return
        }
        Self.reapOrphans(base)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = base + ["stream", "--no-artwork", "--debounce=80"]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.queue.async { self?.consume(d) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { self?.lock.withLock { self?._error = String(s.prefix(300)) } }
        }
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            self.lock.withLock {
                if self.process === proc { self.process = nil }
                if !self.stopping { self._error = "adapter exited (\(proc.terminationStatus))" }
            }
        }
        do {
            try p.run()
        } catch {
            lock.withLock { _error = "couldn't start perl: \(error.localizedDescription)" }
            return
        }
        lock.withLock {
            process = p
            _error = nil
            if quitObserver == nil {
                quitObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in self?.stop() }
            }
        }
        LaunchLog.shared.event("nowplaying.start", ["pid": Int(p.processIdentifier)])
    }
    private var lastStartAttempt: Date?

    func stop() {
        lock.lock()
        stopping = true
        let p = process
        process = nil
        lock.unlock()
        if let p, p.isRunning { p.terminate() }
        lock.withLock { stopping = false; lastStartAttempt = nil }
    }

    /// True once the stream has delivered its first state (even "nothing playing").
    var isLive: Bool { lock.withLock { process?.isRunning == true && _updates > 0 } }
    var updates: Int { lock.withLock { _updates } }
    var lastError: String? { lock.withLock { _error } }

    /// The latest now-playing item, or nil when nothing is reporting (or the stream isn't live).
    var latest: Info? {
        lock.withLock { Self.info(from: state) }
    }

    /// Waits (off the main thread) until the stream has reported once, up to `timeout`.
    func waitUntilLive(timeout: Double) async -> Bool {
        start()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isLive { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return isLive
    }

    private func consume(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            lock.withLock {
                state = Self.merge(state: state, message: obj)
                _updates += 1
                _lastLine = Date()
            }
        }
    }

    /// Applies one stream message ({type, diff, payload}) to the current state. Pure (tests use it).
    static func merge(state: [String: Any], message: [String: Any]) -> [String: Any] {
        guard let payload = message["payload"] as? [String: Any] else { return state }
        if (message["diff"] as? Bool) != true { return payload.filter { !($0.value is NSNull) } }
        var s = state
        for (k, v) in payload {
            if v is NSNull { s.removeValue(forKey: k) } else { s[k] = v }
        }
        return s
    }

    /// Turns an adapter payload into Info; nil when nothing is playing (no bundle id / title).
    static func info(from p: [String: Any]) -> Info? {
        guard let id = p["bundleIdentifier"] as? String, !id.isEmpty,
              let title = p["title"] as? String else { return nil }
        let rate = (p["playbackRate"] as? NSNumber)?.doubleValue
        let playing = (p["playing"] as? Bool) ?? ((rate ?? 0) > 0)
        var ts: Date?
        if let s = p["timestamp"] as? String { ts = ISO8601DateFormatter().date(from: s) }
        let cmds = (p["supportedCommands"] as? [[String: Any]])?.compactMap { c -> Int? in
            guard let i = (c["id"] as? NSNumber)?.intValue else { return nil }
            return (c["enabled"] as? Bool) == false ? nil : i
        }
        func nonEmpty(_ k: String) -> String? { (p[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return Info(bundleID: id, parentBundleID: nonEmpty("parentApplicationBundleIdentifier"), title: title,
                    artist: nonEmpty("artist"), album: nonEmpty("album"), playing: playing,
                    elapsed: (p["elapsedTime"] as? NSNumber)?.doubleValue, duration: (p["duration"] as? NSNumber)?.doubleValue,
                    timestamp: ts, playbackRate: rate, pid: (p["processIdentifier"] as? NSNumber).map { pid_t($0.int32Value) },
                    commands: cmds)
    }

    // MARK: one-shot + commands

    /// One-shot read (`get`), ~0.2 s. Blocking: call off the main thread.
    static func getOnce(timeout: Double = 2) -> (ok: Bool, info: Info?) {
        guard let base = baseArgs(),
              let out = SysProcess.runSync("/usr/bin/perl", base + ["get", "--no-artwork"], timeout: timeout) else { return (false, nil) }
        let t = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if t == "null" || t.isEmpty { return (true, nil) }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any] else { return (false, nil) }
        return (true, info(from: obj))
    }

    /// Sends a command to the NOW-PLAYING app specifically (not whatever has keyboard focus).
    func send(_ cmd: Command) async -> (ok: Bool, message: String) {
        guard let base = Self.baseArgs() else { return (false, "mediaremote-adapter is missing") }
        let r = try? await SysProcess.run("/usr/bin/perl", base + ["send", String(cmd.id)], stdin: nil, cwd: nil, timeout: 3)
        guard let r else { return (false, "couldn't run the adapter") }
        if r.exitCode != 0 {
            let e = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, e.isEmpty ? "exit \(r.exitCode)" : String(e.prefix(300)))
        }
        return (true, "sent")
    }

    // MARK: text

    static func clock(_ s: Double) -> String {
        let t = Int(max(0, s.rounded()))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    /// "Spotify — paused — "Housewife" — Tate McRae (1:02 / 3:10)". `where_` names e.g. the browser tab.
    static func describe(_ i: Info, where_: String? = nil) -> String {
        var s = i.appName
        if let where_ { s += " (\(where_))" }
        s += " — " + (i.playing ? "playing" : "paused") + " — \"\(String(i.title.prefix(90)))\""
        if let a = i.artist { s += " — \(String(a.prefix(60)))" }
        if let e = i.elapsedNow, let d = i.duration, d > 0 { s += " (\(clock(e)) / \(clock(d)))" }
        else if let e = i.elapsedNow { s += " (\(clock(e)))" }
        return s
    }
}

/// `now_playing`: what's playing system-wide, and play/pause/next/previous aimed at that player.
final class NowPlayingTools: ToolProvider {
    init() {}

    let toolDefinitions: [JSON] = [
        customTool(
            name: "now_playing",
            description: "What is playing system-wide right now (Spotify, Music, podcasts, a YouTube tab in a browser…: the same source as Control Center), and control THAT player directly: play, pause, toggle, next, previous. Goes to the now-playing app even when it's in the background, no focus or AppleScript needed. Returns the state afterwards, verified. To control a DIFFERENT player than the one reported, go to it instead (focus_tab / its own controls).",
            properties: [
                "action": ["type": "string", "enum": ["status", "play", "pause", "toggle", "next", "previous"],
                           "description": "Default status."] as JSON,
            ],
            required: []),
    ]

    func handles(name: String, toolset: String?) -> Bool { toolset == nil && name == "now_playing" }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        let np = NowPlaying.shared
        let live = await np.waitUntilLive(timeout: 1.5)
        let action = input.string("action") ?? "status"
        guard live else {
            // Fallback: AppleScript players (granted apps only) + the media key.
            let lines = await Task.detached { MediaState.lines() }.value
            if action == "status" {
                return .ok("Now-playing source unavailable (\(np.lastError ?? "adapter not running")). Players via AppleScript: "
                           + (lines.isEmpty ? "none answered" : lines.joined(separator: "; ")))
            }
            throw ToolError("Now-playing control is unavailable (\(np.lastError ?? "adapter not running")). Use media_key, or the player's own controls.")
        }
        let before = np.latest
        if action == "status" {
            guard let b = before else { return .ok("Nothing is playing or paused (no app reports now-playing media).") }
            return .ok("Now Playing: " + NowPlaying.describe(b))
        }
        guard let cmd = NowPlaying.Command(rawValue: action) else { throw ToolError("Unknown action \(action).") }
        guard let b = before else {
            throw ToolError("No app reports now-playing media, so there's nothing to \(action). Open the player (open_app / focus_tab) and use its controls.")
        }
        try Guards.shared.checkBeforeInput()
        if let cmds = b.commands, !cmds.isEmpty, !cmds.contains(cmd.id),
           !(cmd == .toggle && (cmds.contains(0) || cmds.contains(1))) {
            throw ToolError("\(b.appName)'s player doesn't support \(action) (it allows: \(cmds.compactMap(Self.commandName).joined(separator: ", "))). Use the page's or app's own controls.")
        }
        let r = await np.send(cmd)
        guard r.ok else { throw ToolError("\(b.appName) didn't accept \(action): \(r.message)") }
        // Verify via the stream (≤ 1.5 s).
        let deadline = Date().addingTimeInterval(1.5)
        var after = np.latest
        while Date() < deadline {
            after = np.latest
            if Self.effectSeen(cmd, before: b, after: after) { break }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        LaunchLog.shared.event("now_playing", ["action": action, "app": b.bundleID, "verified": Self.effectSeen(cmd, before: b, after: after)])
        guard let a = after else { return .ok("Sent \(action) to \(b.appName); it no longer reports media.") }
        let ok = Self.effectSeen(cmd, before: b, after: a)
        let text = (ok ? "Done: " : "Sent \(action) to \(b.appName), but no change seen yet. ") + "Now Playing: " + NowPlaying.describe(a)
        return ok ? .ok(text) : .error(text + ". If it really didn't change, use the player's own control.")
    }

    static func effectSeen(_ cmd: NowPlaying.Command, before b: NowPlaying.Info, after a: NowPlaying.Info?) -> Bool {
        guard let a else { return cmd == .pause }
        switch cmd {
        case .play: return a.playing
        case .pause: return !a.playing
        case .toggle: return a.playing != b.playing
        case .next, .previous:
            return a.title != b.title || (cmd == .previous && (a.elapsedNow ?? 99) < 3)
        }
    }

    static func commandName(_ id: Int) -> String? {
        [0: "play", 1: "pause", 2: "toggle", 3: "stop", 4: "next", 5: "previous", 24: "seek"][id]
    }
}
