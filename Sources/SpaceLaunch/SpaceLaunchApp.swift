import AppKit
import ApplicationServices
import Carbon.HIToolbox
import AVFoundation
import SwiftUI

@main
enum SpaceLaunchMain {
    static func main() {
        if CommandLine.arguments.contains("--print-apps") {
            print(AppCatalog.shared.refresh())
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--render-orb"), i + 1 < CommandLine.arguments.count {
            _ = NSApplication.shared
            MainActor.assumeIsolated { IconRenderer.renderOrb(to: CommandLine.arguments[i + 1]) }
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--render-icon"), i + 1 < CommandLine.arguments.count {
            _ = NSApplication.shared
            MainActor.assumeIsolated { IconRenderer.renderIconset(to: CommandLine.arguments[i + 1]) }
            exit(0)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = AppController(args: CommandLine.arguments)
        app.delegate = controller
        app.run()
    }
}

/// Wires everything together: tools, agent loop, panel, overlay, voice, hotkey, menu bar.
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let args: [String]
    private let driver = ComputerDriver()
    private lazy var ax = AXTools(driver: driver)
    private let system = SystemTools()
    private lazy var annotate = AnnotateTools(driver: driver)
    private let appTools = AppTools()
    private let focus = FocusTools()
    private lazy var autoScroll = AutoScrollTools(driver: driver)
    private lazy var browser = BrowserBridgeTools()
    private lazy var draw = DrawTools(driver: driver)
    private lazy var waitTools = WaitTools(driver: driver)
    private lazy var windowShot = WindowShotTools(driver: driver)
    private let desktopExtras = DesktopExtras()
    private let teachTools = TeachTools()
    private let scheduleTools = ScheduleTools()
    private let mcpTools = MCPTools()
    private lazy var loop = AgentLoop(driver: driver, providers: [driver, ax, system, appTools, focus, autoScroll, browser, annotate, draw, waitTools, windowShot, desktopExtras, teachTools, scheduleTools, mcpTools])
    private var panel: CommandPanel!
    private var listener: Listener!
    private let speaker = Speaker()
    private var statusItem: NSStatusItem!
    private var hotkey: GlobalHotkey?
    private var spaceReturn: SpaceReturnHotkey?
    private var conversationTimer: Timer?
    private var currentTask: Task<Void, Never>?

    init(args: [String]) {
        self.args = args
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Overlay.shared.setup()
        Guards.shared.start()

        if let task = argValue("--task") {
            runHeadless(task: task)
            return
        }
        if let file = argValue("--transcribe") {
            runTranscribe(file)
            return
        }
        if let i = args.firstIndex(of: "--selftest"), i + 1 < args.count {
            let area = args[i + 1].lowercased()
            Task { @MainActor in
                let r: String
                switch area {
                case "perception": r = await SelfTestPerception.run(args)
                case "driver": r = await SelfTestDriver.run(args)
                case "desktop": r = await SelfTestDesktop.run(args)
                case "brain": r = await SelfTestBrain.run(args)
                case "browser": r = await SelfTestBrowser.run(args)
                case "memory": r = await SelfTestMemory.run(args)
                case "hotkey": r = await SelfTestHotkey.run(args)
                default: r = "unknown area \(area)"
                }
                self.writeOutput(r)
                NSApp.terminate(nil)
            }
            return
        }
        if args.contains("--echo-test") {
            Task { @MainActor in
                let r = await EchoGuard.echoTest()
                self.writeOutput(r)
                NSApp.terminate(nil)
            }
            return
        }
        if args.contains("--print-desktop") {
            DispatchQueue.global().async {
                let t0 = Date()
                let map = DesktopMap.describe()
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                DispatchQueue.main.async {
                    self.writeOutput(map + "\n(built in \(ms) ms)")
                    NSApp.terminate(nil)
                }
            }
            return
        }
        if args.contains("--check-permissions") {
            let out: JSON = ["accessibility": AXIsProcessTrusted(), "screen_recording": CGPreflightScreenCaptureAccess()]
            writeOutput(out.jsonString())
            NSApp.terminate(nil)
            return
        }

        Scheduler.shared.onFire = { [weak self] task in
            LaunchLog.shared.event("schedule.submit", ["task": task])
            Task { @MainActor in self?.submit(task) }
        }
        Scheduler.shared.isBusy = { [weak self] in MainActor.assumeIsolated { self?.loop.isRunning ?? false } }
        Scheduler.shared.start()
        Task.detached { await MCPManager.shared.start() }
        TeachSession.shared.onStatus = { [weak self] s in Task { @MainActor in self?.panel.model.status = s } }
        do { try BridgeServer.shared.start() } catch { LaunchLog.shared.event("bridge.error", ["error": "\(error)"]) }
        DispatchQueue.global(qos: .utility).async {
            LaunchLog.shared.event("bridge.install", ["result": ChromeBridgeSetup.installHostManifest()])
        }
        DispatchQueue.global(qos: .utility).async { AppCatalog.shared.refresh() }
        panel = CommandPanel()
        AvatarGuide.visitHandler = { [weak self] p in self?.panel.visit(quartz: p) }
        AvatarGuide.homeHandler = { [weak self] in self?.panel.returnHome() }
        wirePanel()
        if ProcessInfo.processInfo.environment["SPACELAUNCH_CAPTION_TEST"] == "1" {
            panel.show(focus: false)
            let m = panel.model
            var log: [String] = ["empty: " + panel.debugFrames]
            let steps: [(String, () -> Void)] = [
                ("short", { m.instruction = "open spotify"; m.running = true; m.status = "Opening Spotify." }),
                ("long", { m.status = "Searching Spotify for the song you mentioned, then playing the top result in your library so it starts right away." }),
                ("done", { m.running = false; m.reply = "Playing it now." }),
                ("cleared", { m.reply = ""; m.instruction = "" }),
            ]
            for (i, step) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i + 1) * 0.8) {
                    step.1()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { log.append(step.0 + ": " + self.panel.debugFrames) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(steps.count + 1) * 0.8 + 0.5) {
                FileHandle.standardOutput.write((log.joined(separator: "\n") + "\n").data(using: .utf8)!)
                exit(0)
            }
            return
        }
        buildMenu()
        installHotkey()
        installSpaceReturn()
        Guards.shared.onStateChange = { [weak self] s in self?.guardChanged(s) }
        panel.show(focus: false)
        if Settings.shared.onboarded {
            checkPermissions(prompt: false)
            startVoiceIfEnabled()
            // Onboarded before the shortcut step existed: offer it once.
            if !Settings.shared.shortcutStepSeen && AXIsProcessTrusted() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.showOnboarding(at: .shortcut) }
            }
        } else {
            showOnboarding()
        }
    }

    // MARK: onboarding

    private let onboarding = OnboardingController()

    private func showOnboarding(at step: OnboardingModel.Step? = nil) {
        onboarding.hotkeyTap = spaceReturn
        onboarding.show(at: step) { [weak self] in
            guard let self else { return }
            self.checkPermissions(prompt: false)
            self.startVoiceIfEnabled()
            self.panel.show(focus: false)
        }
    }

    // MARK: tasks

    /// Entry point for anything the user says or types.
    func submit(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Command words are checked on the spoken words alone (without the over-audio note).
        var spoken = text
        if text.hasPrefix("[Heard while"), let close = text.range(of: "] ") { spoken = String(text[close.upperBound...]) }
        let lower = spoken.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if TeachSession.shared.handleUtterance(spoken) { return }
        if TeachSession.shared.isRecording { return }   // narration while teaching isn't a command

        if panel.model.off { return }
        if !loop.isRunning, ["that's all", "thats all", "that's it", "thanks that's all", "thank you that's all",
                             "stop listening", "go to sleep", "never mind", "nevermind", "nothing"].contains(lower) {
            listener?.closeConversation()
            refreshConversing()
            return
        }

        if loop.isRunning {
            if ["stop", "cancel", "never mind", "nevermind", "abort", "spacelaunch stop", "stop spacelaunch"].contains(lower) {
                Guards.shared.requestStop()
                return
            }
            if Guards.shared.state == .pausedByUser, ["continue", "go on", "go ahead", "resume", "keep going"].contains(lower) {
                Guards.shared.resume()
                return
            }
            // Look-ups (search, weather…) run alongside the on-screen task.
            if loop.startParallelIfBackground(text, onDone: { [weak self] o in
                Task { @MainActor in
                    self?.panel.model.add(user: false, o.reply)
                    self?.speakReply(o.reply)
                }
            }) {
                panel.model.add(user: true, text)
                return
            }
            panel.model.add(user: true, text)
            loop.inject(text)
            if Guards.shared.state == .pausedByUser { Guards.shared.resume() }
            return
        }
        start(task: text)
    }

    private func start(task: String) {
        panel.model.add(user: true, task)
        panel.model.running = true
        panel.model.cost = 0
        panel.model.status = ""
        panel.resignFocus()
        listener?.inTask = true
        listener?.openConversation()
        refreshConversing()
        let tier = Settings.shared.tier
        let escalate = Settings.shared.autoEscalate
        currentTask = Task.detached { [loop] in
            let outcome = await loop.run(task: task, startTier: tier, autoEscalate: escalate)
            await MainActor.run { [weak self] in self?.finished(outcome) }
        }
    }

    private func finished(_ o: AgentLoop.Outcome) {
        // The avatar flies back home a moment after the last press (or once it stops pointing),
        // carrying the reply with it.
        scheduleAvatarHome(after: 0.6)
        panel.model.running = false
        panel.model.paused = false
        panel.model.add(user: false, o.reply)
        panel.model.status = ""
        panel.model.tier = Settings.shared.tier
        panel.model.thinking = false
        listener?.inTask = false
        // Keep listening for a follow-up, counted from when the task finished.
        listener?.openConversation()
        refreshConversing()
        if o.reply.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("IGNORE") {
            // Not meant for SpaceLaunch: show nothing.
            panel.model.reply = ""
            panel.model.instruction = ""
            panel.show(focus: false)
            return
        }
        if let undo = UndoLog.shared.captionLine() { panel.model.reply = o.reply + "\n" + undo }
        if !o.stopped { speakReply(o.reply) }
        let failed = o.reply.hasPrefix("API error") || o.reply.hasPrefix("I couldn't") || o.reply.hasPrefix("Claude declined")
        if failed { panel.model.failPulse += 1 } else if !o.stopped { panel.model.donePulse += 1 }
        panel.show(focus: false)

    }

    private func scheduleAvatarHome(after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.panel.model.running, self.panel.isVisiting else { return }
            if Overlay.shared.isPointing { self.scheduleAvatarHome(after: 0.5); return }
            self.panel.returnHome()
        }
    }

    /// Says a reply aloud (Apple's on-device voice) unless speaking is off or SpaceLaunch is asleep.
    private func speakReply(_ text: String) {
        guard Settings.shared.speakReplies, !panel.model.off else { return }
        speaker.enabled = true
        speaker.say(text)
    }

    private func guardChanged(_ s: Guards.State) {
        guard let panel else { return }
        panel.model.paused = (s == .pausedByUser)
        switch s {
        case .pausedByUser: panel.model.status = "Paused — resumes when you stop"
        case .stopped: panel.model.status = "Stopping…"; speaker.stopSpeaking()
        default: break
        }
    }

    // MARK: panel + menu

    private func wirePanel() {
        let m = panel.model
        m.onSubmit = { [weak self] t in self?.submit(t) }
        m.onStop = { Guards.shared.requestStop() }
        m.onTier = { t in
            Settings.shared.tier = t
            Settings.shared.save()
            m.tier = t
        }
        m.onFixPermissions = { [weak self] in self?.showOnboarding() }
        loop.callbacks = AgentLoop.Callbacks(
            onStatus: { s in m.status = s },
            onTier: { t in m.tier = t },
            onCost: { c in m.cost = c },
            onThinking: { on in m.thinking = on },
            onAction: { m.actionPulse += 1 }
        )
        m.onOrbTap = { [weak self] in self?.orbTapped() }
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "SpaceLaunch")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        func item(_ title: String, _ action: Selector, key: String = "", state: Bool? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = self
            if let state { i.state = state ? .on : .off }
            return i
        }
        menu.addItem(item("Show Panel (\(Settings.shared.hotkey))", #selector(menuShowPanel)))
        menu.addItem(item("Stop Task", #selector(menuStop)))
        menu.addItem(item(panel.model.off ? "Turn On  (\(Settings.shared.toggleHotkey.display))" : "Turn Off  (\(Settings.shared.toggleHotkey.display))", #selector(menuToggleOn)))
        menu.addItem(item("New Conversation", #selector(menuNewConversation)))
        menu.addItem(.separator())
        menu.addItem(item("Always Listening", #selector(menuToggleVoice), state: Settings.shared.voiceEnabled))
        menu.addItem(item("Stay Awake (No Wake Phrase)", #selector(menuToggleAwake), state: Settings.shared.alwaysAwake))
        menu.addItem(item("Speak Replies", #selector(menuToggleSpeak), state: Settings.shared.speakReplies))
        menu.addItem(item("Auto-Escalate When Stuck", #selector(menuToggleEscalate), state: Settings.shared.autoEscalate))
        let tierMenu = NSMenu()
        for t in Tier.allCases {
            let i = item(t.label + " — " + TierConfig.config(for: t).model, #selector(menuTier(_:)), state: Settings.shared.tier == t)
            i.representedObject = t.rawValue
            tierMenu.addItem(i)
        }
        let tierItem = NSMenuItem(title: "Speed Tier", action: nil, keyEquivalent: "")
        tierItem.submenu = tierMenu
        menu.addItem(tierItem)
        let speedMenu = NSMenu()
        for sp in ActionSpeed.allCases {
            let it = item(sp.label, #selector(setActionSpeed(_:)), state: ComputerDriver.actionSpeed == sp)
            it.representedObject = sp.rawValue
            speedMenu.addItem(it)
        }
        let speedItem = NSMenuItem(title: "Action Speed", action: nil, keyEquivalent: "")
        speedItem.submenu = speedMenu
        menu.addItem(speedItem)
        menu.addItem(.separator())
        menu.addItem(item("Custom Instructions…", #selector(menuInstructions)))
        menu.addItem(item(TeachSession.shared.isRecording ? "Done Teaching  (⌃⌥⌘T)" : "Teach SpaceLaunch…", #selector(menuTeach)))
        menu.addItem(item("Open Skills Folder", #selector(menuOpenSkills)))
        menu.addItem(item("Reload MCP Servers", #selector(menuReloadMCP)))
        menu.addItem(item("Allow AppleScript for All Apps…", #selector(menuAllowAutomation)))
        menu.addItem(item("Sign in with Claude…", #selector(menuSignIn)))
        menu.addItem(item("Set API Key…", #selector(menuAPIKey)))
        menu.addItem(item("Change On/Off Shortcut…", #selector(menuShortcut)))
        menu.addItem(item("Setup…", #selector(menuSetup)))
        menu.addItem(item("Open Action Log", #selector(menuLog)))
        menu.addItem(.separator())
        menu.addItem(item("Quit SpaceLaunch", #selector(menuQuit), key: "q"))
    }

    @objc private func menuShowPanel() { panel.show() }
    @objc private func menuToggleOn() { setOn(panel.model.off) }
    @objc private func menuNewConversation() {
        loop.resetSession()
        panel.model.instruction = ""
        panel.model.reply = ""
    }
    @objc private func menuStop() { Guards.shared.requestStop() }
    /// macOS asks once per app; this gets every prompt over with in one sitting.
    @objc private func menuAllowAutomation() {
        panel.show(focus: false)
        Task { @MainActor in
            let r = await Automation.requestAll { name, done, total in
                Task { @MainActor in
                    self.panel.model.reply = done < total ? "Allow \(name) (\(done + 1)/\(total))" : ""
                }
            }
            self.panel.model.reply = r.declined.isEmpty ? "All \(r.granted.count) apps allowed." : "Allowed \(r.granted.count). Not: \(r.declined.joined(separator: ", "))"
        }
    }
    @objc private func menuToggleVoice() {
        Settings.shared.voiceEnabled.toggle(); Settings.shared.save()
        if Settings.shared.voiceEnabled { startVoiceIfEnabled() } else { listener?.stop(); panel.model.listening = false }
    }
    @objc private func menuToggleAwake() {
        Settings.shared.alwaysAwake.toggle(); Settings.shared.save()
        listener?.alwaysAwake = Settings.shared.alwaysAwake
        refreshConversing()
    }
    @objc private func menuToggleSpeak() {
        Settings.shared.speakReplies.toggle(); Settings.shared.save()
        speaker.enabled = Settings.shared.speakReplies
    }
    @objc private func menuToggleEscalate() { Settings.shared.autoEscalate.toggle(); Settings.shared.save() }
    @objc private func menuTier(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let t = Tier(rawValue: raw) else { return }
        Settings.shared.tier = t; Settings.shared.save(); panel.model.tier = t
    }
    @objc private func menuInstructions() {
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 120))
        field.string = Settings.shared.customInstructions
        field.font = .systemFont(ofSize: 13)
        let scroll = NSScrollView(frame: field.frame)
        scroll.documentView = field
        scroll.hasVerticalScroller = true
        let alert = NSAlert()
        alert.messageText = "Custom Instructions"
        alert.informativeText = "Standing preferences SpaceLaunch follows in every task (e.g. \"Save downloads to ~/Desktop\")."
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            Settings.shared.customInstructions = field.string
            Settings.shared.save()
        }
    }
    @objc private func menuSignIn() {
        Settings.shared.welcomeSeen = true
        showOnboarding()
        onboarding.model.step = .signIn
        onboarding.signInWithClaude()
    }

    @objc private func menuAPIKey() {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "sk-ant-…"
        let alert = NSAlert()
        alert.messageText = "Anthropic API Key"
        alert.informativeText = "Stored in your Keychain. Leave empty to remove it and use `ant auth login` instead."
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { Keychain.setAPIKey(field.stringValue) }
    }
    @objc private func menuSetup() { showOnboarding() }
    @objc private func menuShortcut() { showOnboarding(at: .shortcut) }
    @objc private func menuLog() { NSWorkspace.shared.open(LaunchLog.shared.logURL) }
    @objc private func menuQuit() { NSApp.terminate(nil) }
    @objc private func setActionSpeed(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let sp = ActionSpeed(rawValue: raw) { ComputerDriver.actionSpeed = sp }
    }
    @objc private func menuTeach() {
        if TeachSession.shared.isRecording { Task { _ = await TeachSession.shared.finish() } } else { TeachSession.shared.start() }
    }
    @objc private func menuOpenSkills() { NSWorkspace.shared.open(Skills.directory) }
    @objc private func menuReloadMCP() { Task.detached { await MCPManager.shared.start() } }
    func applicationWillTerminate(_ notification: Notification) {
        MCPManager.shared.shutdown()
    }

    // MARK: permissions

    private func checkPermissions(prompt: Bool, openSettings: Bool = false) {
        var missing: [String] = []
        let axOpts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        if !AXIsProcessTrustedWithOptions(axOpts) { missing.append("Accessibility") }
        if !CGPreflightScreenCaptureAccess() {
            missing.append("Screen Recording")
            if prompt { CGRequestScreenCaptureAccess() }
        }
        panel?.model.missingPermissions = missing
        if openSettings, let first = missing.first {
            let pane = first == "Accessibility" ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                NSWorkspace.shared.open(url)
            }
        }
        if !missing.isEmpty {
            // Re-check periodically until granted.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.checkPermissions(prompt: false) }
        }
    }

    // MARK: voice

    private func startVoiceIfEnabled() {
        // Replies show under the orb and are also spoken with Apple's on-device voice (menu toggle).
        speaker.enabled = Settings.shared.speakReplies
        guard Settings.shared.voiceEnabled,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        if listener == nil {
            listener = Listener(wakePhrase: { Settings.shared.wakePhrase })
            listener.alwaysAwake = Settings.shared.alwaysAwake
            listener.onCommand = { [weak self] text in
                guard let self, !self.speaker.isSpeaking, !self.panel.model.off else { return }
                self.panel.model.partial = ""
                self.refreshConversing()
                if !self.panel.isVisible { self.panel.show(focus: false) }
                self.submit(text)
            }
            listener.onPartial = { [weak self] p in
                guard let self else { return }
                if !p.isEmpty, !self.loop.isRunning { self.loop.prepare() }   // warm connection, router, screenshot, cache
                // Show what it hears only when it's actually listening to you.
                let attentive = self.listener.conversationOpen || self.listener.inTask
                    || p.lowercased().contains("space")
                // Don't caption a video or call coming out of the speakers.
                let o = OutputTranscript.shared.overlap(p)
                let echo = !p.isEmpty && (EchoGuard.shared.hearingSpeakersNow() || (o.words >= 2 && o.share >= 0.6))
                self.panel.model.partial = attentive && !echo ? p : ""
                self.refreshConversing()
            }
            listener.onListeningChange = { [weak self] on in self?.panel.model.listening = on }
        }
        EchoGuard.shared.start()
        Endpointer.shared.prewarm()
        NowPlaying.shared.start()
        // Starts awake (e.g. right after a relaunch).
        listener.openConversation()
        refreshConversing()
        Task { [weak self] in
            do { try await self?.listener.start() } catch {
                await MainActor.run {
                    self?.panel.model.status = "Voice unavailable: \(error)"
                    LaunchLog.shared.event("voice.error", ["error": "\(error)"])
                }
            }
        }
    }

    // MARK: on / off, conversation

    /// Space + \: switch SpaceLaunch on or off. Off = mic off, orb faded, no tasks.
    private func installSpaceReturn() {
        let h = SpaceReturnHotkey { [weak self] in
            guard let self else { return }
            self.setOn(self.panel.model.off)
        }
        spaceReturn = h
        if !h.install() {
            // No Accessibility yet: try again until it's granted.
            Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] t in
                MainActor.assumeIsolated {
                    if self?.spaceReturn?.install() == true { t.invalidate() }
                }
            }
        }
    }

    private var powerNoteWork: DispatchWorkItem?

    /// The little note under the avatar when it's switched on or off.
    static func powerNote(on: Bool) -> String {
        on ? "Hi! I'm listening" : "Sleeping\n\(Settings.shared.toggleHotkey.display) to wake"
    }

    private func setOn(_ on: Bool) {
        LaunchLog.shared.event("power", ["on": on])
        // The avatar jumps (happy on, sleepy off) with a short note under it.
        panel.model.powerOn = on
        panel.model.powerPulse += 1
        panel.model.powerNote = Self.powerNote(on: on)
        powerNoteWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.panel.model.powerNote = nil }
        powerNoteWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
        if !on { AutoScroller.shared.stop("turned off"); speaker.stopSpeaking(); panel.returnHome() }
        if on {
            panel.model.off = false
            panel.show(focus: false)
            startVoiceIfEnabled()
            listener?.openConversation()
        } else {
            if loop.isRunning { Guards.shared.requestStop() }
            listener?.closeConversation()
            listener?.stop()
            panel.model.listening = false
            panel.model.partial = ""
            panel.model.inputOpen = false
            panel.model.off = true
            panel.resignFocus()
        }
        refreshConversing()
    }

    private func orbTapped() {
        if panel.model.off { setOn(true); return }
        if Guards.shared.state == .pausedByUser { Guards.shared.resume(); return }
        listener?.openConversation()
        refreshConversing()
        panel.toggle()
    }

    /// Mirrors the listener's conversation window into the orb (it looks attentive while open).
    private func refreshConversing() {
        let open = !(panel.model.off) && (listener?.conversationOpen ?? false)
        if panel.model.conversing != open { panel.model.conversing = open }
        if open && conversationTimer == nil {
            conversationTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshConversing() }
            }
        } else if !open {
            conversationTimer?.invalidate()
            conversationTimer = nil
        }
    }

    // MARK: hotkey

    private func installHotkey() {
        hotkey = GlobalHotkey(spec: Settings.shared.hotkey) { [weak self] in
            guard let self else { return }
            if Guards.shared.state == .pausedByUser { Guards.shared.resume(); return }
            self.panel.toggle()
        }
    }

    // MARK: headless modes (bench / tests)

    private func argValue(_ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private func writeOutput(_ s: String) {
        if let path = argValue("--out") {
            try? (s + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        } else {
            print(s)
        }
    }

    /// `SpaceLaunch --task "…" [--tier fast|balanced|smart] [--no-escalate] [--screenshot-only] [--out file.json]`
    private func runHeadless(task: String) {
        LaunchLog.shared.echo = argValue("--out") == nil
        let tier = argValue("--tier").flatMap(Tier.init(rawValue:)) ?? .fast
        let escalate = !args.contains("--no-escalate")
        loop.screenshotOnly = args.contains("--screenshot-only")
        Task.detached { [loop] in
            let o = await loop.run(task: task, startTier: tier, autoEscalate: escalate)
            let out: JSON = [
                "task": task, "reply": o.reply, "final_tier": o.tier.rawValue, "start_tier": tier.rawValue,
                "turns": o.turns, "actions": o.actions, "screenshots": o.screenshots,
                "cost_usd": o.cost, "seconds": o.seconds, "stopped": o.stopped,
                "input_tokens": o.usage.input, "output_tokens": o.usage.output,
                "cache_read_tokens": o.usage.cacheRead, "cache_write_tokens": o.usage.cacheWrite,
                "screenshot_only": await MainActor.run { [loop] in loop.screenshotOnly },
            ]
            await MainActor.run { [weak self] in
                self?.writeOutput(out.jsonString())
                NSApp.terminate(nil)
            }
        }
    }

    /// `SpaceLaunch --transcribe file.wav [--out file.json]`: runs the voice pipeline over a file.
    private func runTranscribe(_ path: String) {
        let l = Listener(wakePhrase: { Settings.shared.wakePhrase })
        Task {
            do {
                let cmds = try await l.commands(fromAudioFile: URL(fileURLWithPath: path))
                writeOutput((["file": path, "commands": cmds] as JSON).jsonString())
            } catch {
                writeOutput((["file": path, "error": "\(error)"] as JSON).jsonString())
            }
            NSApp.terminate(nil)
        }
    }
}

extension AppController: NSMenuDelegate {
    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated { rebuildMenu(menu) }
    }
}

/// Carbon global hotkey ("alt+space", "ctrl+space", "cmd+shift+p", …).
final class GlobalHotkey {
    private var ref: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void
    private static var instances: [UInt32: GlobalHotkey] = [:]
    private static var nextID: UInt32 = 1

    init?(spec: String, action: @escaping () -> Void) {
        self.action = action
        var mods: UInt32 = 0
        var keyCode: UInt32?
        for part in spec.lowercased().split(separator: "+").map(String.init) {
            switch part {
            case "ctrl", "control": mods |= UInt32(controlKey)
            case "alt", "option", "opt": mods |= UInt32(optionKey)
            case "cmd", "command", "super": mods |= UInt32(cmdKey)
            case "shift": mods |= UInt32(shiftKey)
            case "space": keyCode = UInt32(kVK_Space)
            case "return", "enter": keyCode = UInt32(kVK_Return)
            default:
                let letters: [String: Int] = [
                    "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
                    "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
                    "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
                    "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
                    "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
                ]
                if let k = letters[part] { keyCode = UInt32(k) }
            }
        }
        guard let keyCode else { return nil }

        let id = GlobalHotkey.nextID
        GlobalHotkey.nextID += 1
        GlobalHotkey.instances[id] = self

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            if let inst = GlobalHotkey.instances[hk.id] { DispatchQueue.main.async { inst.action() } }
            return noErr
        }, 1, &spec, nil, &handlerRef)

        let hkID = EventHotKeyID(signature: OSType(0x50494C54), id: id) // "PILT"
        RegisterEventHotKey(keyCode, mods, hkID, GetApplicationEventTarget(), 0, &ref)
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}

/// Renders the app icon (the plush blob on a cream squircle) into an .iconset folder.
enum IconRenderer {
    /// Test hook: the avatar at its on-screen size (2x), worst-case pose (largest swell).
    @MainActor
    static func renderOrb(to path: String) {
        let view = Orb(listening: true, dragging: true, frozenTime: 0.26)
            .frame(width: CommandPanel.orbFrame, height: CommandPanel.orbFrame)
        let r = ImageRenderer(content: view)
        r.scale = 2
        r.isOpaque = false
        guard let cg = r.cgImage else { return }
        try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    @MainActor
    static func renderIconset(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let specs: [(String, CGFloat)] = [
            ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
            ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
            ("icon_512x512", 512), ("icon_512x512@2x", 1024),
        ]
        for (name, px) in specs {
            let r = ImageRenderer(content: AppIconView().frame(width: 1024, height: 1024))
            r.scale = px / 1024
            r.isOpaque = false
            guard let src = r.cgImage else { continue }
            // Flatten to 8-bit sRGB: the renderer can produce extended-range pixels that PNG
            // encoding clips into colored fringes.
            let w = src.width, h = src.height
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            ctx.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let cg = ctx.makeImage() else { continue }
            let rep = NSBitmapImageRep(cgImage: cg)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            }
        }
    }
}
