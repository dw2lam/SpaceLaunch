import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// `SpaceLaunch --selftest memory --out FILE`: checks for this area, run inside the signed app
/// (so it has the app's permissions). Returns a PASS/FAIL report, one line per check.
/// Covers: teach recorder (event → step), skill generation + files, skill replay (AX-first and
/// pixel fallback) in a test window this app owns, schedule parsing / next-fire / persistence /
/// gating, and the MCP client against local stdio + HTTP test servers (both protocol eras).
enum SelfTestMemory {
    static let scratch = "/private/tmp/claude-501/s/711202624415/scratchpad/memory"

    @MainActor static func run(_ args: [String]) async -> String {
        let check = Report()
        let only = args.firstIndex(of: "--only").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        func want(_ section: String) -> Bool { only == nil || only == section }

        if want("schedule") { await scheduleTests(check) }
        if want("skills") { await skillFileTests(check) }
        if want("ui") { await uiTests(check) }
        if want("mcp") { await mcpTests(check) }
        return check.lines.joined(separator: "\n")
    }

    final class Report {
        var lines: [String] = []
        func callAsFunction(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            let d = ok ? "" : detail()
            lines.append((ok ? "PASS " : "FAIL ") + name + (d.isEmpty ? "" : " — " + d))
        }
    }

    // MARK: - Schedules

    @MainActor static func scheduleTests(_ check: Report) async {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        func at(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date {
            cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
        }
        // Wednesday 2026-12-16 10:15 local.
        let ref = at(2026, 12, 16, 10, 15)
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm"; df.timeZone = cal.timeZone

        // (input, expected cron or nil, expected next fire)
        let cases: [(String, String?, Date)] = [
            ("every weekday at 9am", "0 9 * * 1-5", at(2026, 12, 17, 9, 0)),
            ("every weekday 9am", "0 9 * * 1-5", at(2026, 12, 17, 9, 0)),
            ("weekdays at 9:30am", "30 9 * * 1-5", at(2026, 12, 17, 9, 30)),
            ("every day at 7:15", "15 7 * * *", at(2026, 12, 17, 7, 15)),
            ("daily at 6pm", "0 18 * * *", at(2026, 12, 16, 18, 0)),
            ("every monday and friday at 6pm", "0 18 * * 1,5", at(2026, 12, 18, 18, 0)),
            ("every 15 minutes", "*/15 * * * *", at(2026, 12, 16, 10, 30)),
            ("every 2 hours", "0 */2 * * *", at(2026, 12, 16, 12, 0)),
            ("hourly", "0 * * * *", at(2026, 12, 16, 11, 0)),
            ("every morning", "0 8 * * *", at(2026, 12, 17, 8, 0)),
            ("every evening", "0 18 * * *", at(2026, 12, 16, 18, 0)),
            ("every weekend at 10am", "0 10 * * 0,6", at(2026, 12, 19, 10, 0)),
            ("every month on the 1st at 9am", "0 9 1 * *", at(2027, 1, 1, 9, 0)),
            ("every sunday at noon", "0 12 * * 0", at(2026, 12, 20, 12, 0)),
            ("0 9 * * 1-5", "0 9 * * 1-5", at(2026, 12, 17, 9, 0)),
            ("30 8 1 * *", "30 8 1 * *", at(2027, 1, 1, 8, 30)),
            ("in 10 minutes", nil, ref.addingTimeInterval(600)),
            ("in 2 hours", nil, ref.addingTimeInterval(7200)),
            ("in half an hour", nil, ref.addingTimeInterval(1800)),
            ("in an hour", nil, ref.addingTimeInterval(3600)),
            ("in 3 days", nil, ref.addingTimeInterval(3 * 86400)),
            ("10 minutes from now", nil, ref.addingTimeInterval(600)),
            ("tomorrow 8:30", nil, at(2026, 12, 17, 8, 30)),
            ("tomorrow at 8:30pm", nil, at(2026, 12, 17, 20, 30)),
            ("today at 5pm", nil, at(2026, 12, 16, 17, 0)),
            ("tonight at 9", nil, at(2026, 12, 16, 21, 0)),
            ("at 9am", nil, at(2026, 12, 17, 9, 0)),
            ("5:45pm", nil, at(2026, 12, 16, 17, 45)),
            ("noon tomorrow", nil, at(2026, 12, 17, 12, 0)),
            ("friday at 3pm", nil, at(2026, 12, 18, 15, 0)),
            ("next wednesday at 10am", nil, at(2026, 12, 23, 10, 0)),
            ("wednesday at 9am", nil, at(2026, 12, 23, 9, 0)),
            ("dec 25 at 8am", nil, at(2026, 12, 25, 8, 0)),
            ("January 3rd at 7:00", nil, at(2027, 1, 3, 7, 0)),
            ("2026-12-20T09:00", nil, at(2026, 12, 20, 9, 0)),
            ("2026-12-20 09:00", nil, at(2026, 12, 20, 9, 0)),
        ]
        var bad: [String] = []
        for (text, cron, next) in cases {
            do {
                let rule = try ScheduleParser.parse(text, now: ref, calendar: cal)
                if let cron, rule != .cron(cron) { bad.append("“\(text)” → \(rule), want cron \(cron)"); continue }
                if cron == nil, case .cron = rule { bad.append("“\(text)” → \(rule), want once"); continue }
                let n = rule.next(after: ref, calendar: cal)
                if n != next { bad.append("“\(text)” next \(n.map { df.string(from: $0) } ?? "nil"), want \(df.string(from: next))") }
            } catch {
                bad.append("“\(text)” threw \(error)")
            }
        }
        check("schedule: parses \(cases.count) phrasings to the right rule and next fire", bad.isEmpty, bad.joined(separator: "; "))

        let interval = try? ScheduleParser.parse("every 90 minutes", now: ref, calendar: cal)
        check("schedule: every 90 minutes → interval rule", {
            if case .interval(let s, _)? = interval { return s == 5400 && interval!.next(after: ref) == ref.addingTimeInterval(5400) }
            return false
        }(), "\(String(describing: interval))")

        var rejected: [String] = []
        for t in ["whenever you feel like it", "2020-01-01T00:00", "", "every 0 minutes", "today at 9am"] {
            if (try? ScheduleParser.parse(t, now: ref, calendar: cal)) != nil { rejected.append(t) }
        }
        check("schedule: rejects nonsense / past times", rejected.isEmpty, "accepted: \(rejected)")

        // Cron next-fire edge cases.
        let c1 = CronSpec("0 9 * * 1-5")?.next(after: at(2026, 12, 18, 10, 0), calendar: cal)   // Fri → Mon
        let c2 = CronSpec("0 0 29 2 *")?.next(after: ref, calendar: cal)                       // leap day
        let c3 = CronSpec("0 12 13 * 5")?.next(after: ref, calendar: cal)                      // dom OR dow
        let c4 = CronSpec("*/20 9-10 * * *")?.next(after: at(2026, 12, 16, 10, 41), calendar: cal)
        check("schedule: cron next-fire (weekend skip, leap day, dom|dow, ranges)",
              c1 == at(2026, 12, 21, 9, 0) && c2 == at(2028, 2, 29, 0, 0) && c3 == at(2026, 12, 18, 12, 0) && c4 == at(2026, 12, 17, 9, 0),
              "\([c1, c2, c3, c4].map { $0.map { df.string(from: $0) } ?? "nil" })")
        check("schedule: invalid cron rejected", CronSpec("61 * * * *") == nil && CronSpec("* * *") == nil && CronSpec("0 9 * * mon-fri") != nil)
        check("schedule: describe", ScheduleParser.describe(.cron("0 9 * * 1-5")) == "every weekday at 9:00 AM",
              ScheduleParser.describe(.cron("0 9 * * 1-5")))

        // Store, gating, missed runs, persistence.
        let dir = URL(fileURLWithPath: scratch).appendingPathComponent("sched-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("schedules.json")
        var clock = ref
        var locked = false
        var idle = 500.0
        var fired: [String] = []
        let s = Scheduler(fileURL: file)
        s.calendar = cal
        s.now = { clock }
        s.isLocked = { locked }
        s.idleSeconds = { idle }
        s.onFire = { fired.append($0) }
        let once = try? s.add(task: "say hello", when: "in 10 minutes")
        let daily = try? s.add(task: "read my calendar", when: "every day at 9am")
        check("schedule: add", once != nil && daily != nil && s.all.count == 2)
        s.tick()
        await drainMain()
        check("schedule: nothing fires early", fired.isEmpty, "\(fired)")
        clock = ref.addingTimeInterval(11 * 60)
        locked = true
        s.tick(); await drainMain()
        check("schedule: locked → deferred", fired.isEmpty, "\(fired)")
        locked = false; idle = 30
        s.tick(); await drainMain()
        check("schedule: user active (<2 min idle) → deferred", fired.isEmpty, "\(fired)")
        idle = 130
        s.tick(); await drainMain()
        check("schedule: unlocked + idle → fires once", fired == ["say hello"], "\(fired)")
        check("schedule: one-off removed after firing", s.all.count == 1 && s.all.first?.task == "read my calendar")
        // Asleep across two 9am slots → one run on wake, next = tomorrow 9am.
        fired = []
        clock = at(2026, 12, 18, 10, 0)
        s.tick(); await drainMain(); s.tick(); await drainMain()
        check("schedule: missed runs while asleep fire once", fired == ["read my calendar"], "\(fired)")
        check("schedule: next fire recomputed from now", s.all.first?.nextFire == at(2026, 12, 19, 9, 0),
              "\(String(describing: s.all.first?.nextFire))")
        let reloaded = Scheduler(fileURL: file)
        check("schedule: persisted to json and reloaded",
              reloaded.all.count == 1 && reloaded.all.first?.id == s.all.first?.id && reloaded.all.first?.rule == .cron("0 9 * * *")
                && reloaded.all.first?.nextFire == at(2026, 12, 19, 9, 0) && reloaded.all.first?.runs == 1,
              "\(reloaded.all)")
        let id = s.all.first?.id ?? ""
        check("schedule: cancel by id", s.cancel(id) != nil && Scheduler(fileURL: file).all.isEmpty)

        // Tool provider.
        let tools = ScheduleTools(scheduler: s)
        let names = tools.toolDefinitions.compactMap { $0.string("name") }
        check("schedule: tool definitions", names == ["schedule_task", "list_schedules", "cancel_schedule"], "\(names)")
        let r1 = try? await tools.run(name: "schedule_task", input: ["task": "water plants", "when": "every weekday at 9am"])
        let r2 = try? await tools.run(name: "list_schedules", input: [:])
        let r3 = try? await tools.run(name: "cancel_schedule", input: ["id": "water"])
        let toolText = [r1?.text, r2?.text, r3?.text].compactMap { $0 }.joined(separator: " | ")
        check("schedule: tools schedule/list/cancel round trip",
              toolText.contains("every weekday at 9:00 AM") && toolText.contains("water plants") && toolText.contains("Cancelled"), toolText)
    }

    /// Lets pending main-queue blocks run (onFire is dispatched to main).
    @MainActor static func drainMain() async { try? await Task.sleep(nanoseconds: 30_000_000) }

    // MARK: - Skill files

    @MainActor static func skillFileTests(_ check: Report) async {
        let saved = Skills.directory
        let dir = URL(fileURLWithPath: scratch).appendingPathComponent("skills-\(UUID().uuidString.prefix(6))")
        Skills.directory = dir
        defer { Skills.directory = saved; try? FileManager.default.removeItem(at: dir) }

        let el = ElementDescription(role: "AXButton", title: "Send", label: nil, help: "Send the message", identifier: "send",
                                    windowTitle: "Chat", bundleID: "com.example.chat", appName: "Chat")
        let skill = Skill(name: "send-chat", title: "Send a chat message", description: "Types a message and sends it.",
                          appBundleID: "com.example.chat", appName: "Chat",
                          inputs: [.init(name: "message", description: "what to send", example: "hi")],
                          stepsMarkdown: "1. Type the message\n2. Click Send", verify: "The message shows in the thread.",
                          replay: [TeachStep(kind: .type, t: 0, bundleID: "com.example.chat", text: "{{message}}"),
                                   TeachStep(kind: .click, t: 1, bundleID: "com.example.chat", element: el, point: [10, 20], offset: [5, 6]),
                                   TeachStep(kind: .key, t: 2, keys: "cmd+Return")])
        let text = skill.render()
        let parsed = Skill.parse(text)
        check("skills: render → parse round trip", parsed?.render() == text && parsed?.replay == skill.replay && parsed?.inputs == skill.inputs,
              String(text.prefix(300)))
        try? Skills.save(skill)
        check("skills: saved as skills/<name>.md and listed",
              FileManager.default.fileExists(atPath: dir.appendingPathComponent("send-chat.md").path) && Skills.list().map(\.name) == ["send-chat"])
        check("skills: load by loose name", Skills.load("Send Chat")?.name == "send-chat" && Skills.load("send-chat") != nil)
        let ctx = Skills.contextText(forBundleID: "com.example.chat")
        check("skills: contextText for frontmost app", ctx.contains("For the frontmost app:") && ctx.contains("send-chat(message) [Chat]"), ctx)
        check("skills: contextText empty with no skills elsewhere", { Skills.directory = dir.appendingPathComponent("none"); defer { Skills.directory = dir }; return Skills.contextText(forBundleID: nil).isEmpty }())
        check("skills: fill placeholders", Skills.fill("hi {{name}}!", ["name": "Ana"]) == "hi Ana!" && Skills.missingPlaceholders("{{a}} {{b_c}}") == ["a", "b_c"])
        check("skills: slug", Skills.slug("Send the Weekly Report!") == "send-the-weekly-report")

        // Element matching.
        var cand = el; cand.identifier = nil
        let exact = SkillRunner.score(candidate: cand, want: el)
        var otherRole = cand; otherRole.role = "AXCheckBox"
        var renamed = el; renamed.title = "Totally different"; renamed.role = "AXGroup"
        var crossed = cand; crossed.title = nil; crossed.label = "Send"
        check("skills: AX match scoring (label, role, id, cross title/label)",
              exact >= SkillRunner.threshold(el) && SkillRunner.score(candidate: otherRole, want: el) == 0
                && SkillRunner.score(candidate: renamed, want: el) >= 100 && SkillRunner.score(candidate: crossed, want: el) >= SkillRunner.threshold(el),
              "exact \(exact)")

        // Recorder cleanup rules.
        let raw = [
            TeachStep(kind: .openApp, t: 0, bundleID: "a"),
            TeachStep(kind: .click, t: 0.5, bundleID: "b"),
            TeachStep(kind: .openApp, t: 0.7, bundleID: "b"),          // caused by the click → dropped
            TeachStep(kind: .key, t: 1, keys: "cmd+Tab"),               // app switcher → dropped
            TeachStep(kind: .type, t: 2, text: ""),                     // empty → dropped
            TeachStep(kind: .type, t: 3, text: "hunter2", secure: true), // password → placeholder
            TeachStep(kind: .wait, t: 4, seconds: 0),                   // own-app click placeholder → dropped
        ]
        let cleaned = TeachRecorder.clean(raw)
        check("recorder: cleanup drops noise and masks passwords",
              cleaned.map(\.kind) == [.openApp, .click, .type] && cleaned.last?.text == "{{password}}", "\(cleaned.map(\.description))")
        check("recorder: key names", TeachRecorder.comboName(code: Int64(kVK_ANSI_S), flags: .maskCommand) == "cmd+s"
              && TeachRecorder.comboName(code: Int64(kVK_Return), flags: []) == "Return"
              && TeachRecorder.comboName(code: Int64(kVK_ANSI_T), flags: [.maskShift, .maskCommand]) == "shift+cmd+t"
              && (try? ComputerDriver.parseKeySequence("shift+cmd+t")) != nil)
        check("teach: voice stop ignored when not recording", TeachSession.shared.handleUtterance("done teaching") == false)

        // Generation with a stubbed client: inputs, replay mapping, failure fallback.
        let steps = [
            TeachStep(kind: .click, t: 0, bundleID: "com.example.chat", element: el, point: [1, 2]),
            TeachStep(kind: .scroll, t: 1, bundleID: "com.example.chat", point: [1, 2], scrollLines: 3),
            TeachStep(kind: .type, t: 2, bundleID: "com.example.chat", text: "see you at 5"),
            TeachStep(kind: .key, t: 3, bundleID: "com.example.chat", keys: "Return"),
        ]
        let stub: Skills.LLM = { _, prompt, schema in
            guard prompt.contains("2: Type “see you at 5”"), (schema["required"] as? [String])?.contains("replay") == true else { throw ToolError("bad prompt") }
            return #"{"name":"Send Chat Reply","title":"Reply in chat","description":"Sends a reply.","inputs":[{"name":"message","description":"reply text","example":"see you at 5"}],"steps_markdown":"1. Click Send\n2. Type","verify":"Reply visible.","replay":[{"source_step":0,"text":""},{"source_step":2,"text":"{{message}}"},{"source_step":3,"text":""},{"source_step":99,"text":""}]}"#
        }
        let gen: Skill? = await Skills.generate(from: steps, hint: "reply in chat", llm: stub)
        let fb: Skill? = await Skills.generate(from: steps, hint: "reply in chat", llm: { _, _, _ in throw ToolError("offline") })
        check("skills: generate (stub) maps inputs + replay, drops noise and bad indexes",
              gen?.name == "send-chat-reply" && gen?.inputNames == ["message"] && gen?.replay.map(\.kind) == [.click, .type, .key]
                && gen?.replay[1].text == "{{message}}", "\(String(describing: gen?.replay.map(\.description)))")
        check("skills: generate falls back to literal replay when the call fails",
              fb?.replay == steps && fb?.name == "reply-in-chat" && fb?.inputs.isEmpty == true, "\(String(describing: fb?.name))")
        await realGeneration(check, recording: steps, hint: "reply in chat")
    }

    /// One real, cheap Haiku call (structured output) turning a recording into a skill file.
    @MainActor static func realGeneration(_ check: Report, recording: [TeachStep], hint: String) async {
        guard (try? ClaudeClient().credential()) != nil else {
            check("skills: real Haiku call (skipped: no credentials in the test app — stub path covered)", true)
            return
        }
        let t0 = Date()
        final class Box { var raw = ""; var error = "" }
        let box = Box()
        let base = Skills.claudeLLM()
        let wrapped: Skills.LLM = { a, b, c in
            do { let r = try await base(a, b, c); box.raw = r; return r } catch { box.error = "\(error)"; throw error }
        }
        let real = await Skills.generate(from: recording, hint: hint, llm: wrapped)
        try? Skills.save(real)
        let ok = !real.replay.isEmpty && real.name == Skills.slug(real.name) && Skills.parseJSONObject(box.raw) != nil
            && Skills.load(real.name) != nil && real.replay.allSatisfy { r in recording.contains { $0.kind == r.kind && $0.element == r.element } }
        check("skills: real Haiku call turned a recording into a skill file (\(Int(Date().timeIntervalSince(t0) * 1000)) ms): \(real.name)\(real.inputs.isEmpty ? "" : "(" + real.inputNames.joined(separator: ", ") + ")")", ok,
              "llm error: \(box.error) raw: \(box.raw.prefix(300)) skill: \(real.render().prefix(400))")
    }

    /// Input-free: replay's AX search + describe against the helper window (works while locked).
    static func axSearchTests(_ check: Report, helper: Helper) async {
        guard let st = await helper.send("state"), let frame = st["frame"] as? [Double], let blank = Helper.point(st, "blank") else {
            check("replay AX search: helper state", false, "no state"); return
        }
        let pid = helper.pid
        let wantBtn = ElementDescription(role: "AXButton", title: "Archive Item", windowTitle: "SpaceLaunch Memory Test")
        let wantID = ElementDescription(role: "AXButton", title: "Old Label", identifier: "archiveButton")
        let wantField = ElementDescription(role: "AXTextField", placeholder: "Message")
        let wantMiss = ElementDescription(role: "AXButton", title: "Does Not Exist")
        let wantNoLabel = ElementDescription(role: "AXButton")
        let off = [blank.x - frame[0], blank.y - frame[1]]
        let found: [ElementDescription?] = await withCheckedContinuation { c in
            DispatchQueue.global().async {
                let res = [wantBtn, wantID, wantField, wantMiss].map { SkillRunner.search($0, pid: pid, offset: nil).map { TeachAX.describe($0.0) } }
                    + [SkillRunner.search(wantNoLabel, pid: pid, offset: off).map { TeachAX.describe($0.0) }]
                c.resume(returning: res)
            }
        }
        check("replay AX search: by role + title (other app, describe has window/app/frame)", found[0]?.identifier == "archiveButton"
              && found[0]?.windowTitle == "SpaceLaunch Memory Test" && found[0]?.bundleID == Helper.bundleID && found[0]?.frame != nil,
              "\(String(describing: found[0]))")
        check("replay AX search: identifier beats a renamed label", found[1]?.identifier == "archiveButton", "\(String(describing: found[1]))")
        check("replay AX search: text field by placeholder", found[2]?.identifier == "teachField", "\(String(describing: found[2]))")
        check("replay AX search: no false match for a missing label", found[3] == nil, "\(String(describing: found[3]))")
        check("replay AX search: unlabeled element by role + recorded offset", found[4]?.role == "AXButton" && found[4]?.title == nil && found[4]?.identifier == nil,
              "\(String(describing: found[4]))")
        let pressed: Bool = await withCheckedContinuation { c in
            DispatchQueue.global().async {
                c.resume(returning: SkillRunner.search(wantBtn, pid: pid, offset: nil).map { AXSafe.perform($0.0, kAXPressAction as CFString) == .success } ?? false)
            }
        }
        let after = await helper.send("state")
        check("replay AX search: AXPress on the found element runs its action", pressed && (after?["archives"] as? Int) == 1,
              "pressed \(pressed) state \(String(describing: after))")
    }

    // MARK: - UI: recorder + replay against a separate helper app (never other apps)

    /// The test window lives in a tiny helper app (scratch/memory/axhelper/AXHelper.app): AppKit
    /// doesn't answer AX queries about a process's own windows properly, and a second process is
    /// the real cross-app path anyway. Driven over stdin/stdout.
    final class Helper: @unchecked Sendable {
        static let bundleID = "online.davidlam.spacelaunch.axtesthelper"
        let process = Process()
        private let inPipe = Pipe(), outPipe = Pipe()
        private var buffer = Data()
        var pid: pid_t { process.processIdentifier }

        init?(path: String) {
            guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
            process.executableURL = URL(fileURLWithPath: path)
            process.standardInput = inPipe
            process.standardOutput = outPipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
        }

        func send(_ cmd: String) async -> JSON? {
            inPipe.fileHandleForWriting.write(Data((cmd + "\n").utf8))
            return await withCheckedContinuation { c in
                DispatchQueue.global().async {
                    let deadline = Date().addingTimeInterval(4)
                    while Date() < deadline {
                        if let nl = self.buffer.firstIndex(of: 0x0A) {
                            let line = self.buffer[self.buffer.startIndex..<nl]
                            self.buffer.removeSubrange(self.buffer.startIndex...nl)
                            c.resume(returning: (try? JSONSerialization.jsonObject(with: line)) as? JSON); return
                        }
                        let d = self.outPipe.fileHandleForReading.availableData
                        if d.isEmpty { break }
                        self.buffer.append(d)
                    }
                    c.resume(returning: nil)
                }
            }
        }

        func quit() {
            try? inPipe.fileHandleForWriting.close()
            let p = process
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { if p.isRunning { p.terminate() } }
        }

        static func point(_ st: JSON?, _ key: String) -> CGPoint? {
            guard let c = (st?["centers"] as? JSON)?[key] as? [Double], c.count == 2 else { return nil }
            return CGPoint(x: c[0], y: c[1])
        }
    }

    @MainActor static func uiTests(_ check: Report) async {
        guard AXIsProcessTrusted() else { check("ui: accessibility permission", false, "not trusted"); return }
        guard let helper = Helper(path: scratch + "/axhelper/AXHelper.app/Contents/MacOS/AXHelper") else {
            check("ui: AX test helper app present", false, "build it: swiftc -O axhelper/main.swift"); return
        }
        defer { helper.quit() }
        try? await Task.sleep(nanoseconds: 500_000_000)
        // While the screen is locked, apps launched then expose no AX tree (the helper's windows
        // come back as the bare application element), so every UI check needs an unlocked session.
        guard !Guards.shared.screenIsLocked() else {
            check("ui: screen unlocked (AX + input tests need it; run `scripts/selftest.sh memory --only ui` when unlocked)", false, "locked — skipped")
            return
        }
        await axSearchTests(check, helper: helper)

        _ = await helper.send("activate")
        if !Focus.isFrontmost(helper.pid) { _ = await Focus.ensureFrontmost(pid: helper.pid) }
        guard Focus.isFrontmost(helper.pid) else {
            check("ui: helper app frontmost", false, "frontmost is \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?") — skipped input tests"); return
        }
        check("ui: helper window up and frontmost", true)
        let hpid = helper.pid
        /// Only post real input where the helper's window is the topmost normal window.
        func ours(_ p: CGPoint) -> Bool {
            guard Focus.isFrontmost(hpid), !Guards.shared.screenIsLocked(),
                  let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
            let hit = list.first { w in
                let layer = w[kCGWindowLayer as String] as? Int ?? 0
                guard layer >= 0, layer <= Int(CGWindowLevelForKey(.floatingWindow)), let b = w[kCGWindowBounds as String] as? NSDictionary,
                      let r = CGRect(dictionaryRepresentation: b), (w[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return false }
                return r.contains(p)
            }
            return (hit?[kCGWindowOwnerPID as String] as? Int32) == hpid
        }
        guard let st = await helper.send("state"), let pSave = Helper.point(st, "save"), let pOther = Helper.point(st, "other"),
              let pField = Helper.point(st, "field") else { check("ui: helper state", false, "no state"); return }

        // 1. Conversion: synthetic CGEvents fed straight into the recorder (no input posted).
        let rec = TeachRecorder.shared
        rec.includeSynthetic = true
        defer { rec.includeSynthetic = false }
        rec.beginManual()
        let src = CGEventSource(stateID: .hidSystemState)
        if let e = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pSave, mouseButton: .left) {
            rec.ingest(e, type: .leftMouseDown)
        }
        func key(_ code: Int, _ s: String?, flags: CGEventFlags = []) -> CGEvent? {
            let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: true)
            e?.flags = flags
            if let s { let u = Array(s.utf16); e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
            return e
        }
        for e in [key(kVK_ANSI_H, "h"), key(kVK_ANSI_I, "i"), key(kVK_ANSI_X, "x"), key(kVK_Delete, "\u{8}"), key(kVK_ANSI_S, "s", flags: .maskCommand)] {
            if let e { rec.ingest(e, type: .keyDown) }
        }
        for _ in 0..<2 {
            if let w = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: -2, wheel2: 0, wheel3: 0) {
                w.location = pSave
                rec.ingest(w, type: .scrollWheel)
            }
        }
        for n in 1...2 {
            if let e = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pOther, mouseButton: .left) {
                e.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                rec.ingest(e, type: .leftMouseDown)
            }
        }
        let conv = await rec.endManual()
        let c0 = conv.first?.element
        check("recorder: click → step with AX description (role, title, id, window, app)",
              conv.first?.kind == .click && c0?.role == "AXButton" && c0?.title == "Teach Save" && c0?.identifier == "teachSaveButton"
                && c0?.windowTitle == "SpaceLaunch Memory Test" && conv.first?.bundleID == Helper.bundleID && conv.first?.offset != nil,
              "\(String(describing: conv.first))")
        check("recorder: typing grouped into one segment, BackSpace edits it",
              conv.count > 1 && conv[1].kind == .type && conv[1].text == "hi", "\(conv.map(\.description))")
        check("recorder: shortcut → key step", conv.count > 2 && conv[2].kind == .key && conv[2].keys == "cmd+s", "\(conv.map(\.description))")
        check("recorder: scrolls merged", conv.count > 3 && conv[3].kind == .scroll && conv[3].scrollLines == 4, "\(conv.map(\.description))")
        check("recorder: double click detected", conv.count == 5 && conv[4].kind == .doubleClick && conv[4].element?.identifier == "otherButton",
              "\(conv.map(\.description))")

        // 2. Live: the real event tap records real (untagged) input delivered to the helper window.
        rec.includeSynthetic = false
        let savedCursor = CGEvent(source: nil)?.location
        func restoreCursor() {
            if let savedCursor { CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: savedCursor, mouseButton: .left)?.post(tap: .cghidEventTap) }
        }
        var live: [TeachStep] = []
        guard rec.start() else { check("recorder(live): event tap created", false, "tapCreate failed"); return }
        func click(_ p: CGPoint) {
            guard ours(p) else { return }
            for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
                usleep(25_000)
            }
        }
        click(pField)
        try? await Task.sleep(nanoseconds: 350_000_000)
        for ch in ["o", "k"] where Focus.isFrontmost(hpid) && !Guards.shared.screenIsLocked() {
            let code = ch == "o" ? kVK_ANSI_O : kVK_ANSI_K
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: down)
                let u = Array(ch.utf16); e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                e?.post(tap: .cghidEventTap)
                usleep(25_000)
            }
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
        click(pSave)
        try? await Task.sleep(nanoseconds: 400_000_000)
        live = await rec.stop()
        restoreCursor()
        let st1 = await helper.send("state")
        check("recorder(live): event tap captured click → type → click in the helper window",
              live.map(\.kind) == [.click, .type, .click] && live[0].element?.identifier == "teachField" && live[1].text == "ok"
                && live[2].element?.identifier == "teachSaveButton",
              "\(live.map(\.description))")
        check("recorder(live): input really landed (field “ok”, button pressed)", (st1?["field"] as? String) == "ok" && (st1?["saves"] as? Int) == 1,
              "\(String(describing: st1))")
        check("recorder(live): typed segment knows its field", live.count > 1 && live[1].element?.identifier == "teachField",
              "\(String(describing: live.count > 1 ? live[1].element : nil))")

        // 3. Skills dir for the replay checks.
        let saved = Skills.directory
        let dir = URL(fileURLWithPath: scratch).appendingPathComponent("skills-ui-\(UUID().uuidString.prefix(6))")
        Skills.directory = dir
        defer { Skills.directory = saved; try? FileManager.default.removeItem(at: dir) }

        // 4. Replay, AX-first: move the window so recorded pixels are wrong, then run the skill.
        guard live.count == 3 else { check("replay: needs the live recording", false, "live recording missing"); return }
        var replaySteps = live
        replaySteps[1].text = "{{message}}"
        let skill = Skill(name: "memory-test-save", title: "Save a message", description: "test", appBundleID: Helper.bundleID,
                          appName: "SpaceLaunch AX Test Helper", inputs: [.init(name: "message", description: "text", example: "ok")],
                          stepsMarkdown: "", verify: "", replay: replaySteps)
        _ = await helper.send("clear")
        let moved = await helper.send("move 60 30")
        let missing = await SkillRunner().run(skill, inputs: [:])
        check("replay: refuses when an input is missing", !missing.ok && missing.text.contains("message"), missing.text)
        guard let p2 = Helper.point(moved, "field"), ours(p2) else { check("replay: helper still frontmost", false, "lost focus"); return }
        let r = await SkillRunner().run(skill, inputs: ["message": "replayed text"])
        let st2 = await helper.send("state")
        check("replay: AX-first run_skill typed into the field and pressed the button (window moved)",
              r.ok && (st2?["field"] as? String) == "replayed text" && (st2?["saves"] as? Int) == 2 && r.text.contains("AX press"),
              "ok \(r.ok) state \(String(describing: st2)): \(r.text)")

        // 5. Pixel fallback: an element that no longer exists by label → recorded window offset.
        guard let frame = st2?["frame"] as? [Double], let po = Helper.point(st2, "other") else { return }
        let ghost = TeachStep(kind: .click, t: 0, bundleID: Helper.bundleID, windowTitle: "SpaceLaunch Memory Test",
                              element: ElementDescription(role: "AXButton", title: "Renamed Since Recording", windowTitle: "SpaceLaunch Memory Test"),
                              point: [0, 0], offset: [po.x - frame[0], po.y - frame[1]])
        let fbSkill = Skill(name: "fb", title: "fb", description: "", appBundleID: nil, appName: nil, inputs: [], stepsMarkdown: "", verify: "", replay: [ghost])
        var opts = SkillRunner.Options(); opts.elementTimeout = 0.4
        let r2 = ours(po) ? await SkillRunner(options: opts).run(fbSkill, inputs: [:]) : SkillRunner.Result(ok: false, log: ["not ours"])
        let st3 = await helper.send("state")
        check("replay: pixel fallback at the recorded window offset", r2.ok && (st3?["others"] as? Int) == 1 && r2.text.contains("by position"),
              "\(r2.text) \(String(describing: st3))")
        restoreCursor()

        // 6. Tool provider over a saved skill.
        try? Skills.save(skill)
        let tt = TeachTools()
        let listed = (try? await tt.run(name: "list_skills", input: [:]))?.text ?? ""
        _ = await helper.send("clear")
        let ran = ours(p2) ? try? await tt.run(name: "run_skill", input: ["name": "memory-test-save", "inputs": ["message": "via tool"] as JSON]) : nil
        let st4 = await helper.send("state")
        check("teach tools: list_skills + run_skill", listed.contains("memory-test-save(message)") && ran?.isError == false && (st4?["field"] as? String) == "via tool",
              "\(listed) | \(ran?.text ?? "nil") | \(String(describing: st4))")
        let ctx = Skills.contextText(forBundleID: Helper.bundleID)
        check("teach: context text lists the app's skills", ctx.contains("For the frontmost app:") && ctx.contains("memory-test-save"), ctx)
        restoreCursor()
    }

    // MARK: - MCP

    static func mcpTests(_ check: Report) async {
        let stdioScript = scratch + "/mcp_stdio_server.py"
        let httpScript = scratch + "/mcp_http_server.py"
        guard FileManager.default.fileExists(atPath: stdioScript), FileManager.default.fileExists(atPath: httpScript) else {
            check("mcp: test servers present in \(scratch)", false, "missing scripts"); return
        }
        let python = ["/Library/Frameworks/Python.framework/Versions/Current/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "python3"
        let port = Int.random(in: 18200...18900)
        let http = Process()
        http.executableURL = URL(fileURLWithPath: python)
        http.arguments = [httpScript, "\(port)"]
        http.standardOutput = FileHandle.nullDevice
        http.standardError = FileHandle.nullDevice
        try? http.run()
        defer { http.terminate() }
        try? await Task.sleep(nanoseconds: 700_000_000)

        let cfgURL = URL(fileURLWithPath: scratch).appendingPathComponent("mcp-test-\(port).json")
        let cfg: JSON = ["mcpServers": [
            "legacy": ["command": python, "args": [stdioScript, "legacy"]] as JSON,
            "modern": ["command": "python3", "args": [stdioScript, "modern"]] as JSON,   // bare name: PATH resolution
            "web": ["url": "http://127.0.0.1:\(port)/modern", "headers": ["X-Test": "1"]] as JSON,
            "oldweb": ["url": "http://127.0.0.1:\(port)/legacy"] as JSON,
            "off": ["command": "/nonexistent", "disabled": true] as JSON,
            "broken": ["command": "/usr/bin/false"] as JSON,
        ] as JSON]
        try? Data(cfg.jsonString(pretty: true).utf8).write(to: cfgURL)
        defer { try? FileManager.default.removeItem(at: cfgURL) }

        let parsed = MCPConfig.load(from: cfgURL)
        check("mcp: config parsed (mcpServers shape, sorted, stdio + http)",
              parsed.map(\.name) == ["broken", "legacy", "modern", "off", "oldweb", "web"] && parsed.first { $0.name == "web" }?.isHTTP == true
                && parsed.first { $0.name == "off" }?.disabled == true, "\(parsed.map(\.name))")

        let mgr = MCPManager()
        let t0 = Date()
        await mgr.start(configURL: cfgURL, timeout: 15)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let status = mgr.statusText
        check("mcp: stdio legacy server → initialize handshake (paginated tools/list)", status.contains("legacy: 5 tools (legacy(\"2025-06-18\"))"), status)
        check("mcp: stdio modern server → server/discover, per-request _meta", status.contains("modern: 5 tools (modern(\"2026-07-28\"))"), status)
        check("mcp: HTTP modern server → headers + drops invalid x-mcp-header tool", status.contains("web: 2 tools (modern(\"2026-07-28\"))"), status)
        check("mcp: HTTP legacy server → 400 fallback to initialize + session", status.contains("oldweb: 1 tools (legacy(\"2025-11-25\"))"), status)
        check("mcp: a broken server doesn't block the rest (\(ms) ms total)", status.contains("broken: not connected") && ms < 15000, status)

        let names = mgr.toolNames
        let defs = mgr.definitions
        check("mcp: exposed as mcp_<server>_<tool>, sorted, Claude-safe names",
              names.contains("mcp_legacy_echo") && names.contains("mcp_modern_add") && names.contains("mcp_web_region_echo") && names.contains("mcp_oldweb_echo")
                && !names.contains("mcp_web_bad_header_tool") && names == names.sorted { a, b in
                    // server order then tool order
                    let sa = a.split(separator: "_")[1], sb = b.split(separator: "_")[1]
                    return sa == sb ? a < b : sa < sb
                } && names.allSatisfy { $0.count <= 64 && $0.range(of: "^[a-zA-Z0-9_-]+$", options: .regularExpression) != nil },
              "\(names)")
        let long = names.first { $0.hasPrefix("mcp_legacy_a_really") }
        check("mcp: long tool names get a stable hash suffix", long?.count == 64 && long == MCPManager.exposedName(server: "legacy", tool: "a_really_long_tool_name_that_goes_on_and_on_to_exceed_the_limit_for_claude"),
              "\(String(describing: long))")
        let schema = defs.first { $0.string("name") == "mcp_legacy_echo" }?["input_schema"] as? JSON
        check("mcp: definitions deterministic + schema cleaned", defs.map { $0.jsonString() } == mgr.definitions.map { $0.jsonString() }
              && schema?["$schema"] == nil && (schema?["properties"] as? JSON)?["text"] != nil, "\(String(describing: schema))")

        let tools = MCPTools(manager: mgr)
        func call(_ n: String, _ input: JSON) async -> ToolOutput? {
            guard tools.handles(name: n, toolset: nil) else { return nil }
            return try? await tools.run(name: n, input: input)
        }
        let e1 = await call("mcp_legacy_echo", ["text": "hello legacy"])
        let e2 = await call("mcp_modern_echo", ["text": "hello modern"])
        let add = await call("mcp_modern_add", ["a": 2, "b": 3])
        let fail = await call("mcp_legacy_fail", [:])
        let img = await call("mcp_modern_image", [:])
        let w1 = await call("mcp_web_echo", ["text": "über sse"])
        let w2 = await call("mcp_web_region_echo", ["region": "us-west1", "opts": ["zone": "b"] as JSON])
        let w3 = await call("mcp_oldweb_echo", ["text": "sess"])
        check("mcp: stdio round trip (legacy + modern)", e1?.text == "hello legacy" && e2?.text == "hello modern" && add?.text == "5",
              "\(String(describing: e1?.text)) \(String(describing: e2?.text)) \(String(describing: add?.text))")
        check("mcp: isError result → tool error", fail?.isError == true && fail?.text == "it broke", "\(String(describing: fail?.text))")
        check("mcp: image content → JPEG for Claude", img?.imageJPEG?.starts(with: [0xFF, 0xD8]) == true)
        check("mcp: HTTP modern call via SSE reply (progress notification skipped)", w1?.text == "über sse", "\(String(describing: w1?.text))")
        check("mcp: x-mcp-header params mirrored to Mcp-Param-* headers", w2?.text == "region=us-west1 zone=b", "\(String(describing: w2?.text))")
        check("mcp: HTTP legacy call with Mcp-Session-Id", w3?.text == "legacy:sess", "\(String(describing: w3?.text))")
        check("mcp: header value encoding", MCPConnection.headerValue("us-west1") == "us-west1"
              && MCPConnection.headerValue("Hello, 世界") == "=?base64?SGVsbG8sIOS4lueVjA==?=" && MCPConnection.headerValue(" padded ") == "=?base64?IHBhZGRlZCA=?=")
        check("mcp: unknown tool not handled", !tools.handles(name: "mcp_nope_x", toolset: nil) && !tools.handles(name: "mcp_legacy_echo", toolset: "computer"))
        mgr.shutdown()
        check("mcp: shutdown clears tools", mgr.definitions.isEmpty)
    }
}
