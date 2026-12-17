import AppKit
import Darwin
import UniformTypeIdentifiers

/// What's on this Mac, so requests like "open my email" or "open my coding agent" resolve to the
/// user's own apps (Spark, Rex, …). Built from:
///  - the Dock's pinned apps (the user's favorites, in order)
///  - default apps for email, web, calendar, PDFs, text, and terminal scripts
///  - coding agents (Claude Code, Codex, …) running inside an app right now
///  - every installed app, grouped by its App Store category
/// Rebuilt in the background every few minutes; the text only changes when the apps do, so the
/// prompt cache stays warm.
final class AppCatalog: @unchecked Sendable {
    static let shared = AppCatalog()

    private let lock = NSLock()
    private var cached = ""
    private var builtAt = Date.distantPast

    /// The current description (builds it the first time).
    var text: String {
        lock.lock(); let t = cached; let age = Date().timeIntervalSince(builtAt); lock.unlock()
        if t.isEmpty { return refresh() }
        if age > 300 { DispatchQueue.global(qos: .utility).async { _ = self.refresh() } }
        return t
    }

    @discardableResult
    func refresh() -> String {
        let t = Self.build()
        lock.lock(); cached = t; builtAt = Date(); lock.unlock()
        return t
    }

    // MARK: build

    private struct AppInfo { let name: String; let bundleID: String; let category: String?; let url: URL }

    private static func build() -> String {
        var lines: [String] = ["<apps_on_this_mac>"]

        // Dock (pinned), with each app's direct controls.
        let dock = dockApps()
        if !dock.isEmpty {
            lines.append("Pinned in the Dock (the user's go-to apps, in order), with their direct controls:")
            for d in dock {
                var line = "- \(d.name)"
                if let url = d.url {
                    let schemes = AppIntrospect.urlSchemes(url)
                    if !schemes.isEmpty { line += " · URL schemes: " + schemes.prefix(4).map { "\($0):" }.joined(separator: " ") }
                    let cmds = AppIntrospect.scriptCommands(url)
                    if !cmds.isEmpty {
                        let names = cmds.map { c -> String in
                            String(c.prefix { $0 != "<" && $0 != "(" && $0 != ":" }).trimmingCharacters(in: .whitespaces)
                        }
                        line += " · AppleScript: " + Array(NSOrderedSet(array: names)).compactMap { $0 as? String }.prefix(14).joined(separator: ", ")
                    }
                }
                lines.append(line)
            }
        }

        // Defaults by role.
        var roles: [String] = []
        func role(_ label: String, _ url: URL?) {
            guard let url, let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return }
            roles.append("\(label): \(displayName(app))")
        }
        role("email", URL(string: "mailto:someone@example.com"))
        role("web browser", URL(string: "https://example.com"))
        role("calendar", URL(string: "webcal://example.com/c.ics"))
        func typeRole(_ label: String, _ type: UTType) {
            if let app = NSWorkspace.shared.urlForApplication(toOpen: type) { roles.append("\(label): \(displayName(app))") }
        }
        typeRole("PDFs", .pdf)
        typeRole("plain text", .plainText)
        typeRole("images", .png)
        if let shell = UTType("com.apple.terminal.shell-script") { typeRole("terminal scripts", shell) }
        if !roles.isEmpty { lines.append("Default apps: " + roles.joined(separator: "; ") + ".") }

        // Coding agents running inside apps.
        let agents = runningAgents()
        if !agents.isEmpty {
            lines.append("Coding agents running now: " + agents.joined(separator: "; ") + ". So \"my coding agent\" / \"my terminal\" means that app.")
        }

        // Installed apps by category.
        let apps = installedApps()
        var byCat: [String: [String]] = [:]
        for a in apps { byCat[a.category ?? "other", default: []].append(a.name) }
        lines.append("Installed apps by category:")
        for cat in byCat.keys.sorted(by: { ($0 == "other" ? "~" : $0) < ($1 == "other" ? "~" : $1) }) {
            let names = Array(Set(byCat[cat]!)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            lines.append("- \(cat): " + names.joined(separator: ", "))
        }
        lines.append("""
            When the user names a kind of app ("my email", "my browser", "my notes", "my coding agent", "my music"), \
            use theirs from this list: a Dock app that fits first (those are the ones they actually use), then the \
            default app for that role, then installed ones. \
            Open apps with open_app using these exact names. For any other app's direct controls, call \
            app_capabilities. If the user corrects you ("no, my email is X"), save it with remember.
            """)
        lines.append("</apps_on_this_mac>")
        return lines.joined(separator: "\n")
    }

    private static func displayName(_ url: URL) -> String {
        FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    /// Names of the Dock's and running apps, for the speech recognizer's vocabulary ("in Rex", not "interacts").
    static func spokenAppNames() -> [String] {
        var names = dockApps().map(\.name)
        names += NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
        var seen = Set<String>()
        return names.filter { $0.count > 1 && seen.insert($0.lowercased()).inserted }
    }

    private static func dockApps() -> [(name: String, url: URL?)] {
        guard let d = UserDefaults(suiteName: "com.apple.dock"),
              let items = d.array(forKey: "persistent-apps") as? [[String: Any]] else { return [] }
        return items.compactMap { item -> (String, URL?)? in
            guard let tile = item["tile-data"] as? [String: Any], let label = tile["file-label"] as? String else { return nil }
            let url = (tile["bundle-identifier"] as? String).flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            return (label, url)
        }
    }

    private static func installedApps() -> [AppInfo] {
        let fm = FileManager.default
        var dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"]
        // One level of folders inside /Applications (e.g. "Adobe Photoshop 2026/").
        if let subs = try? fm.contentsOfDirectory(atPath: "/Applications") {
            dirs += subs.filter { !$0.hasSuffix(".app") && !$0.hasPrefix(".") }.map { "/Applications/" + $0 }
        }
        var seen = Set<String>()
        var out: [AppInfo] = []
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let url = URL(fileURLWithPath: dir).appendingPathComponent(item)
                guard let b = Bundle(url: url), let id = b.bundleIdentifier, !seen.contains(id) else { continue }
                // Skip helpers and background-only apps.
                if (b.object(forInfoDictionaryKey: "LSUIElement") as? Bool) == true
                    || (b.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool) == true { continue }
                seen.insert(id)
                let cat = (b.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String)
                    .map { $0.replacingOccurrences(of: "public.app-category.", with: "") }
                out.append(AppInfo(name: displayName(url), bundleID: id, category: cat, url: url))
            }
        }
        return out
    }

    /// Finds coding-agent CLIs (claude, codex, gemini, aider, opencode, cursor-agent) and the app
    /// whose window they run in, by walking each process's parents up to a running app.
    private static func runningAgents() -> [String] {
        let known: [String: String] = ["claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI",
                                       "aider": "Aider", "opencode": "opencode", "cursor-agent": "Cursor Agent"]
        let procs = processTable()
        var appByPID: [pid_t: String] = [:]
        let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        for app in regular {
            appByPID[app.processIdentifier] = app.localizedName ?? app.bundleIdentifier ?? "?"
        }
        /// A helper process (e.g. a terminal's background server) belongs to the app whose bundle
        /// contains it, or whose bundle id appears in its path.
        func owningApp(_ pid: pid_t) -> String? {
            var buf = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
            let path = String(cString: buf)
            for app in regular {
                if let b = app.bundleURL?.path, path.hasPrefix(b + "/") { return app.localizedName }
                if let id = app.bundleIdentifier, id.count > 6, path.contains("/" + id + "/") { return app.localizedName }
            }
            return nil
        }
        var found: [String: Set<String>] = [:]   // app → agents
        for (pid, info) in procs {
            guard let agent = known[info.name] else { continue }
            var p = info.ppid
            var hops = 0
            var cur = pid
            while hops < 12, p > 1 {
                if let app = appByPID[p] ?? owningApp(p) { found[app, default: []].insert(agent); break }
                cur = p
                p = procs[p]?.ppid ?? 0
                hops += 1
            }
            _ = cur
        }
        return found.keys.sorted().map { "\($0) is running \(found[$0]!.sorted().joined(separator: ", "))" }
    }

    private static func processTable() -> [pid_t: (name: String, ppid: pid_t)] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count + 16)
        size = procs.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [:] }
        let n = size / MemoryLayout<kinfo_proc>.stride
        var out: [pid_t: (String, pid_t)] = [:]
        for i in 0..<n {
            var p = procs[i]
            let pid = p.kp_proc.p_pid
            let name = withUnsafePointer(to: &p.kp_proc.p_comm) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
            }
            out[pid] = (name, p.kp_eproc.e_ppid)
        }
        return out
    }
}
