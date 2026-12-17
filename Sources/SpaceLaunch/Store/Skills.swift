import AppKit
import ApplicationServices

/// A learned workflow ("skill"): a markdown file in ~/Library/Application Support/SpaceLaunch/skills/
/// with human steps, inputs, how to verify, and a machine replay list (JSON block).
struct Skill: Equatable {
    struct Input: Codable, Equatable {
        var name: String
        var description: String
        var example: String
    }
    var name: String
    var title: String
    var description: String
    var appBundleID: String?
    var appName: String?
    var inputs: [Input]
    var stepsMarkdown: String
    var verify: String
    var replay: [TeachStep]
    var created: Date = Date()

    var inputNames: [String] { inputs.map(\.name) }

    /// One line for list_skills / context injection.
    var oneLine: String {
        let args = inputs.isEmpty ? "" : "(" + inputs.map(\.name).joined(separator: ", ") + ")"
        let app = appName.map { " [\($0)]" } ?? ""
        return "\(name)\(args)\(app): \(description)"
    }

    // MARK: file format

    func render() -> String {
        var s = "---\n"
        s += "name: \(name)\n"
        s += "title: \(title.replacingOccurrences(of: "\n", with: " "))\n"
        if let appBundleID { s += "app: \(appBundleID)\n" }
        if let appName { s += "app_name: \(appName)\n" }
        s += "description: \(description.replacingOccurrences(of: "\n", with: " "))\n"
        s += "inputs: \(inputs.map(\.name).joined(separator: ", "))\n"
        s += "created: \(ISO8601DateFormatter().string(from: created))\n"
        s += "---\n\n"
        s += "# \(title)\n\n\(description)\n\n"
        s += "## Inputs\n"
        if inputs.isEmpty { s += "None.\n" }
        for i in inputs { s += "- `\(i.name)`: \(i.description)" + (i.example.isEmpty ? "" : " (e.g. “\(i.example)”)") + "\n" }
        s += "\n## Steps\n\(stepsMarkdown.trimmingCharacters(in: .whitespacesAndNewlines))\n\n"
        s += "## How to verify\n\(verify.trimmingCharacters(in: .whitespacesAndNewlines))\n\n"
        s += "## Replay\nMachine steps for `run_skill` (AX-first by element description, pixel fallback). `{{name}}` = input.\n\n"
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let json = (try? enc.encode(replay)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        s += "```json\n\(json)\n```\n"
        let inputsJSON = (try? enc.encode(inputs)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        s += "\n<!-- inputs-json\n\(inputsJSON)\n-->\n"
        return s
    }

    static func parse(_ text: String) -> Skill? {
        guard text.hasPrefix("---") else { return nil }
        let lines = text.components(separatedBy: "\n")
        var front: [String: String] = [:]
        var i = 1
        while i < lines.count, lines[i] != "---" {
            let l = lines[i]
            if let c = l.firstIndex(of: ":") {
                front[String(l[..<c]).trimmingCharacters(in: .whitespaces)] = String(l[l.index(after: c)...]).trimmingCharacters(in: .whitespaces)
            }
            i += 1
        }
        guard let name = front["name"], !name.isEmpty else { return nil }
        func section(_ title: String) -> String {
            guard let r = text.range(of: "\n## \(title)\n") else { return "" }
            let rest = text[r.upperBound...]
            let end = rest.range(of: "\n## ")?.lowerBound ?? rest.endIndex
            return String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var replay: [TeachStep] = []
        if let r = text.range(of: "\n## Replay\n"), let open = text.range(of: "```json\n", range: r.upperBound..<text.endIndex),
           let close = text.range(of: "\n```", range: open.upperBound..<text.endIndex) {
            replay = (try? JSONDecoder().decode([TeachStep].self, from: Data(text[open.upperBound..<close.lowerBound].utf8))) ?? []
        }
        var inputs: [Input] = []
        if let r = text.range(of: "<!-- inputs-json\n"), let e = text.range(of: "\n-->", range: r.upperBound..<text.endIndex) {
            inputs = (try? JSONDecoder().decode([Input].self, from: Data(text[r.upperBound..<e.lowerBound].utf8))) ?? []
        } else if let raw = front["inputs"], !raw.isEmpty {
            inputs = raw.split(separator: ",").map { Input(name: $0.trimmingCharacters(in: .whitespaces), description: "", example: "") }
        }
        return Skill(name: name, title: front["title"] ?? name, description: front["description"] ?? "",
                     appBundleID: front["app"], appName: front["app_name"], inputs: inputs,
                     stepsMarkdown: section("Steps"), verify: section("How to verify"), replay: replay,
                     created: front["created"].flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date())
    }
}

enum Skills {
    /// Overridable for tests.
    nonisolated(unsafe) static var directory: URL = {
        let d = AppPaths.support.appendingPathComponent("skills", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func slug(_ s: String) -> String {
        let lowered = s.lowercased().map { c -> Character in (c.isLetter || c.isNumber) && c.isASCII ? c : "-" }
        let collapsed = String(lowered).replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "skill" : String(collapsed.prefix(60))
    }

    static func url(for name: String) -> URL { directory.appendingPathComponent(slug(name) + ".md") }

    static func save(_ skill: Skill) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try skill.render().write(to: url(for: skill.name), atomically: true, encoding: .utf8)
    }

    static func load(_ name: String) -> Skill? {
        if let t = try? String(contentsOf: url(for: name), encoding: .utf8), let s = Skill.parse(t) { return s }
        // Loose match: title or name contains the query.
        let q = slug(name)
        return list().first { slug($0.name) == q } ?? list().first { slug($0.title).contains(q) || q.contains(slug($0.name)) }
    }

    @discardableResult
    static func delete(_ name: String) -> Bool { (try? FileManager.default.removeItem(at: url(for: name))) != nil }

    /// All skills, sorted by name (deterministic).
    static func list() -> [Skill] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "md" }
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .compactMap(Skill.parse)
            .sorted { $0.name < $1.name }
    }

    /// Context block for the conversation: skills for the frontmost app first, then the rest
    /// (names only). Empty if there are none.
    static func contextText(forBundleID bundleID: String?) -> String {
        let all = list()
        guard !all.isEmpty else { return "" }
        let forApp = all.filter { $0.appBundleID != nil && $0.appBundleID == bundleID }
        let others = all.filter { !forApp.contains($0) }
        var s = "Skills the user taught you (run one with run_skill; it replays their exact steps fast):"
        if !forApp.isEmpty {
            s += "\nFor the frontmost app:"
            for k in forApp.prefix(12) { s += "\n- " + k.oneLine }
        }
        if !others.isEmpty {
            s += forApp.isEmpty ? "" : "\nOther skills:"
            for k in others.prefix(30) { s += "\n- " + k.oneLine }
        }
        return s
    }

    // MARK: generation

    /// (system, user prompt, JSON schema) -> JSON text.
    typealias LLM = (_ system: String, _ prompt: String, _ schema: JSON) async throws -> String

    /// One cheap Haiku call with structured output.
    static func claudeLLM(client: ClaudeClient = ClaudeClient()) -> LLM {
        return { system, prompt, schema in
            let body: JSON = [
                "model": "claude-haiku-5-5",
                "max_tokens": 4000,
                "thinking": ["type": "disabled"] as JSON,
                "output_config": ["effort": "low", "format": ["type": "json_schema", "schema": schema] as JSON] as JSON,
                "system": [["type": "text", "text": system]] as [JSON],
                "messages": [["role": "user", "content": prompt]] as [JSON],
            ]
            let r = try await client.stream(body: body, betas: [], handlers: ClaudeClient.Handlers())
            let text = r.content.filter { $0.string("type") == "text" }.compactMap { $0.string("text") }.joined()
            guard !text.isEmpty else { throw ToolError("empty response (\(r.stopReason ?? "?"))") }
            return text
        }
    }

    static let generationSchema: JSON = [
        "type": "object",
        "properties": [
            "name": ["type": "string", "description": "short kebab-case id, e.g. send-weekly-report"] as JSON,
            "title": ["type": "string", "description": "what the user would say to run it, e.g. Send the weekly report"] as JSON,
            "description": ["type": "string", "description": "one sentence: what it does and when to use it"] as JSON,
            "inputs": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "name": ["type": "string"] as JSON,
                        "description": ["type": "string"] as JSON,
                        "example": ["type": "string"] as JSON,
                    ] as JSON,
                    "required": ["name", "description", "example"],
                    "additionalProperties": false,
                ] as JSON,
            ] as JSON,
            "steps_markdown": ["type": "string", "description": "numbered human-readable steps"] as JSON,
            "verify": ["type": "string", "description": "how to check it worked (what should be visible)"] as JSON,
            "replay": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "source_step": ["type": "integer", "description": "index into the recorded steps"] as JSON,
                        "text": ["type": "string", "description": "for type steps: the text with {{input}} placeholders, else empty"] as JSON,
                    ] as JSON,
                    "required": ["source_step", "text"],
                    "additionalProperties": false,
                ] as JSON,
            ] as JSON,
        ] as JSON,
        "required": ["name", "title", "description", "inputs", "steps_markdown", "verify", "replay"],
        "additionalProperties": false,
    ]

    static let generationSystem = """
    You turn a recording of a user's clicks and keystrokes on their Mac into a reusable skill for a \
    computer-use agent. Keep only the steps that matter (drop accidental clicks, stray scrolls and \
    corrections), in order. Typed text that would change between runs (a recipient, a message, a \
    search term, a date) becomes an input: give it a short snake_case name and write the type step's \
    text with {{name}} where it goes. Text that is always the same stays literal. Replay entries refer \
    to the recorded steps by their index; use text "" for non-type steps.
    """

    static func prompt(for steps: [TeachStep], hint: String?) -> String {
        var p = ""
        if let hint, !hint.isEmpty { p += "The user called this: \(hint)\n\n" }
        p += "Recorded steps (index: action):\n"
        for (i, s) in steps.enumerated() {
            var line = "\(i): \(s.description)"
            if let e = s.element {
                var extra: [String] = []
                if let r = e.role { extra.append("role \(r)") }
                if let h = e.help { extra.append("help “\(h)”") }
                if !extra.isEmpty { line += " [" + extra.joined(separator: ", ") + "]" }
            }
            p += line + "\n"
        }
        return p
    }

    /// Recording → skill. Uses `llm` to name it, pick inputs and drop noise; falls back to a
    /// literal replay of every step if the call fails.
    static func generate(from steps: [TeachStep], hint: String?, llm: LLM?) async -> Skill {
        let app = dominantApp(steps)
        var fallback = Skill(
            name: slug(hint ?? "\(app.name ?? "task") \(DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .short))"),
            title: hint ?? "Recorded task in \(app.name ?? "an app")",
            description: hint.map { "Replays the steps the user showed for: \($0)." } ?? "Replays a recorded sequence of \(steps.count) steps.",
            appBundleID: app.bundleID, appName: app.name, inputs: [],
            stepsMarkdown: steps.enumerated().map { "\($0.offset + 1). \($0.element.description)" }.joined(separator: "\n"),
            verify: "The result of the last step is visible.",
            replay: steps)
        guard let llm else { return fallback }
        do {
            let raw = try await llm(generationSystem, prompt(for: steps, hint: hint), generationSchema)
            guard let obj = parseJSONObject(raw) else { throw ToolError("unparseable skill JSON") }
            var replay: [TeachStep] = []
            for item in (obj["replay"] as? [JSON]) ?? [] {
                guard let idx = item.int("source_step"), idx >= 0, idx < steps.count else { continue }
                var s = steps[idx]
                if s.kind == .type, let t = item.string("text"), !t.isEmpty { s.text = t }
                replay.append(s)
            }
            if replay.isEmpty { replay = steps }
            let inputs: [Skill.Input] = ((obj["inputs"] as? [JSON]) ?? []).compactMap { j in
                guard let n = j.string("name"), !n.isEmpty else { return nil }
                return Skill.Input(name: n, description: j.string("description") ?? "", example: j.string("example") ?? "")
            }
            let name = slug(obj.string("name") ?? fallback.name)
            fallback.name = name
            fallback.title = obj.string("title") ?? fallback.title
            fallback.description = obj.string("description") ?? fallback.description
            fallback.inputs = inputs
            fallback.stepsMarkdown = obj.string("steps_markdown") ?? fallback.stepsMarkdown
            fallback.verify = obj.string("verify") ?? fallback.verify
            fallback.replay = replay
            return fallback
        } catch {
            LaunchLog.shared.event("teach.generate_failed", ["error": "\(error)"])
            return fallback
        }
    }

    static func parseJSONObject(_ raw: String) -> JSON? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = s.firstIndex(of: "{"), let b = s.lastIndex(of: "}") { s = String(s[a...b]) }
        return (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? JSON
    }

    static func dominantApp(_ steps: [TeachStep]) -> (bundleID: String?, name: String?) {
        var counts: [String: Int] = [:], names: [String: String] = [:]
        for s in steps { if let b = s.bundleID { counts[b, default: 0] += 1; if let n = s.appName { names[b] = n } } }
        guard let best = counts.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value })?.key else { return (nil, nil) }
        return (best, names[best])
    }

    /// Replaces {{name}} placeholders. Unknown placeholders are left as-is (reported by the runner).
    static func fill(_ text: String, _ inputs: [String: String]) -> String {
        var out = text
        for (k, v) in inputs { out = out.replacingOccurrences(of: "{{\(k)}}", with: v) }
        return out
    }

    static func missingPlaceholders(_ text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "\\{\\{([A-Za-z0-9_\\-]+)\\}\\}") else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }
}

// MARK: - Replay

/// Replays a skill: AX-first (find each element again by its recorded description), pixel
/// fallback (recorded offset inside the same window), all input tagged as SpaceLaunch's own.
final class SkillRunner {
    struct Options {
        var elementTimeout: Double = 4.0
        var stepDelay: Double = 0.25
        var allowPixelFallback = true
    }

    struct Result {
        var ok: Bool
        var log: [String]
        var text: String { log.joined(separator: "\n") }
    }

    private let options: Options
    private let axQueue = DispatchQueue(label: "spacelaunch.skill.ax", qos: .userInitiated)

    init(options: Options = Options()) { self.options = options }

    func run(_ skill: Skill, inputs: [String: String]) async -> Result {
        var log: [String] = []
        // Fill placeholders; refuse up front if an input is missing.
        var steps = skill.replay
        var missing: Set<String> = []
        for i in steps.indices {
            if let t = steps[i].text {
                steps[i].text = Skills.fill(t, inputs)
                missing.formUnion(Skills.missingPlaceholders(steps[i].text!))
            }
        }
        if !missing.isEmpty {
            return Result(ok: false, log: ["Missing inputs: \(missing.sorted().joined(separator: ", ")). Call run_skill again with them."])
        }
        var i = 0
        while i < steps.count {
            let s = steps[i]
            // Menu bar item followed by menu items: select the whole path by AX at once.
            if s.kind == .click, s.element?.role == "AXMenuBarItem" {
                var path = [s.element?.bestLabel ?? ""]
                var j = i + 1
                while j < steps.count, steps[j].kind == .click, steps[j].element?.role == "AXMenuItem" {
                    path.append(steps[j].element?.bestLabel ?? ""); j += 1
                }
                if path.count > 1 {
                    let r = await menuPath(path, bundleID: s.bundleID)
                    log.append("\(i + 1)-\(j). Menu \(path.joined(separator: " > ")): \(r.note)")
                    if !r.ok { return Result(ok: false, log: log + ["Stopped at step \(i + 1). Finish the rest yourself (see the skill's steps)."]) }
                    i = j
                    try? await Task.sleep(nanoseconds: UInt64(options.stepDelay * 1e9))
                    continue
                }
            }
            let r: (ok: Bool, note: String)
            do { r = try await perform(s) } catch {
                r = (false, (error as? ToolError)?.message ?? "\(error)")
            }
            log.append("\(i + 1). \(s.description): \(r.note)")
            if !r.ok { return Result(ok: false, log: log + ["Stopped at step \(i + 1). Finish the rest yourself (see the skill's steps)."]) }
            i += 1
            try? await Task.sleep(nanoseconds: UInt64(options.stepDelay * 1e9))
        }
        return Result(ok: true, log: log)
    }

    // MARK: steps

    private func perform(_ s: TeachStep) async throws -> (ok: Bool, note: String) {
        switch s.kind {
        case .wait:
            try await Task.sleep(nanoseconds: UInt64((s.seconds ?? 1) * 1e9))
            return (true, "waited")
        case .openApp:
            guard let b = s.bundleID else { return (true, "skipped (no app)") }
            return try await activate(bundleID: b) ? (true, "frontmost") : (false, "couldn't bring \(s.appName ?? b) forward")
        case .click, .doubleClick, .rightClick:
            return try await click(s)
        case .type:
            let pid = try await frontTarget(s)
            if let e = s.element, e.hasLabels || e.role != nil, s.element?.role != "AXSecureTextField" {
                // Make sure the field that had focus when recording has it now.
                if let hit = await find(e, pid: pid, offset: s.offset, timeout: 1.0) {
                    let el = hit.0
                    let focused = await onAX(pid) { TeachAX.element(TeachAX.copy(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)).map { CFEqual($0, el) } ?? false }
                    if !focused { _ = await onAX(pid) { AXSafe.set(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) } }
                }
            }
            if let m = Focus.keystrokeMismatch() { throw ToolError(m) }
            try TeachInput.type(s.text ?? "")
            return (true, "typed \(s.text?.count ?? 0) chars")
        case .key:
            if s.bundleID != nil { _ = try await frontTarget(s) }
            if let m = Focus.keystrokeMismatch() { throw ToolError(m) }
            try TeachInput.keys(s.keys ?? "")
            return (true, "pressed")
        case .scroll:
            let pid = try await frontTarget(s)
            let p = await pixelPoint(s, pid: pid) ?? s.point.map { CGPoint(x: $0[0], y: $0[1]) }
            guard let p else { return (false, "no scroll position") }
            try TeachInput.scroll(at: p, lines: s.scrollLines ?? 0)
            return (true, "scrolled")
        }
    }

    private func click(_ s: TeachStep) async throws -> (ok: Bool, note: String) {
        let pid = try await frontTarget(s)
        if let want = s.element, want.hasLabels || want.role != nil {
            if let hit = await find(want, pid: pid, offset: s.offset, timeout: options.elementTimeout) {
                let (el, d) = hit
                let center = d.frame.map { CGPoint(x: $0[0] + $0[2] / 2, y: $0[1] + $0[3] / 2) }
                if s.kind == .click, Self.pressRoles.contains(d.role ?? ""),
                   await onAX(pid, { TeachAX.actions(el).contains(kAXPressAction) }) {
                    try Guards.shared.checkBeforeInput()
                    let err = await onAX(pid) { AXSafe.perform(el, kAXPressAction as CFString) }
                    if err == .success { return (true, "AX press on \(d.summary)") }
                }
                if s.kind == .rightClick, await onAX(pid, { TeachAX.actions(el).contains(kAXShowMenuAction) }) {
                    try Guards.shared.checkBeforeInput()
                    if await onAX(pid, { AXSafe.perform(el, kAXShowMenuAction as CFString) }) == .success {
                        return (true, "AX menu on \(d.summary)")
                    }
                }
                if let c = center, Self.onScreen(c) {
                    try TeachInput.click(at: c, right: s.kind == .rightClick, count: s.kind == .doubleClick ? 2 : 1)
                    return (true, "clicked \(d.summary) (found by AX)")
                }
            }
        }
        guard options.allowPixelFallback, let p = await pixelPoint(s, pid: pid) else {
            return (false, "couldn't find the \(s.element?.summary ?? "target")")
        }
        try TeachInput.click(at: p, right: s.kind == .rightClick, count: s.kind == .doubleClick ? 2 : 1)
        return (true, "clicked at (\(Int(p.x)), \(Int(p.y))) by position (AX match not found)")
    }

    static let pressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXLink",
        "AXDisclosureTriangle", "AXTab",
    ]

    static func onScreen(_ p: CGPoint) -> Bool {
        var count: UInt32 = 0
        var id: CGDirectDisplayID = 0
        return CGGetDisplaysWithPoint(p, 1, &id, &count) == .success && count > 0
    }

    /// Recorded window offset applied to the same window now (or the recorded global point).
    private func pixelPoint(_ s: TeachStep, pid: pid_t) async -> CGPoint? {
        if let off = s.offset {
            let wf: CGRect? = await onAX(pid) {
                let app = AXUIElementCreateApplication(pid)
                let windows = (TeachAX.copy(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
                let match = windows.first { TeachAX.string($0, kAXTitleAttribute) == s.windowTitle && s.windowTitle != nil }
                return (match ?? Focus.mainWindow(app)).flatMap(TeachAX.frame)
            }
            if let wf { return CGPoint(x: wf.minX + off[0], y: wf.minY + off[1]) }
        }
        return s.point.map { CGPoint(x: $0[0], y: $0[1]) }
    }

    /// Brings the step's app forward (launching it if needed). Returns its pid.
    private func frontTarget(_ s: TeachStep) async throws -> pid_t {
        if let b = s.bundleID {
            guard try await activate(bundleID: b) else { throw ToolError("Couldn't bring \(s.appName ?? b) to the front.") }
            if let app = Self.runningApp(b) { return app.processIdentifier }
        }
        guard let front = NSWorkspace.shared.frontmostApplication else { throw ToolError("No frontmost app.") }
        return front.processIdentifier
    }

    private func activate(bundleID: String) async throws -> Bool {
        try Guards.shared.checkBeforeInput()
        if let app = Self.runningApp(bundleID) {
            if Focus.isFrontmost(app.processIdentifier) { Focus.intendedPID = app.processIdentifier; return true }
            return await Focus.ensureFrontmost(pid: app.processIdentifier)
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        for _ in 0..<40 {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first, app.isFinishedLaunching {
                return await Focus.ensureFrontmost(pid: app.processIdentifier)
            }
            try? await Task.sleep(nanoseconds: 125_000_000)
        }
        return false
    }

    /// The running app for a bundle id; our own process first (a second copy of SpaceLaunch can
    /// share the bundle id).
    static func runningApp(_ bundleID: String) -> NSRunningApplication? {
        if bundleID == Bundle.main.bundleIdentifier { return NSRunningApplication.current }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }

    // MARK: AX search

    /// AX work for `pid`: on the AX queue, except for our own process, whose AX requests AppKit
    /// answers in-process and only correctly on the main thread.
    private func onAX<T>(_ pid: pid_t, _ body: @escaping () -> T) async -> T {
        if pid == getpid() { return await MainActor.run { body() } }
        return await withCheckedContinuation { c in axQueue.async { c.resume(returning: body()) } }
    }

    /// Polls the app's AX tree for the best match until `timeout`.
    func find(_ want: ElementDescription, pid: pid_t, offset: [Double]?, timeout: Double) async -> (AXUIElement, ElementDescription)? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let hit = await onAX(pid, { Self.search(want, pid: pid, offset: offset) }) { return hit }
            try? await Task.sleep(nanoseconds: 250_000_000)
        } while Date() < deadline
        return nil
    }

    static func search(_ want: ElementDescription, pid: pid_t, offset: [Double]?) -> (AXUIElement, ElementDescription)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        var roots: [AXUIElement] = []
        let windows = (TeachAX.copy(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let titled = windows.filter { want.windowTitle != nil && TeachAX.string($0, kAXTitleAttribute) == want.windowTitle }
        roots = titled + windows.filter { w in !titled.contains { CFEqual($0, w) } }
        if ["AXMenuItem", "AXMenuBarItem"].contains(want.role ?? ""), let mb = TeachAX.element(TeachAX.copy(app, kAXMenuBarAttribute)) {
            roots.append(mb)
        }
        var best: (el: AXUIElement, d: ElementDescription, score: Int, dist: Double)?
        var queue: [(AXUIElement, Int, CGRect?)] = roots.map { ($0, 0, TeachAX.frame($0)) }
        var visited = 0
        let started = Date()
        while !queue.isEmpty, visited < 8000, Date().timeIntervalSince(started) < 2.5 {
            let (el, depth, winFrame) = queue.removeFirst()
            visited += 1
            let d = TeachAX.fields(el)
            var sc = score(candidate: d, want: want)
            var dist = Double.infinity
            if let off = offset, let f = d.frame, let wf = winFrame {
                let c = CGPoint(x: f[0] + f[2] / 2 - wf.minX, y: f[1] + f[3] / 2 - wf.minY)
                dist = hypot(c.x - off[0], c.y - off[1])
                // Inside the element counts as on target.
                let inside = off[0] >= f[0] - wf.minX && off[0] <= f[0] - wf.minX + f[2] && off[1] >= f[1] - wf.minY && off[1] <= f[1] - wf.minY + f[3]
                if sc > 0 { sc += inside || dist < 8 ? 25 : dist < 40 ? 12 : dist < 120 ? 4 : 0 }
            }
            if sc >= threshold(want), best == nil || sc > best!.score || (sc == best!.score && dist < best!.dist) {
                best = (el, d, sc, dist)
            }
            if depth < 40, let kids = TeachAX.copy(el, kAXChildrenAttribute) as? [AXUIElement] {
                for k in kids { queue.append((k, depth + 1, winFrame)) }
            }
        }
        guard let b = best else { return nil }
        return (b.el, b.d)
    }

    static func threshold(_ want: ElementDescription) -> Int { want.hasLabels ? 45 : 22 }

    static func norm(_ s: String?) -> String? {
        guard let s else { return nil }
        let t = s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "…:")))
        return t.isEmpty ? nil : t
    }

    /// Match score of a candidate against the recorded description (0 = different role).
    static func score(candidate c: ElementDescription, want w: ElementDescription) -> Int {
        var s = 0
        let idMatch = w.identifier != nil && !(w.identifier ?? "").isEmpty && c.identifier == w.identifier
        if idMatch { s += 100 }
        if let wr = w.role {
            if c.role == wr { s += 10 } else if !idMatch { return 0 }
        }
        let pairs: [(String?, String?, Int)] = [(w.title, c.title, 50), (w.label, c.label, 50), (w.placeholder, c.placeholder, 40), (w.help, c.help, 35)]
        var labelHit = false
        for (a, b, weight) in pairs {
            guard let a = norm(a) else { continue }
            if let b = norm(b) {
                if a == b { s += weight; if weight >= 50 { labelHit = true } } else if a.count >= 3, b.count >= 3, a.contains(b) || b.contains(a) { s += weight / 3 }
            }
        }
        // Apps move text between title and description: count a cross match.
        if !labelHit, let wl = norm(w.title ?? w.label), wl == norm(c.label) || wl == norm(c.title) { s += 40; labelHit = true }
        if !labelHit, ["AXStaticText", "AXCell"].contains(w.role ?? ""), let wv = norm(w.value), wv == norm(c.value) { s += 50 }
        return s
    }

    // MARK: menus

    private func menuPath(_ path: [String], bundleID: String?) async -> (ok: Bool, note: String) {
        do {
            let pid = try await frontTarget(TeachStep(kind: .openApp, bundleID: bundleID))
            try Guards.shared.checkBeforeInput()
            return await onAX(pid) {
                let app = AXUIElementCreateApplication(pid)
                guard var cur = TeachAX.element(TeachAX.copy(app, kAXMenuBarAttribute)) else { return (false, "no menu bar") }
                for (n, title) in path.enumerated() {
                    var container = cur
                    // Menu items live under an AXMenu child.
                    if n > 0, let kids = TeachAX.copy(cur, kAXChildrenAttribute) as? [AXUIElement],
                       let menu = kids.first(where: { (TeachAX.copy($0, kAXRoleAttribute) as? String) == kAXMenuRole }) { container = menu }
                    let items = (TeachAX.copy(container, kAXChildrenAttribute) as? [AXUIElement]) ?? []
                    guard let hit = items.first(where: { SkillRunner.norm(TeachAX.string($0, kAXTitleAttribute)) == SkillRunner.norm(title) }) else {
                        return (false, "menu item “\(title)” not found")
                    }
                    cur = hit
                }
                let err = AXSafe.perform(cur, kAXPressAction as CFString)
                return err == .success ? (true, "selected by AX") : (false, "AX press failed (\(err.rawValue))")
            }
        } catch {
            return (false, (error as? ToolError)?.message ?? "\(error)")
        }
    }
}

// MARK: - Input posting (tagged as SpaceLaunch's own)

enum TeachInput {
    private static func post(_ e: CGEvent?) throws {
        guard let e else { throw ToolError("Couldn't create the input event.") }
        try Guards.shared.checkBeforeInput()
        e.setIntegerValueField(.eventSourceUserData, value: Guards.syntheticEventTag)
        Guards.shared.noteSyntheticEvent()
        e.post(tap: .cghidEventTap)
    }

    static func click(at p: CGPoint, right: Bool = false, count: Int = 1) throws {
        let src = CGEventSource(stateID: .hidSystemState)
        let (down, up): (CGEventType, CGEventType) = right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        let button: CGMouseButton = right ? .right : .left
        try post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: button))
        usleep(30_000)
        for n in 1...max(1, count) {
            let d = CGEvent(mouseEventSource: src, mouseType: down, mouseCursorPosition: p, mouseButton: button)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            try post(d)
            usleep(20_000)
            let u = CGEvent(mouseEventSource: src, mouseType: up, mouseCursorPosition: p, mouseButton: button)
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            try post(u)
            usleep(40_000)
        }
    }

    static func type(_ text: String) throws {
        let src = CGEventSource(stateID: .hidSystemState)
        // Newlines and tabs as real keys; the rest as unicode chunks.
        var buf = ""
        func flush() throws {
            guard !buf.isEmpty else { return }
            let units = Array(buf.utf16)
            var i = 0
            while i < units.count {
                var chunk = Array(units[i..<min(i + 16, units.count)])
                // Don't split a surrogate pair.
                if chunk.count == 16, UTF16.isLeadSurrogate(chunk.last!) { chunk.removeLast() }
                let d = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)
                d?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                try post(d)
                let u = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
                u?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                try post(u)
                usleep(8_000)
                i += chunk.count
            }
            buf = ""
        }
        for ch in text {
            if ch == "\n" || ch == "\r" { try flush(); try keys("Return") } else if ch == "\t" { try flush(); try keys("Tab") } else { buf.append(ch) }
        }
        try flush()
    }

    static func keys(_ combo: String) throws {
        let src = CGEventSource(stateID: .hidSystemState)
        for c in try ComputerDriver.parseKeySequence(combo) {
            var flags: CGEventFlags = []
            for m in c.mods {
                flags.insert(m.flag)
                let e = CGEvent(keyboardEventSource: src, virtualKey: m.keyCode, keyDown: true); e?.flags = flags; try post(e)
            }
            if let k = c.key {
                let d = CGEvent(keyboardEventSource: src, virtualKey: k.code, keyDown: true); d?.flags = flags.union(k.extraFlags); try post(d)
                let u = CGEvent(keyboardEventSource: src, virtualKey: k.code, keyDown: false); u?.flags = flags.union(k.extraFlags); try post(u)
            }
            for m in c.mods.reversed() {
                flags.remove(m.flag)
                let e = CGEvent(keyboardEventSource: src, virtualKey: m.keyCode, keyDown: false); e?.flags = flags; try post(e)
            }
            usleep(30_000)
        }
    }

    static func scroll(at p: CGPoint, lines: Int) throws {
        let src = CGEventSource(stateID: .hidSystemState)
        try post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        var left = lines
        while left != 0 {
            let step = left > 0 ? min(left, 3) : max(left, -3)
            let e = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: Int32(-step), wheel2: 0, wheel3: 0)
            e?.location = p
            try post(e)
            left -= step
            usleep(16_000)
        }
    }
}
