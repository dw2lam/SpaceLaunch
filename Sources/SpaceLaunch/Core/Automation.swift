import AppKit
import Foundation

/// AppleScript (Apple events) permission, which macOS grants per app.
/// There's no single "allow all" switch for an app like this, so `requestAll` asks for every
/// scriptable app the user works with in one sitting (the Dock's scriptable apps, the ones running,
/// plus Finder and System Events). After that, tasks never stop for a permission prompt.
enum Automation {
    enum State { case granted, denied, notAsked, notRunning, unknown }

    /// Permission state for `bundleID`. Never prompts; never blocks the main thread.
    static func state(_ bundleID: String, ask: Bool = false, timeout: Double = 0.5) -> State {
        let sema = DispatchSemaphore(value: 0)
        var status: OSStatus = 0
        DispatchQueue.global(qos: .userInitiated).async {
            let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
            let target = pid.map { NSAppleEventDescriptor(processIdentifier: $0) } ?? NSAppleEventDescriptor(bundleIdentifier: bundleID)
            status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask)
            sema.signal()
        }
        if sema.wait(timeout: .now() + timeout) == .timedOut { return .unknown }
        switch Int(status) {
        case Int(noErr): return .granted
        case -1743: return .denied            // errAEEventNotPermitted
        case -1744: return .notAsked          // errAEEventWouldRequireUserConsent
        case -600: return .notRunning         // procNotFound
        default: return .unknown
        }
    }

    /// Scriptable apps worth asking for: Finder, System Events, scriptable Dock apps, scriptable running apps.
    static func targets() -> [(name: String, id: String, url: URL)] {
        var urls: [URL] = []
        for id in ["com.apple.finder", "com.apple.systemevents"] {
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { urls.append(u) }
        }
        if let d = UserDefaults(suiteName: "com.apple.dock"),
           let items = d.array(forKey: "persistent-apps") as? [[String: Any]] {
            for item in items {
                if let id = (item["tile-data"] as? [String: Any])?["bundle-identifier"] as? String,
                   let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { urls.append(u) }
            }
        }
        urls += NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)
        var seen = Set<String>()
        var out: [(String, String, URL)] = []
        for u in urls {
            guard let b = Bundle(url: u), let id = b.bundleIdentifier, id != Bundle.main.bundleIdentifier,
                  seen.insert(id).inserted else { continue }
            let scriptable = (b.object(forInfoDictionaryKey: "NSAppleScriptEnabled") as? Bool) == true
                || b.object(forInfoDictionaryKey: "OSAScriptingDefinition") != nil
                || id == "com.apple.systemevents"
            guard scriptable else { continue }
            out.append((FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: ""), id, u))
        }
        return out
    }

    /// Asks for each target in turn (launching it hidden if needed, then quitting it again).
    /// `progress` gets (app name, done, total). Returns names granted / declined.
    static func requestAll(progress: @escaping @Sendable (String, Int, Int) -> Void) async -> (granted: [String], declined: [String]) {
        let list = targets()
        var granted: [String] = [], declined: [String] = []
        for (i, t) in list.enumerated() {
            progress(t.name, i, list.count)
            var st = state(t.id)
            if st == .granted { granted.append(t.name); continue }
            if st == .denied { declined.append(t.name); continue }
            var launched: NSRunningApplication?
            if NSRunningApplication.runningApplications(withBundleIdentifier: t.id).isEmpty {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = false
                cfg.hides = true
                launched = try? await NSWorkspace.shared.openApplication(at: t.url, configuration: cfg)
                for _ in 0..<20 where state(t.id) == .notRunning { try? await Task.sleep(nanoseconds: 250_000_000) }
            }
            // Blocks until the user answers the macOS prompt.
            st = await Task.detached { state(t.id, ask: true, timeout: 120) }.value
            if st == .granted { granted.append(t.name) } else { declined.append(t.name) }
            if let launched, t.id != "com.apple.finder" { launched.terminate() }
        }
        progress("", list.count, list.count)
        LaunchLog.shared.event("automation.request_all", ["granted": granted.count, "declined": declined.count])
        return (granted, declined)
    }
}

/// What media players are doing, for any running app whose scripting dictionary has a player
/// (Spotify, Music, Podcasts, …). Only asks apps it already has permission for; never prompts.
enum MediaState {
    private static let lock = NSLock()
    private static var isPlayer: [String: Bool] = [:]

    static func lines() -> [String] {
        var out: [String] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, let url = app.bundleURL, hasPlayer(id: id, url: url) else { continue }
            let st = Automation.state(id, timeout: 1.5)
            guard st == .granted else {
                out.append("\(app.localizedName ?? id): (player state unknown: \(st == .unknown ? "no answer" : "no AppleScript permission yet"))")
                continue
            }
            let script = """
                tell application id "\(id)"
                  if player state is stopped then return "stopped, nothing loaded"
                  return (player state as text) & ": " & (name of current track) & " — " & (artist of current track)
                end tell
                """
            if let r = SysProcess.runSync("/usr/bin/osascript", ["-e", script], timeout: 1.5)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty {
                out.append("\(app.localizedName ?? id): \(r)")
            }
        }
        return out
    }

    private static func hasPlayer(id: String, url: URL) -> Bool {
        lock.lock()
        if let v = isPlayer[id] { lock.unlock(); return v }
        lock.unlock()
        let b = Bundle(url: url)
        let scriptable = (b?.object(forInfoDictionaryKey: "NSAppleScriptEnabled") as? Bool) == true
            || b?.object(forInfoDictionaryKey: "OSAScriptingDefinition") != nil
        var v = false
        if scriptable, let xml = SysProcess.runSync("/usr/bin/sdef", [url.path], timeout: 4) {
            v = xml.contains("name=\"player state\"") && xml.contains("name=\"current track\"")
        }
        lock.lock(); isPlayer[id] = v; lock.unlock()
        return v
    }
}
