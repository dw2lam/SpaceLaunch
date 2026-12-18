import AppKit
import AVFoundation
import Speech
import SwiftUI

/// First-run setup. Each permission step works the same way: drag the SpaceLaunch tile into
/// the list in System Settings and flip it on. The window floats above Settings, watches for the
/// grant, and moves on by itself.
@MainActor
final class OnboardingModel: ObservableObject {
    enum Step: Int, CaseIterable { case welcome, accessibility, screen, voice, signIn, shortcut, done }
    enum SignIn: Equatable { case unknown, checking, ok, failed(String) }

    @Published var step: Step = .welcome
    @Published var axOK = false
    @Published var screenOK = false
    @Published var micOK = false
    @Published var signIn: SignIn = .unknown
    @Published var apiKey = ""
    @Published var showKeyField = false
    @Published var signingIn = false
    /// The user has opened Screen Recording settings (so show the "Reopen" hint).
    @Published var openedScreenSettings = false

    // Shortcut step: the on/off shortcut, its live key state, recording and the quick test.
    @Published var hotkey: ToggleHotkey = Settings.shared.toggleHotkey
    @Published var keyState = HotkeyKeyState()
    @Published var recording = false
    @Published var testPresses = 0
    @Published var tapReady = false

    var onFinish: () -> Void = {}
}

@MainActor
final class OnboardingController {
    let model = OnboardingModel()
    private var window: NSWindow?
    private var timer: Timer?
    private let client = ClaudeClient()
    /// The app's shortcut watcher (set by the app delegate): recording, live keys, the test.
    var hotkeyTap: SpaceReturnHotkey?

    var isShowing: Bool { window?.isVisible == true }

    func show(at start: OnboardingModel.Step? = nil, onFinish: @escaping () -> Void) {
        model.onFinish = { [weak self] in
            Settings.shared.onboarded = true
            Settings.shared.save()
            self?.close()
            onFinish()
        }
        refresh()
        model.step = start ?? (Settings.shared.welcomeSeen ? firstUnmetStep() : .welcome)
        stepChanged()

        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 540),
                             styleMask: [.titled, .closable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            // Float above System Settings so the tile stays visible while you drag it.
            w.level = .floating
            w.contentView = NSHostingView(rootView: OnboardingView(model: model, actions: self))
            window = w
            // Closed with the window's close button: give the shortcut back to the app.
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.timer?.invalidate()
                    self?.timer = nil
                    self?.detachHotkey()
                }
            }
        }
        // Sit on the left of the screen, leaving room for System Settings on the right.
        if let screen = NSScreen.main, let w = window {
            let vf = screen.visibleFrame
            w.setFrameOrigin(NSPoint(x: vf.minX + max(40, vf.width * 0.12), y: vf.midY - w.frame.height / 2))
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        if model.step == .signIn { checkSignIn() }
    }

    func close() {
        timer?.invalidate()
        timer = nil
        detachHotkey()
        window?.orderOut(nil)
    }

    // MARK: shortcut step

    /// Hooks the live keycaps and the test up to the shortcut watcher while that step shows.
    private func stepChanged() {
        if model.step == .shortcut { attachHotkey() } else { detachHotkey() }
    }

    private func attachHotkey() {
        if !Settings.shared.shortcutStepSeen { Settings.shared.shortcutStepSeen = true; Settings.shared.save() }
        model.hotkey = Settings.shared.toggleHotkey
        model.testPresses = 0
        guard let tap = hotkeyTap, tap.isInstalled else { model.tapReady = false; return }
        model.tapReady = true
        tap.onKeys = { [weak self] k in self?.model.keyState = k }
        tap.testHandler = { [weak self] in
            guard let self, !self.model.recording else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.6)) { self.model.testPresses += 1 }
        }
    }

    private func detachHotkey() {
        hotkeyTap?.cancelRecording()
        hotkeyTap?.onKeys = nil
        hotkeyTap?.testHandler = nil
        model.recording = false
    }

    func recordShortcut() {
        guard let tap = hotkeyTap, tap.isInstalled else { return }
        model.recording = true
        tap.record { [weak self] hk in
            guard let self else { return }
            self.model.recording = false
            guard let hk else { return }
            Settings.shared.toggleHotkey = hk
            Settings.shared.save()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                self.model.hotkey = hk
                self.model.testPresses = 0
            }
            LaunchLog.shared.event("hotkey.set", ["hotkey": hk.display])
        }
    }

    func cancelRecording() { hotkeyTap?.cancelRecording() }

    func resetShortcut() {
        hotkeyTap?.cancelRecording()
        hotkeyTap?.hotkey = .default
        Settings.shared.toggleHotkey = .default
        Settings.shared.save()
        withAnimation { model.hotkey = .default; model.testPresses = 0 }
    }

    // MARK: state

    private func refresh() {
        model.axOK = AXIsProcessTrusted()
        model.screenOK = CGPreflightScreenCaptureAccess()
        model.micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private func firstUnmetStep() -> OnboardingModel.Step {
        refresh()
        if !model.axOK { return .accessibility }
        if !model.screenOK { return .screen }
        if Settings.shared.voiceEnabled && !model.micOK { return .voice }
        return .signIn
    }

    private var advancing = false

    private func tick() {
        refresh()
        // Accessibility arrived after the shortcut step opened: hook the watcher up now.
        if model.step == .shortcut && !model.tapReady && hotkeyTap?.isInstalled == true { stepChanged() }
        let satisfied: Bool
        switch model.step {
        case .accessibility: satisfied = model.axOK
        case .screen: satisfied = model.screenOK
        case .voice: satisfied = model.micOK
        default: satisfied = false
        }
        guard satisfied, !advancing else { return }
        advancing = true
        // Let the check mark land, then move on.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self else { return }
            self.advancing = false
            self.next()
            NSApp.activate()
            self.window?.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: actions

    func next() {
        Settings.shared.welcomeSeen = true
        Settings.shared.save()
        let order = OnboardingModel.Step.allCases
        var i = (order.firstIndex(of: model.step) ?? 0) + 1
        // Skip steps that are already done.
        while i < order.count {
            let s = order[i]
            let done = (s == .accessibility && model.axOK) || (s == .screen && model.screenOK)
                || (s == .voice && (model.micOK || !Settings.shared.voiceEnabled))
            if !done { break }
            i += 1
        }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { model.step = order[min(i, order.count - 1)] }
        if model.step == .signIn { checkSignIn() }
        stepChanged()
    }

    func openSettings(for step: OnboardingModel.Step) {
        let pane: String
        switch step {
        case .accessibility:
            pane = "Privacy_Accessibility"
        case .screen:
            pane = "Privacy_ScreenCapture"
            // Registers SpaceLaunch in the list too, so a toggle may already be waiting there.
            _ = CGRequestScreenCaptureAccess()
            model.openedScreenSettings = true
        default:
            pane = "Privacy_Microphone"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    func allowMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            SFSpeechRecognizer.requestAuthorization { _ in }
            DispatchQueue.main.async {
                self.model.micOK = granted
                if !granted { self.openSettings(for: .voice) }
            }
        }
    }

    func skipVoice() {
        Settings.shared.voiceEnabled = false
        Settings.shared.save()
        next()
    }

    /// Screen Recording only takes effect after a relaunch; onboarding resumes where it left off.
    func reopen() {
        Settings.shared.welcomeSeen = true
        Settings.shared.save()
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 0.6; /usr/bin/open -n \"\(path)\""]
        try? p.run()
        NSApp.terminate(nil)
    }

    func checkSignIn() {
        model.signIn = .checking
        Task {
            let err = await client.verify()
            model.signIn = err == nil ? .ok : .unknown
        }
    }

    private let signInFlow = ClaudeSignIn()

    /// Browser sign-in with your Claude account: no API key needed.
    func signInWithClaude() {
        guard !model.signingIn else { return }
        model.signingIn = true
        model.signIn = .unknown
        Task {
            let outcome = await signInFlow.start()
            model.signingIn = false
            switch outcome {
            case .success:
                checkSignIn()
            case .cancelled:
                break
            case .failed(let msg):
                model.signIn = .failed(msg)
            }
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
        }
    }

    func cancelSignIn() { signInFlow.cancel() }

    func connect() {
        let key = model.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        model.signIn = .checking
        Task {
            if let err = await client.verify(apiKey: key) {
                model.signIn = .failed(err)
            } else {
                Keychain.setAPIKey(key)
                model.apiKey = ""
                model.signIn = .ok
            }
        }
    }
}

// MARK: - Views

private let coral = Orb.coral

private struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    let actions: OnboardingController

    var body: some View {
        VStack(spacing: 0) {
            Orb(thinking: model.signingIn || model.signIn == .checking, listening: model.step == .voice,
                donePulse: model.step.rawValue)
                .frame(width: 128, height: 128)
                .padding(.top, 34)

            dots.padding(.top, 14)

            VStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 44)
            .padding(.top, 18)
            .id(model.step)
            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                    removal: .move(edge: .leading).combined(with: .opacity)))

            Spacer(minLength: 16)
            stepContent
                .padding(.horizontal, 36)
            Spacer(minLength: 24)
        }
        .frame(width: 440, height: 540)
        .background(
            LinearGradient(colors: [Color(red: 0.99, green: 0.96, blue: 0.93), Color(red: 0.97, green: 0.92, blue: 0.87)],
                           startPoint: .top, endPoint: .bottom)
        )
        .environment(\.colorScheme, .light)
    }

    private var dots: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingModel.Step.allCases.dropFirst().dropLast(), id: \.self) { s in
                Capsule()
                    .fill(s == model.step ? coral : coral.opacity(s.rawValue < model.step.rawValue ? 0.55 : 0.18))
                    .frame(width: s == model.step ? 18 : 6, height: 6)
            }
        }
        .opacity(model.step == .welcome || model.step == .done ? 0 : 1)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.step)
    }

    private var title: String {
        switch model.step {
        case .welcome: return "Meet SpaceLaunch"
        case .accessibility: return "Let it use your Mac"
        case .screen: return "Let it see your screen"
        case .voice: return "Talk to it"
        case .signIn: return "Connect to Claude"
        case .shortcut: return "Your on/off shortcut"
        case .done: return "You're all set"
        }
    }

    private var subtitle: String {
        switch model.step {
        case .welcome:
            return "Say or type what you want, and watch it happen on your Mac. Setup takes about a minute."
        case .accessibility:
            return "So it can click, type and read app controls. Drag the tile into the Accessibility list, then switch it on."
        case .screen:
            return "So it can check its work. Drag the tile into the Screen Recording list and switch it on. If macOS asks to reopen SpaceLaunch, say yes."
        case .voice:
            return "It listens on your Mac for “\(Settings.shared.wakeDisplay)”. Speech is turned into text on-device."
        case .signIn:
            return "Sign in with your Claude account in the browser. No API key needed."
        case .shortcut:
            if model.recording {
                return "Press your new shortcut now: hold Space and tap a key, or use ⌘, ⌃ or ⌥ with a key. Esc cancels."
            }
            return model.hotkey.holdSpace
                ? "Hold Space, then tap \(model.hotkey.keyLabel) to switch SpaceLaunch on or off from anywhere. Normal typing isn't affected. Try it now."
                : "Press \(model.hotkey.display) to switch SpaceLaunch on or off from anywhere. Try it now."
        case .done:
            return "Just talk: it listens while it's on and keeps up with follow-ups. Press \(model.hotkey.display) to switch it on or off."
        }
    }

    @ViewBuilder private var stepContent: some View {
        switch model.step {
        case .welcome:
            PrimaryButton("Get started") { actions.next() }

        case .accessibility, .screen:
            let granted = model.step == .accessibility ? model.axOK : model.screenOK
            VStack(spacing: 14) {
                DragTile(granted: granted)
                HStack(spacing: 10) {
                    SecondaryButton("Open System Settings") { actions.openSettings(for: model.step) }
                    if model.step == .screen && model.openedScreenSettings && !granted {
                        SecondaryButton("Reopen SpaceLaunch") { actions.reopen() }
                    }
                }
                WaitingLabel(granted: granted, waiting: "Waiting for you to switch SpaceLaunch on…")
            }

        case .voice:
            VStack(spacing: 12) {
                PrimaryButton(model.micOK ? "Microphone on" : "Allow microphone") { actions.allowMicrophone() }
                    .disabled(model.micOK)
                Button("Skip, I'll type instead") { actions.skipVoice() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

        case .signIn:
            VStack(spacing: 12) {
                if model.signIn == .ok {
                    WaitingLabel(granted: true, waiting: "")
                    PrimaryButton("Continue") { actions.next() }
                } else if model.signingIn {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Finish signing in in your browser…").foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12))
                    Button("Cancel") { actions.cancelSignIn() }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    PrimaryButton("Sign in with Claude") { actions.signInWithClaude() }
                    if case .failed(let msg) = model.signIn {
                        Text(msg).font(.system(size: 12)).foregroundStyle(coral)
                            .multilineTextAlignment(.center)
                    } else if model.signIn == .checking {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Checking…") }
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    if model.showKeyField {
                        HStack(spacing: 8) {
                            SecureField("sk-ant-…", text: $model.apiKey)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13, design: .monospaced))
                                .padding(.horizontal, 12).padding(.vertical, 9)
                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(coral.opacity(0.25)))
                                .focusEffectDisabled()
                                .onSubmit { actions.connect() }
                            PrimaryButton("Connect", compact: true) { actions.connect() }
                                .disabled(model.apiKey.isEmpty || model.signIn == .checking)
                        }
                    } else {
                        Button("Use an API key instead") { model.showKeyField = true }
                            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
            }

        case .shortcut:
            ShortcutStep(model: model, actions: actions)

        case .done:
            PrimaryButton("Start using SpaceLaunch") { model.onFinish() }
        }
    }
}

/// Bind the on/off shortcut: big keycaps that light up as you press them, a recorder, and a
/// quick test (pressing the shortcut here only checks it, it doesn't switch SpaceLaunch off).
private struct ShortcutStep: View {
    @ObservedObject var model: OnboardingModel
    let actions: OnboardingController

    private var tested: Bool { model.testPresses > 0 }

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                if model.recording {
                    HStack(spacing: 10) {
                        Keycap(label: model.keyState.space ? "Space" : "…", pressed: model.keyState.space)
                        Text("+").font(.system(size: 18, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
                        Keycap(label: "?", pressed: false)
                    }
                    .transition(.opacity)
                } else {
                    KeycapRow(labels: model.hotkey.keyLabels, pressed: model.hotkey.pressed(model.keyState))
                        .transition(.opacity)
                }
            }
            .frame(height: 70)

            Group {
                if !model.tapReady {
                    Text("Switch on Accessibility first; the shortcut needs it.")
                        .foregroundStyle(coral)
                } else if model.recording {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Listening for your shortcut…") }
                        .foregroundStyle(.secondary)
                } else if tested {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(model.testPresses == 1 ? "It works!" : "It works! (\(model.testPresses) presses)")
                    }
                    .transition(.scale.combined(with: .opacity))
                } else {
                    Text("Press it now to test it").foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12, weight: .medium))
            .frame(height: 18)

            if tested && !model.recording {
                PrimaryButton("Continue") { actions.next() }
            }
            HStack(spacing: 10) {
                if model.recording {
                    SecondaryButton("Cancel") { actions.cancelRecording() }
                } else {
                    SecondaryButton("Change shortcut") { actions.recordShortcut() }
                    if model.hotkey != .default {
                        SecondaryButton("Use Space + \\") { actions.resetShortcut() }
                    }
                }
            }
            .disabled(!model.tapReady)
            if !tested && !model.recording {
                Button("Skip the test") { actions.next() }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.recording)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: tested)
    }
}

/// The draggable app tile. Dropping it into a System Settings privacy list adds SpaceLaunch.
private struct DragTile: View {
    let granted: Bool
    @State private var hover = false

    var body: some View {
        HStack(spacing: 14) {
            AppIconImage()
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text("SpaceLaunch").font(.system(size: 14, weight: .semibold))
                Text(granted ? "Switched on" : "Drag me into the list →")
                    .font(.system(size: 12))
                    .foregroundStyle(granted ? Color.green : .secondary)
            }
            Spacer()
            Image(systemName: granted ? "checkmark.circle.fill" : "hand.draw")
                .font(.system(size: 20))
                .foregroundStyle(granted ? Color.green : coral)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.white.opacity(hover ? 1 : 0.85)))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(granted ? Color.green.opacity(0.5) : coral.opacity(0.45),
                              style: StrokeStyle(lineWidth: 1.5, dash: granted ? [] : [6, 4]))
        )
        .shadow(color: .black.opacity(hover ? 0.12 : 0.06), radius: hover ? 12 : 6, y: 3)
        .scaleEffect(hover ? 1.015 : 1)
        .animation(.easeOut(duration: 0.15), value: hover)
        .onHover { hover = $0 }
        .onDrag {
            NSItemProvider(contentsOf: Bundle.main.bundleURL) ?? NSItemProvider()
        } preview: {
            AppIconImage().frame(width: 64, height: 64)
        }
        .help("Drag into the list in System Settings")
    }
}

private struct WaitingLabel: View {
    let granted: Bool
    let waiting: String

    var body: some View {
        HStack(spacing: 6) {
            if granted {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Done").foregroundStyle(.primary)
            } else {
                ProgressView().controlSize(.small)
                Text(waiting).foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12))
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: granted)
    }
}

private struct PrimaryButton: View {
    let title: String
    var compact = false
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, compact: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.compact = compact; self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, compact ? 16 : 28)
                .padding(.vertical, compact ? 9 : 11)
                .frame(minWidth: compact ? nil : 220)
                .background(Capsule().fill(LinearGradient(colors: [Orb.apricot, Orb.coral],
                                                          startPoint: .top, endPoint: .bottom)))
                .shadow(color: coral.opacity(0.35), radius: 8, y: 3)
                .opacity(enabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

private struct SecondaryButton: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(coral)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Capsule().fill(coral.opacity(0.1)))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

/// The app's real icon (from the bundle), falling back to the drawn one outside a bundle.
private struct AppIconImage: View {
    var body: some View {
        if Bundle.main.bundleURL.pathExtension == "app" {
            Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
        } else {
            AppIconView()
        }
    }
}

// MARK: - Previews for the self-test (rendered off screen, never shown)

extension OnboardingController {
    @MainActor
    static func previewImage(step: OnboardingModel.Step, hotkey: ToggleHotkey, keys: HotkeyKeyState = HotkeyKeyState(),
                             presses: Int = 0, recording: Bool = false) -> CGImage? {
        let c = OnboardingController()
        c.model.step = step
        c.model.hotkey = hotkey
        c.model.keyState = keys
        c.model.testPresses = presses
        c.model.recording = recording
        c.model.tapReady = true
        let r = ImageRenderer(content: OnboardingView(model: c.model, actions: c))
        r.scale = 2
        return r.cgImage
    }
}
