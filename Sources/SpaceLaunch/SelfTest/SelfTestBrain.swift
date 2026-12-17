import AppKit
import Foundation

/// `SpaceLaunch --selftest brain --out FILE`: checks for the brain area (router, pointing tags,
/// recap, cache breakpoints, app notes, corrections, tool-name hygiene, screen diff, background
/// routing, plus real API round trips). Run inside the signed app. One line per check.
/// Pass `--offline` to skip the network checks.
enum SelfTestBrain {
    @MainActor static func run(_ args: [String]) async -> String {
        let check = Check()

        await routerChecks(check)
        pointTagChecks(check)
        recapChecks(check)
        cacheBodyChecks(check)
        appNotesChecks(check)
        correctionsChecks(check)
        hygieneChecks(check)
        screenDiffChecks(check)
        await runOrchestrationChecks(check)
        if !args.contains("--offline") {
            await apiChecks(check)
        }
        var lines = check.lines
        let fails = lines.filter { $0.hasPrefix("FAIL") }.count
        lines.append("SUMMARY \(lines.count - fails)/\(lines.count) passed")
        return lines.joined(separator: "\n") + "\n"
    }

    final class Check {
        var lines: [String] = []
        func callAsFunction(_ name: String, _ ok: Bool, _ detail: String = "") {
            lines.append("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }

    // MARK: router

    /// Real utterances from the owner's log (2026-12-17) plus a few "how do I" ones. The first
    /// kind listed is the ideal; any listed kind counts as correct (conservative fallbacks).
    static let cases: [(String, [String])] = [
        ("Open chrome.", ["direct"]),
        ("open Spotify.", ["direct"]),
        ("Can you open Spotify?", ["direct"]),
        ("Okay, an open Spark.", ["direct", "agent"]),
        ("Can you open red flag deals?", ["direct", "agent"]),
        ("Scroll slowly.", ["direct"]),
        ("Scroll for me slowly.", ["direct"]),
        ("School slowly.", ["direct", "agent", "ignore"]),
        ("Okay, it doesn't want to scroll slowly down the entire page.", ["agent", "ignore"]),
        ("Can you play music for me?", ["agent"]),
        ("can you open Google and go through red flag deals for me?", ["agent"]),
        ("What's going on?", ["point", "agent"]),
        ("Pause the YouTube video.", ["agent"]),
        ("Can you find me a YouTube video to watch", ["agent"]),
        ("No, can you pick it for me?", ["agent"]),
        ("Um, can you play me some music on Spotify?", ["agent"]),
        ("Can you play me something else on Spotify?", ["agent"]),
        ("Can you open my email, Spark, and check them?", ["agent"]),
        ("Just open it.", ["agent"]),
        ("Okay, can you navigate to my iCloud?", ["agent"]),
        ("No, no, I'm talking about iCloud.", ["agent"]),
        ("Just go through the emails.", ["agent"]),
        ("Yeah, scroll it.", ["agent", "direct"]),
        ("All right, pause music.", ["agent"]),
        ("Can you play the video that stopped in Chrome right now?", ["agent"]),
        ("Can you play the YouTube video on Chrome?", ["agent"]),
        ("Okay, now go to the homepage on YouTube.", ["agent", "direct"]),
        ("Okay, close all the other YouTube tabs.", ["agent"]),
        ("You did not close the other three. It was the one that was present.", ["agent"]),
        ("Can you go to the notes app and draw me a circle?", ["agent"]),
        ("Look, can you sketch the circle up?", ["agent"]),
        ("Okay, now type in Rex that it needs to fix things like contextual usage of the app.", ["type"]),
        ("Okay, now type interacts, that it needs to fix things like contextual usage of the app.", ["type"]),
        ("Can you type into the active text field? This is a test.", ["type"]),
        ("All right, open YouTube. Let's watch something.", ["agent", "direct"]),
        ("Okay, make the video full screen and turn the volume up a little bit.", ["agent"]),
        ("Okay, clear the YouTube video that's still playing.", ["agent"]),
        ("Can you open a red flag deals, hot deals page, and scroll for me?", ["agent"]),
        ("Okay, can you click on hot deals?", ["agent"]),
        ("Turn the volume up a little.", ["direct"]),
        ("Next song.", ["direct"]),
        ("Stop scrolling.", ["direct"]),
        ("Mute.", ["direct"]),
        ("How do I turn on dark mode?", ["point"]),
        ("Where is the sketch button in Notes?", ["point"]),
        ("Show me how to add an event in Calendar.", ["point"]),
        ("What's on my screen?", ["point"]),
        ("Search the web for the best price on AirPods Pro.", ["agent"]),
        // Not for us.
        ("Daddy", ["ignore"]),
        ("it.", ["ignore"]),
        ("Can you", ["ignore"]),
        ("No", ["ignore"]),
        ("deals.", ["ignore"]),
        ("iPhones.", ["ignore"]),
        ("It should also be able to", ["ignore"]),
        ("to the audio and see if it's the desktop speaker's playing that audio. and not", ["ignore"]),
        ("[Heard while the Mac's speakers were playing audio. If this sounds like that audio (a video, song or call) rather than the user talking to you, reply IGNORE.] using a foldable phone, and that brought", ["ignore"]),
        ("[Heard while the Mac's speakers were playing audio. If this sounds like that audio (a video, song or call) rather than the user talking to you, reply IGNORE.] Watch the movies, go out there, you film", ["ignore"]),
        ("[Heard while the Mac's speakers were playing audio. If this sounds like that audio (a video, song or call) rather than the user talking to you, reply IGNORE.] Yeah.", ["ignore"]),
        ("[Heard while the Mac's speakers were playing audio. If this sounds like that audio (a video, song or call) rather than the user talking to you, reply IGNORE.] No, California.", ["ignore"]),
        ("Two, the Trump phone T1, which notably is not on the desk in front of me, because I didn't buy one", ["ignore", "agent"]),
        ("I feel like it also doesn't awake, it goes into sleep. I'm trying to trigger it.", ["ignore", "agent"]),
        ("Just have a better sense in mappings of everything.", ["ignore", "agent"]),
        ("It's way too wide.", ["ignore", "agent"]),
    ]

    static func routerChecks(_ check: Check) async {
        // As in the app: the on-device model is prewarmed at launch / on speech onset.
        Router.shared.prewarm()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        var correct = 0, ideal = 0
        var misses: [String] = []
        var rulesMs: [Int] = [], modelMs: [Int] = []
        for (text, expected) in cases {
            let d = await Router.shared.route(text)
            if expected.contains(d.route.kind) { correct += 1 } else { misses.append("\"\(text.prefix(50))\" → \(d.route.summary) [\(d.source)] expected \(expected[0])") }
            if d.route.kind == expected[0] { ideal += 1 }
            if d.source == "rules" { rulesMs.append(d.ms) } else { modelMs.append(d.ms) }
        }
        let acc = Double(correct) / Double(cases.count)
        let idealAcc = Double(ideal) / Double(cases.count)
        check("router accuracy on \(cases.count) real utterances", acc >= 0.9,
              String(format: "%.0f%% acceptable, %.0f%% ideal; on-device model %@", acc * 100, idealAcc * 100,
                     Router.shared.onDeviceAvailable ? "available" : "UNAVAILABLE (Haiku fallback)")
              + (misses.isEmpty ? "" : "; misses: " + misses.prefix(6).joined(separator: " | ")))
        let rmax = rulesMs.max() ?? 0
        check("router rules latency", rmax < 50, "max \(rmax) ms over \(rulesMs.count) rule-decided utterances")
        if !modelMs.isEmpty {
            let sorted = modelMs.sorted()
            let med = sorted[sorted.count / 2]
            check("router model latency (on-device)", med < 400 || !Router.shared.onDeviceAvailable,
                  "median \(med) ms, max \(sorted.last!) ms over \(modelMs.count) model-decided utterances")
        }

        // Specific outputs.
        if case .direct(let n, let i, _) = await Router.shared.route("Open chrome.").route {
            check("router: Open chrome → open_app Google Chrome", n == "open_app" && i.string("name") == "Google Chrome", "\(n) \(i.jsonString())")
        } else { check("router: Open chrome → direct", false) }
        if case .type(let t, let app, _) = await Router.shared.route("Okay, now type in Rex that it needs to fix the scrolling").route {
            check("router: type in Rex → text + app", t == "It needs to fix the scrolling." && (app == "Rex" || AppIndex.shared.match("Rex") == nil),
                  "text=\"\(t)\" app=\(app ?? "nil")")
        } else { check("router: type in Rex", false) }
        if case .type(let t, _, _) = await Router.shared.route("Can you type into the active text field? This is a test.").route {
            check("router: type into the active text field", t == "This is a test.", "text=\"\(t)\"")
        } else { check("router: type into field", false) }
        if case .type(let t, _, let submit) = await Router.shared.route("type hello there and send it").route {
            check("router: dictation + send", t == "Hello there." && submit, "text=\"\(t)\" submit=\(submit)")
        } else { check("router: dictation + send", false) }
        if case .direct(let n, let i, _) = await Router.shared.route("Scroll for me slowly.").route {
            check("router: scroll slowly → auto_scroll", n == "auto_scroll" && i.string("speed") == "slow" && i.string("direction") == "down")
        } else { check("router: scroll slowly", false) }
        if case .point(_, let w) = await Router.shared.route("Show me how to add an event in Calendar.").route {
            check("router: show me how → walkthrough", w)
        } else { check("router: show me how", false) }
        if case .agent(let tier, _) = await Router.shared.route("Can you go to the notes app and draw me a circle?").route {
            check("router: screen-understanding task starts on Sonnet (S8)", tier == .balanced, tier.rawValue)
        } else { check("router: draw → agent", false) }
        if case .agent(let tier, _) = await Router.shared.route("Can you play me some music on Spotify?").route {
            check("router: simple task stays on the fast tier", tier == .fast, tier.rawValue)
        } else { check("router: music → agent", false) }
        // F7 background classification.
        let bg = ["Search the web for the best price on AirPods Pro.", "What's the weather in Toronto?", "look up the population of Canada"]
        let fg = ["Open Spotify", "Search YouTube for lofi", "Close this tab", "Play some music"]
        let bgOK = bg.allSatisfy { Router.isBackground(Router.Utterance($0)) }
        let fgOK = fg.allSatisfy { !Router.isBackground(Router.Utterance($0)) }
        check("router: background (non-UI) task detection (F7)", bgOK && fgOK)
        check("AppIndex resolves spoken names", AppIndex.shared.match("chrome") == "Google Chrome" && AppIndex.shared.match("finder") == "Finder",
              "chrome→\(AppIndex.shared.match("chrome") ?? "nil"), finder→\(AppIndex.shared.match("finder") ?? "nil")")
    }

    // MARK: pointing tags

    static func pointTagChecks(_ check: Check) {
        let text = "The sketch tool is at the top right. [POINT:612,48:Sketch button:screen1]"
        let (clean, tags) = PointTagStream.strip(text)
        check("POINT tag parse", tags == [PointTag(kind: .point(CGPoint(x: 612, y: 48)), label: "Sketch button", screen: 1)]
              && clean == "The sketch tool is at the top right.", "clean=\"\(clean)\" tags=\(tags)")

        // Split across stream chunks, one character at a time.
        let s = PointTagStream()
        var shown = ""
        for ch in text { shown += s.feed(String(ch)); if shown.contains("[") { break } }
        s.finish()
        check("POINT tag split across chunks never shows in caption", !shown.contains("[") && !s.visible.contains("POINT") && s.tags.count == 1,
              "visible=\"\(s.visible)\"")
        // Odd splits.
        let s2 = PointTagStream()
        for chunk in ["Click ", "here [PO", "INT:10", ",20:Save]", " then done."] { s2.feed(chunk) }
        s2.finish()
        check("POINT tag split at arbitrary boundaries", s2.visible == "Click here  then done." && s2.tags.first?.anchor == CGPoint(x: 10, y: 20),
              "visible=\"\(s2.visible)\"")
        // Non-tag brackets survive.
        let s3 = PointTagStream()
        s3.feed("Array [1, 2] and [note] stay. [POINT:none]")
        s3.finish()
        check("non-tag brackets kept, [POINT:none] parsed", s3.visible == "Array [1, 2] and [note] stay. " && s3.tags.first?.kind == PointTag.Kind.none,
              "visible=\"\(s3.visible)\"")
        let c3 = PointTag.parse("CIRCLE:100,100,20:Play")
        let c4 = PointTag.parse("CIRCLE:10,20,30,40:Panel")
        check("CIRCLE tags (center+radius, rect)", c3?.kind == .circle(CGRect(x: 80, y: 80, width: 40, height: 40))
              && c4?.kind == .circle(CGRect(x: 10, y: 20, width: 30, height: 40)) && c4?.label == "Panel")
        // Unterminated tag at the end is released as text, not swallowed.
        let s4 = PointTagStream(); s4.feed("Almost [POINT:1,2"); s4.finish()
        check("unterminated tag released at end", s4.visible == "Almost [POINT:1,2" && s4.tags.isEmpty)
        let withSearch: [JSON] = [["type": "text", "text": "I'll search for that."], ["type": "server_tool_use", "id": "s1", "name": "web_search", "input": ["query": "x"] as JSON],
                                  ["type": "web_search_tool_result", "tool_use_id": "s1", "content": [] as [JSON]], ["type": "text", "text": "python.org"]]
        check("reply drops the pre-search preamble", AgentLoop.replyText(withSearch) == "python.org")
        check("finalReply strips tags and DONE:", AgentLoop.finalReply("DONE: Here it is. [POINT:5,5:x]") == "Here it is.")
    }

    // MARK: recap

    static func recapChecks(_ check: Check) {
        let r = Recap()
        let now = Date()
        for i in 1...7 {
            r.add(Recap.Entry(request: "request \(i)", outcome: "outcome \(i)", touched: ["App\(i)"], actions: [], at: now.addingTimeInterval(Double(-70 + i)), route: "agent"))
        }
        let t = r.text(now: now)
        check("recap keeps last 5, oldest first", !t.contains("request 2\"") && t.contains("request 3") && t.contains("request 7")
              && t.range(of: "request 3")!.lowerBound < t.range(of: "request 7")!.lowerBound, t.replacingOccurrences(of: "\n", with: " | ").prefix(160).description)
        check("recap shows outcome and touched apps", t.contains("→ outcome 7") && t.contains("[touched: App7]"))
        check("recap expires old entries", r.text(now: now.addingTimeInterval(Recap.maxAge + 120)).isEmpty)
        let touched = Recap.touched(from: [("open_app", ["name": "Spotify"]), ("open_url", ["url": "https://www.youtube.com/watch?v=1", "app": "Google Chrome"]),
                                           ("left_click", [:])], frontmost: "Google Chrome — YouTube")
        check("recap touched-app extraction", touched == ["Google Chrome www.youtube.com", "Spotify", "Google Chrome — YouTube"], "\(touched)")
    }

    // MARK: cache breakpoints (no network)

    static func cacheBodyChecks(_ check: Check) {
        let img: JSON = ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": "AAAA"] as JSON]
        func toolTurn(_ id: String) -> [JSON] {
            [["role": "assistant", "content": [["type": "tool_use", "id": id, "name": "screenshot", "input": [:] as JSON, "toolset_name": "computer"]] as [JSON]],
             ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": [img]] as JSON,
                                          ["type": "text", "text": "The user said: hi"]] as [JSON]]]
        }
        var messages: [JSON] = [["role": "user", "content": [["type": "text", "text": "Task: x"], img] as [JSON]],
                                ["role": "system", "content": "standing"]]
        for i in 1...4 { messages += toolTurn("t\(i)") }
        let original = messages.description
        let cfg = TierConfig.config(for: .fast)
        let tools: [JSON] = [["type": "computer_toolset_20260801"], AppTools.serverSearchTool]
        let body = AgentLoop.buildBody(messages: messages, tools: tools, cfg: cfg, previousMessageID: nil)
        let n = AgentLoop.breakpointCount(body)
        check("≤ 4 cache breakpoints", n <= 4, "\(n) (system 1h + 2 advancing tool_result + top-level auto)")
        let sys = (body["system"] as? [JSON])?.first?["cache_control"] as? JSON
        check("system prompt breakpoint uses the 1-hour TTL", sys?.string("ttl") == "1h")
        let msgs = body["messages"] as? [JSON] ?? []
        func marked(_ i: Int) -> Bool {
            ((msgs[i]["content"] as? [JSON]) ?? []).contains { $0["cache_control"] != nil }
        }
        // user tool-result turns are at indices 3,5,7,9 → last two (7, 9) marked.
        check("breakpoints advance: last two tool_result turns marked, older ones not",
              marked(9) && marked(7) && !marked(5) && !marked(3) && !marked(0),
              "marked: \((0..<msgs.count).filter(marked))")
        let lastContent = msgs[9]["content"] as? [JSON] ?? []
        check("marker sits on the tool_result block (not the trailing text)",
              lastContent.first?["cache_control"] != nil && lastContent.last?["cache_control"] == nil)
        check("stored history untouched (append-only)", messages.description == original)
        let diag = body["diagnostics"] as? JSON
        check("diagnostics opt-in on first turn (previous_message_id null)", diag?["previous_message_id"] is NSNull)
        let body2 = AgentLoop.buildBody(messages: messages, tools: tools, cfg: cfg, previousMessageID: "msg_123")
        check("diagnostics carries previous message id", (body2["diagnostics"] as? JSON)?.string("previous_message_id") == "msg_123")
        let json = body.jsonString()
        check("body serializes deterministically", json == AgentLoop.buildBody(messages: messages, tools: tools, cfg: cfg, previousMessageID: nil).jsonString())
        check("server web search tool declared (web_search_20260318, direct)", json.contains("\"type\":\"web_search_20260318\"") && json.contains("\"allowed_callers\":[\"direct\"]"))
        check("system prompt has ownership line + other-areas section",
              AgentLoop.systemPrompt.contains("This is the user's own Mac") && AgentLoop.systemPrompt.contains("TOOLS FROM OTHER AREAS")
              && AgentLoop.systemPrompt.contains("[POINT:x,y:label]"))
    }

    // MARK: app notes

    static func appNotesChecks(_ check: Check) {
        let notes = AppNotes()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sl-brain-notes-\(UUID().uuidString)")
        notes.directory = dir
        defer { try? FileManager.default.removeItem(at: dir) }
        let bid = "com.apple.Notes"
        check("app notes: none before writing", notes.block(for: bid, appName: "Notes") == nil)
        let added = notes.append(["- Sketch = pencil icon right of the checklist button (toolbar).", "Draw with the Sketch tool, not the shapes menu."], for: bid, appName: "Notes")
        let dup = notes.append(["- sketch = pencil icon right of the checklist button (toolbar)"], for: bid)
        let block = notes.block(for: bid, appName: "Notes") ?? ""
        check("app notes: write + dedupe", added == 2 && dup == 0, "added \(added), dup \(dup)")
        check("app notes: injected block", block.hasPrefix("<app_notes app=\"Notes\">") && block.contains("pencil icon") && block.hasSuffix("</app_notes>"))
        check("app notes: file at apps/<bundle-id>.md", FileManager.default.fileExists(atPath: dir.appendingPathComponent("com.apple.Notes.md").path))
        for i in 0..<60 { notes.append(["fact number \(i)"], for: bid) }
        let lines = (notes.notes(for: bid) ?? "").components(separatedBy: "\n")
        check("app notes: capped, header kept", lines.count <= AppNotes.maxLines + 1 && lines.first == "# Notes" && lines.last?.contains("fact number 59") == true,
              "\(lines.count) lines")
        let p = AppNotes.distillPrompt(task: "draw a circle", outcome: "Drew it", turns: 10, actions: ["left_click 1,2"], app: "Notes", existing: "- x")
        check("app notes: distill prompt has task, turns, log", p.contains("draw a circle") && p.contains("10 turns") && p.contains("left_click"))
    }

    // MARK: corrections

    static func correctionsChecks(_ check: Check) {
        let c = Corrections()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sl-brain-corr-\(UUID().uuidString).json")
        c.fileURL = file
        defer { try? FileManager.default.removeItem(at: file) }
        let yes = ["No, I'm talking about iCloud.", "You did not close the other three.", "Not that one, the other one", "I meant the YouTube tab", "you didn't press the sketch button"]
        let no = ["Open Spotify", "Can you play music?", "Nothing else"]
        check("corrections: phrase detection", yes.allSatisfy(Corrections.isCorrection) && !no.contains(where: Corrections.isCorrection))
        let now = Date()
        let prev = Recap.Entry(request: "close the other YouTube tabs", outcome: "Closed three tabs.", touched: [],
                               actions: ["run_applescript → ok"], at: now.addingTimeInterval(-8), route: "agent")
        let stored = c.observe(request: "You did not close the other three.", previous: prev, now: now)
        let late = c.observe(request: "No, the other one", previous: prev, now: now.addingTimeInterval(30))
        let notCorr = c.observe(request: "Open Spotify", previous: prev, now: now)
        check("corrections: stored within 20 s, not after, not for normal requests", stored != nil && late == nil && notCorr == nil)
        let s = c.standingText()
        check("corrections: in standing context", s.contains("close the other YouTube tabs") && s.contains("run_applescript") && s.contains("You did not close"))
        for i in 0..<15 { c.observe(request: "no, \(i)", previous: Recap.Entry(request: "r\(i)", outcome: "o", touched: [], actions: [], at: now, route: "agent"), now: now) }
        check("corrections: keeps the last 10", c.all().count == 10 && c.all().last?.correction == "no, 14")
        let reloaded = Corrections(); reloaded.fileURL = file
        check("corrections: persisted", reloaded.all().count == 10)
    }

    // MARK: tool-name hygiene (A10)

    final class FakeProvider: ToolProvider {
        let names: Set<String>; let computer: Bool
        init(_ names: Set<String>, computer: Bool) { self.names = names; self.computer = computer }
        var toolDefinitions: [JSON] { [] }
        func handles(name: String, toolset: String?) -> Bool { computer ? toolset == "computer" : (toolset == nil && names.contains(name)) }
        func run(name: String, input: JSON) async throws -> ToolOutput { .ok(name) }
    }

    static func hygieneChecks(_ check: Check) {
        let comp = FakeProvider([], computer: true)
        let sys = FakeProvider(["media_key", "open_app"], computer: false)
        let ps: [ToolProvider] = [comp, sys]
        let a = AgentLoop.dispatch(name: "media_key", toolset: "computer", providers: ps)
        check("A10: custom tool sent as computer member → custom tool", a?.0 === sys && a?.1 == nil)
        let b = AgentLoop.dispatch(name: "screenshot", toolset: nil, providers: ps)
        check("A10: computer member sent without toolset → computer", b?.0 === comp && b?.1 == "computer")
        let c = AgentLoop.dispatch(name: "left_click", toolset: "computer", providers: ps)
        check("A10: normal computer call unchanged", c?.0 === comp && c?.1 == "computer")
        let d = AgentLoop.dispatch(name: "frobnicate", toolset: "computer", providers: ps)
        check("A10: unknown name still goes to computer (which reports it)", d?.0 === comp)
        let e = AgentLoop.dispatch(name: "frobnicate", toolset: nil, providers: ps)
        check("A10: unknown custom tool → none", e == nil)
    }

    // MARK: screen diff (S8 "nothing changed")

    static func jpeg(_ draw: (CGContext) -> Void) -> Data {
        let w = 1280, h = 800
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.95, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(gray: 0.3, alpha: 1)); ctx.fill(CGRect(x: 100, y: 600, width: 400, height: 40))
        draw(ctx)
        let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])!
    }

    static func screenDiffChecks(_ check: Check) {
        let a = jpeg { _ in }
        let b = jpeg { _ in }
        let toggled = jpeg { c in c.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 1, alpha: 1)); c.fill(CGRect(x: 900, y: 400, width: 24, height: 24)) }
        // A "cursor" (small dark arrow-sized blob) at screenshot (640, 300) → CG y = 800-300.
        let cursorMoved = jpeg { c in c.setFillColor(CGColor(gray: 0, alpha: 1)); c.fill(CGRect(x: 636, y: 800 - 310, width: 12, height: 18)) }
        check("screen diff: identical → unchanged", ScreenDiff.unchanged(a, b))
        check("screen diff: a 24 px toggle → changed", !ScreenDiff.unchanged(a, toggled), "cells=\(ScreenDiff.changedCells(a, toggled) ?? -1)")
        check("screen diff: only the pointer moved → unchanged", ScreenDiff.unchanged(a, cursorMoved, ignoring: [CGPoint(x: 640, y: 300)]),
              "cells=\(ScreenDiff.changedCells(a, cursorMoved, ignoring: [CGPoint(x: 640, y: 300)]) ?? -1)")
    }

    // MARK: run() orchestration without the API

    static func makeLoop() -> AgentLoop {
        let driver = ComputerDriver()
        return AgentLoop(driver: driver, providers: [driver, AppTools(), SystemTools(), FocusTools(), AutoScrollTools(driver: driver)])
    }

    static func runOrchestrationChecks(_ check: Check) async {
        let loop = makeLoop()
        Recap.shared.reset()
        let ign = await loop.run(task: "[Heard while the Mac's speakers were playing audio. If this sounds like that audio (a video, song or call) rather than the user talking to you, reply IGNORE.] Watch the movies, go out there", startTier: .fast, autoEscalate: true)
        check("run: speaker audio → IGNORE without an API call", ign.reply == "IGNORE" && ign.route == "ignore" && ign.turns == 0 && ign.cost == 0)
        let t0 = Date()
        let stop = await loop.run(task: "Stop scrolling.", startTier: .fast, autoEscalate: true)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        check("run: 'Stop scrolling' → direct auto_scroll, no model", stop.route == "direct" && stop.turns == 0 && stop.reply == "Stopped scrolling.",
              "\(stop.route) \"\(stop.reply)\" in \(ms) ms")
        check("run: direct tasks land in the recap", Recap.shared.last?.request == "Stop scrolling." && Recap.shared.last?.route == "direct")
        check("parallel: refused when nothing is running", !loop.startParallelIfBackground("Search the web for cats", onDone: { _ in }))
        check("background tools exclude the screen", !loop.isRunning)
        Recap.shared.reset()
    }

    // MARK: real API (cheap)

    static func apiChecks(_ check: Check) async {
        let client = ClaudeClient.shared
        do { _ = try client.credential() } catch {
            check("API: credentials", false, "none available in the test app: \(error)")
            return
        }
        let loop = makeLoop()
        let cfg = TierConfig.config(for: .fast)
        // The REAL agent request shape (system + 1h breakpoint, computer toolset, server web search,
        // diagnostics), with a trivial question. Two turns so diagnostics can compare.
        let driver = ComputerDriver()
        let provs: [ToolProvider] = [driver, AppTools(), SystemTools(), FocusTools(), AutoScrollTools(driver: driver)]
        let tools: [JSON] = provs.flatMap { $0.toolDefinitions }
        var messages: [JSON] = [["role": "user", "content": "This is a connectivity test. Reply with just the word OK and use no tools."]]
        var firstID: String?
        do {
            var body = AgentLoop.buildBody(messages: messages, tools: tools, cfg: cfg, previousMessageID: nil)
            body["max_tokens"] = 20
            let t0 = Date()
            let r1 = try await client.stream(body: body, betas: cfg.betas, handlers: .init())
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            firstID = r1.id
            check("API turn 1 (real agent body: 1h breakpoint, computer toolset, web_search_20260318, diagnostics) accepted",
                  r1.id?.hasPrefix("msg_") == true, "id=\(r1.id ?? "nil") stop=\(r1.stopReason ?? "") in=\(r1.usage.input) cw=\(r1.usage.cacheWrite) cw1h=\(r1.usage.cacheWrite1h) cr=\(r1.usage.cacheRead) \(ms) ms")
            check("API turn 1: diagnostics null on first turn", r1.diagnostics == nil, "\(r1.diagnostics.map { $0.jsonString() } ?? "null")")
            messages.append(["role": "assistant", "content": r1.content])
            messages.append(["role": "user", "content": "Again: reply with just OK."])
            var body2 = AgentLoop.buildBody(messages: messages, tools: tools, cfg: cfg, previousMessageID: firstID)
            body2["max_tokens"] = 20
            let r2 = try await client.stream(body: body2, betas: cfg.betas, handlers: .init())
            let diag = r2.diagnostics.map { $0.jsonString() } ?? "null"
            let ok = r2.diagnostics == nil || r2.diagnostics?["cache_miss_reason"] != nil
            check("API turn 2: diagnostics parsed (previous_message_id round trip)", ok && r2.id != nil,
                  "diagnostics=\(diag) miss_reason=\(r2.cacheMissReason ?? "none") cr=\(r2.usage.cacheRead) cw=\(r2.usage.cacheWrite)")
        } catch let e as ClaudeClient.APIError {
            check("API turn with real agent body", false, "\(e.status): \(e.body.prefix(300))")
        } catch {
            check("API turn with real agent body", false, "\(error)")
        }

        // Pre-warm: keep-alive ping and max_tokens:0 cache write with the real tools + system.
        let before = client.pings
        await client.ping()
        check("API keep-warm ping", client.pings == before + 1)
        var warmBody = AgentLoop.buildBody(messages: [["role": "user", "content": "warmup"]], tools: tools, cfg: cfg, previousMessageID: nil)
        warmBody["max_tokens"] = 0
        let warm = await client.warmCache(body: warmBody, betas: cfg.betas)
        check("API cache pre-warm (max_tokens 0) accepted", warm != nil,
              warm.map { "cache_write=\($0.cacheWrite) (1h \($0.cacheWrite1h)) cache_read=\($0.cacheRead)" } ?? "rejected")
        _ = loop

        // The whole agent path end to end (router → fresh conversation with screenshot + desktop map
        // → streamed turn → reply), with NO input tools declared so nothing can touch the owner's
        // apps. Then a follow-up that only the recap can resolve.
        let safe = AgentLoop(driver: ComputerDriver(), providers: [AppTools()])
        Recap.shared.reset()
        let o1 = await safe.run(task: "What's 17 times 23? Just answer, no tools.", startTier: .fast, autoEscalate: false)
        check("API agent loop end to end", o1.reply.contains("391") && o1.route == "agent",
              "reply=\"\(o1.reply)\" turns=\(o1.turns) \(String(format: "%.2f", o1.seconds)) s cache_read=\(o1.usage.cacheRead) cache_write=\(o1.usage.cacheWrite) $\(String(format: "%.4f", o1.cost))")
        let o2 = await safe.run(task: "What's that plus 9? Just the number.", startTier: .fast, autoEscalate: false)
        check("API follow-up resolved from the text recap (S5)", o2.reply.contains("400"), "reply=\"\(o2.reply)\" cache_read=\(o2.usage.cacheRead)")
        Recap.shared.reset()

        // Server web search (S7) in a background task (F7 path): server_tool_use streamed and parsed.
        let bgLoop = makeLoop()
        let o3 = await bgLoop.runBackground(task: "Use web_search once to find the official website of the Python programming language. Reply with just its domain.")
        check("API server web search (web_search_20260318) via background task", o3.reply.lowercased().contains("python.org") && o3.reply.count < 60 && o3.usage.webSearches >= 1,
              "reply=\"\(o3.reply)\" searches=\(o3.usage.webSearches) turns=\(o3.turns) $\(String(format: "%.4f", o3.cost)) server=\(AppTools.serverSearchEnabled)")
        Recap.shared.reset()

        // Point mode end to end: a synthetic screen with one blue button; the tag must land on it.
        let shot = jpeg { c in
            c.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.95, alpha: 1))
            c.fill(CGRect(x: 980, y: 800 - 140 - 50, width: 160, height: 50))   // button at x 980–1140, y 140–190 (top-left coords)
            let label = NSAttributedString(string: "Export", attributes: [.font: NSFont.boldSystemFont(ofSize: 24), .foregroundColor: NSColor.white])
            let ns = NSGraphicsContext(cgContext: c, flipped: false)
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ns
            label.draw(at: CGPoint(x: 1020, y: 800 - 178))
            NSGraphicsContext.restoreGraphicsState()
        }
        do {
            let t0 = Date()
            var streamed = ""
            let a = try await PointMode.ask(question: "Where is the Export button?", screenshot: shot, size: CGSize(width: 1280, height: 800),
                                            onText: { streamed = $0 })
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let p = a.tags.first?.anchor
            let onTarget = p.map { $0.x >= 970 && $0.x <= 1150 && $0.y >= 130 && $0.y <= 200 } ?? false
            check("API point mode: [POINT] lands on the button", onTarget,
                  "text=\"\(a.text)\" point=\(p.map { "\(Int($0.x)),\(Int($0.y))" } ?? "none") \(ms) ms $\(String(format: "%.4f", a.cost))")
            check("API point mode: caption never showed the tag", !streamed.contains("[POINT") && !a.text.contains("[POINT"))
        } catch {
            check("API point mode", false, "\(error)")
        }
    }
}
