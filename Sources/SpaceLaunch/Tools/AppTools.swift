import AppKit
import ApplicationServices
import Foundation

/// General tools for working any app the fastest way it allows, with nothing built per app:
///  - app_capabilities: an app's own direct controls: the URL schemes it registers, its
///    scripting dictionary (AppleScript commands), and its menu commands with keyboard shortcuts.
///  - web_search: quick web results, for finding the link to a song, video, page or item that an
///    app can then open or play.
final class AppTools: ToolProvider {
    init() {}

    /// S7: web search runs as Anthropic's server tool (inside the same API call: no client round
    /// trip, no scraping). Flipped off for the rest of the run if the organization has web search
    /// disabled (the API answers 400), and the DuckDuckGo tool below takes over.
    nonisolated(unsafe) static var serverSearchEnabled = true

    /// The server web search tool (current dynamic-filtering-capable version, called directly:
    /// `allowed_callers: ["direct"]` skips the code-execution filtering step, which is slower).
    static let serverSearchTool: JSON = [
        "type": "web_search_20260318",
        "name": "web_search",
        "max_uses": 3,
        "allowed_callers": ["direct"],
    ]

    var toolDefinitions: [JSON] {
        [Self.capabilitiesTool, Self.serverSearchEnabled ? Self.serverSearchTool : Self.ddgSearchTool]
    }

    static let capabilitiesTool: JSON =
        customTool(
            name: "app_capabilities",
            description: "Show an app's direct controls so you can drive it without clicking: URL schemes it handles (for open_url), its AppleScript commands (for run_applescript), and its menu commands with keyboard shortcuts (for key / menu_select). Works for any app; menus need the app running.",
            properties: ["app": ["type": "string", "description": "App name or bundle id."] as JSON],
            required: ["app"])

    /// Fallback when server web search isn't available: DuckDuckGo's HTML results.
    static let ddgSearchTool: JSON =
        customTool(
            name: "web_search",
            description: "Search the web and get the top results (title + link) without opening a browser. Use it to find the exact link for something an app should open or play, e.g. \"blinding lights the weeknd site:open.spotify.com/track\" or \"lofi beats site:youtube.com\".",
            properties: [
                "query": ["type": "string"] as JSON,
                "count": ["type": "integer", "description": "Results to return. Default 6, max 10."] as JSON,
            ],
            required: ["query"])

    func handles(name: String, toolset: String?) -> Bool {
        // A client-side web_search call only happens with the DuckDuckGo fallback declared; it
        // stays handled either way so a stray call still gets results.
        toolset == nil && (name == "app_capabilities" || name == "web_search")
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        let started = CFAbsoluteTimeGetCurrent()
        defer { LaunchLog.shared.event("tool", ["tool": name, "ms": Int((CFAbsoluteTimeGetCurrent() - started) * 1000)]) }
        switch name {
        case "app_capabilities":
            guard let q = input.string("app"), let url = SystemTools.resolveAppURL(q) else {
                throw ToolError("No app found for \"\(input.string("app") ?? "")\".")
            }
            return .ok(await AppIntrospect.describe(appURL: url, includeMenus: true))
        case "web_search":
            guard let q = input.string("query"), !q.isEmpty else { throw ToolError("Missing `query`.") }
            let results = await WebSearch.search(q, count: max(1, min(10, input.int("count") ?? 6)))
            if results.isEmpty { return .error("No results (or the search didn't respond).") }
            return .ok(results.enumerated().map { "\($0.offset + 1). \($0.element.title)\n   \($0.element.url)" }.joined(separator: "\n"))
        default:
            throw ToolError("Unknown tool \(name)")
        }
    }
}

/// Reads an app's direct controls from the app itself.
enum AppIntrospect {
    private static let cacheLock = NSLock()
    private static var sdefCache: [String: [String]] = [:]

    /// URL schemes the app declares, minus sign-in/OAuth plumbing.
    static func urlSchemes(_ url: URL) -> [String] {
        guard let b = Bundle(url: url),
              let types = b.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] else { return [] }
        let all = types.flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }
        let junk = ["auth", "oauth", "googleusercontent", "msal", "fb", "com.", "db-", "stripe", "utm", "redirect"]
        var seen = Set<String>()
        return all.filter { s in
            let l = s.lowercased()
            guard !junk.contains(where: { l.contains($0) }), !["http", "https", "file"].contains(l), seen.insert(l).inserted else { return false }
            return true
        }
    }

    /// AppleScript commands from the app's scripting dictionary (Standard Suite left out),
    /// e.g. ["play track <text>: Start playback of a track"]. Cached per app version.
    static func scriptCommands(_ url: URL) -> [String] {
        let b = Bundle(url: url)
        let key = url.path + "|" + ((b?.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "")
        cacheLock.lock()
        if let c = sdefCache[key] { cacheLock.unlock(); return c }
        cacheLock.unlock()
        var out: [String] = []
        let scriptable = (b?.object(forInfoDictionaryKey: "NSAppleScriptEnabled") as? Bool) == true
            || (b?.object(forInfoDictionaryKey: "OSAScriptingDefinition") != nil)
        if scriptable, let xml = SysProcess.runSync("/usr/bin/sdef", [url.path], timeout: 5),
           let doc = try? XMLDocument(xmlString: xml, options: []) {
            let suites = (try? doc.nodes(forXPath: "//suite")) ?? []
            for case let suite as XMLElement in suites {
                let suiteName = suite.attribute(forName: "name")?.stringValue ?? ""
                if ["Standard Suite", "Text Suite", "Type Definitions", "Type Names Suite"].contains(suiteName) { continue }
                for cmd in suite.elements(forName: "command") {
                    guard let name = cmd.attribute(forName: "name")?.stringValue else { continue }
                    var line = name
                    if let p = cmd.elements(forName: "direct-parameter").first,
                       let t = p.attribute(forName: "type")?.stringValue { line += " <\(t)>" }
                    var params: [String] = []
                    for p in cmd.elements(forName: "parameter") {
                        if let n = p.attribute(forName: "name")?.stringValue { params.append(n) }
                    }
                    if !params.isEmpty { line += " (" + params.joined(separator: ", ") + ")" }
                    if let d = cmd.attribute(forName: "description")?.stringValue, !d.isEmpty { line += ": " + d }
                    out.append(line)
                }
            }
        }
        cacheLock.lock(); sdefCache[key] = out; cacheLock.unlock()
        return out
    }

    /// Menu commands with shortcuts, read through Accessibility (the app must be running).
    @MainActor
    static func menuShortcuts(bundleID: String, limit: Int = 160) -> [String] {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return [] }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(el, 1.0)
        func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
        }
        func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
        guard let bar = attr(el, kAXMenuBarAttribute) else { return [] }
        var out: [String] = []
        for top in children(bar as! AXUIElement).dropFirst() {   // skip the Apple menu
            guard let topTitle = attr(top, kAXTitleAttribute) as? String, !topTitle.isEmpty else { continue }
            func walk(_ menuItem: AXUIElement, path: String, depth: Int) {
                for menu in children(menuItem) {
                    for item in children(menu) {
                        guard out.count < limit, let title = attr(item, kAXTitleAttribute) as? String, !title.isEmpty else { continue }
                        let p = path + " > " + title
                        if let ch = attr(item, "AXMenuItemCmdChar") as? String, !ch.isEmpty {
                            let mods = (attr(item, "AXMenuItemCmdModifiers") as? Int) ?? 0
                            out.append("\(p)  [\(shortcut(ch, mods))]")
                        } else if depth < 1, !children(item).isEmpty {
                            walk(item, path: p, depth: depth + 1)
                        } else {
                            out.append(p)
                        }
                    }
                }
            }
            walk(top, path: topTitle, depth: 0)
        }
        return out
    }

    /// AX modifier bits: 1 shift, 2 option, 4 control, 8 = no command.
    private static func shortcut(_ ch: String, _ mods: Int) -> String {
        var s = ""
        if mods & 4 != 0 { s += "ctrl+" }
        if mods & 2 != 0 { s += "alt+" }
        if mods & 1 != 0 { s += "shift+" }
        if mods & 8 == 0 { s += "super+" }
        let key: String
        switch ch {
        case "\r": key = "Return"
        case "\u{1b}": key = "Escape"
        case " ": key = "space"
        case "\u{8}", "\u{7f}": key = "BackSpace"
        default: key = ch.lowercased()
        }
        return s + key
    }

    static func describe(appURL url: URL, includeMenus: Bool) async -> String {
        let b = Bundle(url: url)
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        let id = b?.bundleIdentifier ?? "?"
        var parts = ["\(name) (\(id))"]
        let schemes = urlSchemes(url)
        parts.append("URL schemes: " + (schemes.isEmpty ? "none" : schemes.map { "\($0):" }.joined(separator: " ")))
        let cmds = scriptCommands(url)
        parts.append(cmds.isEmpty ? "AppleScript: not scriptable"
                     : "AppleScript commands (tell application \"\(name)\" to …):\n  " + cmds.prefix(60).joined(separator: "\n  "))
        if includeMenus {
            let menus = await MainActor.run { menuShortcuts(bundleID: id) }
            parts.append(menus.isEmpty ? "Menus: (app not running)" : "Menu commands:\n  " + menus.joined(separator: "\n  "))
        }
        return parts.joined(separator: "\n")
    }
}

/// Quick web results from DuckDuckGo's HTML page (no API key, no browser).
enum WebSearch {
    struct Result { let title: String; let url: String }

    static func search(_ query: String, count: Int) async -> [Result] {
        var comps = URLComponents(string: "https://html.duckduckgo.com/html/")!
        comps.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps.url else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return [] }
        let html = String(decoding: data, as: UTF8.self)
        // <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=<encoded url>&...">Title</a>
        guard let re = try? NSRegularExpression(pattern: #"class="result__a"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#,
                                                options: [.dotMatchesLineSeparators]) else { return [] }
        var out: [Result] = []
        var seen = Set<String>()
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let hr = Range(m.range(at: 1), in: html), let tr = Range(m.range(at: 2), in: html) else { continue }
            var link = String(html[hr]).replacingOccurrences(of: "&amp;", with: "&")
            if let c = URLComponents(string: link.hasPrefix("//") ? "https:" + link : link),
               let u = c.queryItems?.first(where: { $0.name == "uddg" })?.value { link = u }
            guard link.hasPrefix("http"), !link.contains("duckduckgo.com/y.js"), seen.insert(link).inserted else { continue }
            let title = String(html[tr]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&#x27;", with: "'")
                .replacingOccurrences(of: "&quot;", with: "\"").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(Result(title: title, url: link))
            if out.count >= count { break }
        }
        return out
    }
}
