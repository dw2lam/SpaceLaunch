import AppKit
import Combine
import SwiftUI

// The avatar: a soft orb of stacked flat-gradient circles that lives below the notch. It can be
// dragged anywhere and snaps to a few set points. Text appears below it in a separate window, so
// the text can grow without ever moving the orb: the orb stays put and the text grows downward.

/// State shown by the avatar.
final class PanelModel: ObservableObject {
    @Published var input = ""
    @Published var inputOpen = false
    /// What the user asked (shown as small text under the bubble).
    @Published var instruction = ""
    /// The final reply after a task.
    @Published var reply = ""
    @Published var status = ""
    @Published var partial = ""
    @Published var running = false
    @Published var thinking = false
    @Published var paused = false
    /// Mic is running.
    @Published var listening = false
    /// Conversation open: it hears you without the wake phrase.
    @Published var conversing = false
    /// Switched off with Space+\.
    @Published var off = false
    @Published var tier: Tier = Settings.shared.tier
    @Published var cost: Double = 0
    @Published var missingPermissions: [String] = []
    /// Text above the orb (when it sits near the bottom of a screen).
    @Published var captionsAbove = false
    @Published var dragging = false
    @Published var snapPulse = 0
    @Published var actionPulse = 0
    @Published var donePulse = 0
    @Published var failPulse = 0

    var onSubmit: (String) -> Void = { _ in }
    var onStop: () -> Void = {}
    var onTier: (Tier) -> Void = { _ in }
    var onFixPermissions: () -> Void = {}
    var onToggleInput: () -> Void = {}
    var onOrbTap: () -> Void = {}
    var onDragChanged: () -> Void = {}
    var onDragEnded: () -> Void = {}

    func add(user: Bool, _ text: String) {
        if user {
            instruction = text
            reply = ""
        } else {
            reply = text
        }
    }

    /// The text that "shoots out" of the avatar.
    var bubbleText: String {
        if off { return "" }
        if !partial.isEmpty { return "“\(partial)”" }
        if running || paused { return status }
        return reply
    }

    var hasCaptions: Bool {
        !off && (!bubbleText.isEmpty || inputOpen || !missingPermissions.isEmpty)
    }
}

/// A borderless panel that can take keyboard focus without activating the app, so the app the
/// user was in stays frontmost (that's the app SpaceLaunch acts on).
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Owns the avatar: the orb window (fixed size, never resized) and the caption window below it.
@MainActor
final class CommandPanel {
    let model = PanelModel()
    private var orbPanel: NSPanel!
    private var captionPanel: KeyablePanel!
    private var captionHost: NSHostingView<CaptionView>!
    /// Off-screen copy of the caption content, used only to measure its natural height.
    private var measureHost: NSHostingView<CaptionContent>!
    private var cancellables: Set<AnyCancellable> = []

    /// Orb center in Cocoa global coordinates (bottom-left origin).
    private var anchor: CGPoint = .zero
    private var dragStartMouse: CGPoint?
    private var dragStartAnchor: CGPoint = .zero
    private var replyHideWork: DispatchWorkItem?
    private var shrinkWork: DispatchWorkItem?

    /// The orb window's side. The ball's core is about half of it; the rest is its blur.
    static let orbFrame: CGFloat = 104
    /// The ball's visible radius (core plus the brighter part of the blur).
    static var orbRadius: CGFloat { orbFrame / 2 * 0.6 }
    static let captionWidth: CGFloat = 250
    private static let snapDistance: CGFloat = 90

    init() {
        orbPanel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.orbFrame, height: Self.orbFrame),
                           styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                           backing: .buffered, defer: false)
        captionPanel = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: Self.captionWidth, height: 40),
                                    styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                                    backing: .buffered, defer: false)
        for p in [orbPanel!, captionPanel!] as [NSPanel] {
            p.isFloatingPanel = true
            p.level = .statusBar
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.isMovable = false
        }
        let orbHost = NSHostingView(rootView: OrbView(model: model))
        orbHost.sizingOptions = []
        orbPanel.contentView = orbHost

        measureHost = NSHostingView(rootView: CaptionContent(model: model, measuring: true))
        captionHost = NSHostingView(rootView: CaptionView(model: model))
        captionHost.sizingOptions = []
        captionPanel.contentView = captionHost

        model.onToggleInput = { [weak self] in self?.toggle() }
        model.onDragChanged = { [weak self] in self?.dragChanged() }
        model.onDragEnded = { [weak self] in self?.dragEnded() }

        // Re-fit the caption window whenever what's shown changes. The orb never moves for this.
        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.layoutCaptions() } }
            .store(in: &cancellables)
        model.$reply.dropFirst().receive(on: RunLoop.main).sink { [weak self] r in
            self?.scheduleReplyHide(r)
        }.store(in: &cancellables)

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restorePlacement() }
        }
        restorePlacement()
    }

    var isVisible: Bool { orbPanel.isVisible }

    /// Test hook: frames of the orb and caption windows.
    var debugFrames: String { "orb=\(orbPanel.frame) caption=\(captionPanel.isVisible ? "\(captionPanel.frame)" : "hidden")" }

    /// Show the avatar; with `focus`, open the text field for typing.
    func show(focus: Bool = false) {
        if focus { model.inputOpen = true }
        placeOrb(animated: false)
        orbPanel.orderFrontRegardless()
        layoutCaptions()
        if focus { captionPanel.makeKeyAndOrderFront(nil) }
    }

    func hide() {
        model.inputOpen = false
        orbPanel.orderOut(nil)
        captionPanel.orderOut(nil)
    }

    /// Click / hotkey: open or close the text field. The orb itself always stays.
    func toggle() {
        if model.inputOpen && captionPanel.isKeyWindow {
            model.inputOpen = false
            captionPanel.resignKey()
        } else {
            show(focus: true)
        }
    }

    /// Give keyboard focus back to the user's app (SpaceLaunch acts on the frontmost app).
    func resignFocus() {
        model.inputOpen = false
        if captionPanel.isKeyWindow { captionPanel.resignKey() }
    }

    // MARK: placement

    private struct SnapPoint { let name: String; let center: CGPoint; let screen: NSScreen }

    private func snapPoints() -> [SnapPoint] {
        let r = Self.orbRadius
        var out: [SnapPoint] = []
        for s in NSScreen.screens {
            let f = s.frame, vf = s.visibleFrame
            let notchBottom = s.safeAreaInsets.top > 0 ? f.maxY - s.safeAreaInsets.top : vf.maxY
            out.append(SnapPoint(name: "notch", center: CGPoint(x: f.midX, y: notchBottom - 8 - r), screen: s))
            out.append(SnapPoint(name: "topLeft", center: CGPoint(x: vf.minX + 24 + r, y: vf.maxY - 14 - r), screen: s))
            out.append(SnapPoint(name: "topRight", center: CGPoint(x: vf.maxX - 24 - r, y: vf.maxY - 14 - r), screen: s))
            out.append(SnapPoint(name: "left", center: CGPoint(x: vf.minX + 16 + r, y: vf.midY), screen: s))
            out.append(SnapPoint(name: "right", center: CGPoint(x: vf.maxX - 16 - r, y: vf.midY), screen: s))
            out.append(SnapPoint(name: "bottomLeft", center: CGPoint(x: vf.minX + 24 + r, y: vf.minY + 24 + r), screen: s))
            out.append(SnapPoint(name: "bottomRight", center: CGPoint(x: vf.maxX - 24 - r, y: vf.minY + 24 + r), screen: s))
        }
        return out
    }

    /// The built-in (notched) display if there is one, else the main display.
    private func homeScreen() -> NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func restorePlacement() {
        let s = Settings.shared
        if let snap = s.avatarSnap {
            let home = homeScreen()
            let pts = snapPoints()
            if let p = pts.first(where: { $0.name == snap && $0.screen == home }) ?? pts.first(where: { $0.name == snap }) {
                anchor = p.center
            }
        } else if let x = s.avatarX, let y = s.avatarY,
                  NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(CGPoint(x: x, y: y)) }) {
            anchor = CGPoint(x: x, y: y)
        } else {
            anchor = snapPoints().first { $0.name == "notch" && $0.screen == homeScreen() }?.center ?? .zero
        }
        placeOrb(animated: false)
        layoutCaptions()
    }

    private func dragChanged() {
        let mouse = NSEvent.mouseLocation
        if dragStartMouse == nil {
            dragStartMouse = mouse
            dragStartAnchor = anchor
            model.dragging = true
        }
        guard let start = dragStartMouse else { return }
        anchor = CGPoint(x: dragStartAnchor.x + mouse.x - start.x, y: dragStartAnchor.y + mouse.y - start.y)
        placeOrb(animated: false)
        layoutCaptions()
    }

    private func dragEnded() {
        dragStartMouse = nil
        model.dragging = false
        let nearest = snapPoints().min { hypot($0.center.x - anchor.x, $0.center.y - anchor.y) < hypot($1.center.x - anchor.x, $1.center.y - anchor.y) }
        if let n = nearest, hypot(n.center.x - anchor.x, n.center.y - anchor.y) < Self.snapDistance {
            anchor = n.center
            Settings.shared.avatarSnap = n.name
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            model.snapPulse += 1
        } else {
            // Free placement: keep it fully on a screen.
            if let s = NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? NSScreen.main {
                let r = Self.orbFrame / 2
                anchor.x = min(max(anchor.x, s.frame.minX + r), s.frame.maxX - r)
                anchor.y = min(max(anchor.y, s.frame.minY + r), s.frame.maxY - r)
            }
            Settings.shared.avatarSnap = nil
        }
        placeOrb(animated: true)
        layoutCaptions(animatedMove: true)
        Settings.shared.avatarX = anchor.x
        Settings.shared.avatarY = anchor.y
        Settings.shared.save()
    }

    private var orbFrameRect: NSRect {
        NSRect(x: anchor.x - Self.orbFrame / 2, y: anchor.y - Self.orbFrame / 2, width: Self.orbFrame, height: Self.orbFrame)
    }

    private func placeOrb(animated: Bool) {
        let frame = orbFrameRect
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 1.2, 0.4, 1) // soft overshoot
                orbPanel.animator().setFrame(frame, display: true)
            }
        } else if orbPanel.frame != frame {
            orbPanel.setFrame(frame, display: true)
        }
    }

    /// Places the caption window under the orb (or above it near the bottom of a screen). Its edge
    /// next to the orb is pinned, so new text grows away from the orb.
    private func layoutCaptions(animatedMove: Bool = false) {
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main ?? NSScreen.screens[0]
        let above = anchor.y - screen.visibleFrame.minY < 200
        if model.captionsAbove != above { model.captionsAbove = above }

        guard model.hasCaptions else {
            if captionPanel.isVisible {
                // Let the fade-out finish before hiding.
                shrinkWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.model.hasCaptions else { return }
                    self.captionPanel.orderOut(nil)
                }
                shrinkWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
            }
            return
        }
        shrinkWork?.cancel()

        let w = Self.captionWidth
        let fitted = measuredCaptionHeight
        // Grow immediately; shrink a moment later so outgoing text can fade without clipping.
        var h = fitted
        if captionPanel.isVisible && fitted < captionPanel.frame.height {
            h = captionPanel.frame.height
            let work = DispatchWorkItem { [weak self] in self?.layoutCaptionsShrink() }
            shrinkWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        }
        let frame = captionFrame(height: h, above: above, screen: screen, width: w)
        if animatedMove {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 1.2, 0.4, 1)
                captionPanel.animator().setFrame(frame, display: true)
            }
        } else if captionPanel.frame != frame {
            captionPanel.setFrame(frame, display: true)
        }
        // Only take clicks when there's something to click; otherwise it's see-through to clicks.
        captionPanel.ignoresMouseEvents = !(model.inputOpen || !model.missingPermissions.isEmpty)
        if !captionPanel.isVisible { captionPanel.orderFrontRegardless() }
    }

    private var measuredCaptionHeight: CGFloat {
        measureHost.frame.size.width = Self.captionWidth
        measureHost.layoutSubtreeIfNeeded()
        return ceil(measureHost.fittingSize.height)
    }

    private func layoutCaptionsShrink() {
        guard model.hasCaptions else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main ?? NSScreen.screens[0]
        let frame = captionFrame(height: measuredCaptionHeight, above: model.captionsAbove,
                                 screen: screen, width: Self.captionWidth)
        if captionPanel.frame != frame { captionPanel.setFrame(frame, display: true) }
    }

    private func captionFrame(height h: CGFloat, above: Bool, screen: NSScreen, width w: CGFloat) -> NSRect {
        let orb = orbFrameRect
        let gap: CGFloat = -14  // the orb frame's outer ring is faint blur, so tuck the text in
        var f = NSRect(x: anchor.x - w / 2, y: 0, width: w, height: h)
        f.origin.y = above ? orb.maxY + gap : orb.minY - gap - h
        let vf = screen.frame
        if f.minX < vf.minX + 4 { f.origin.x = vf.minX + 4 }
        if f.maxX > vf.maxX - 4 { f.origin.x = vf.maxX - 4 - w }
        return f
    }

    private func scheduleReplyHide(_ reply: String) {
        replyHideWork?.cancel()
        guard !reply.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.model.running, !self.model.inputOpen else { return }
            withAnimation(.easeOut(duration: 0.35)) {
                self.model.reply = ""
                self.model.instruction = ""
            }
        }
        replyHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
    }
}

// MARK: - Views

private let coral = Orb.coral
private let coralDeep = Orb.ember

/// The orb window's content: just the orb, draggable and clickable.
struct OrbView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        Orb(running: model.running, thinking: model.thinking && model.running,
            listening: (model.conversing || !model.partial.isEmpty) && !model.running,
            paused: model.paused, off: model.off, dragging: model.dragging,
            snapPulse: model.snapPulse, actionPulse: model.actionPulse,
            donePulse: model.donePulse, failPulse: model.failPulse)
            .frame(width: CommandPanel.orbFrame, height: CommandPanel.orbFrame)
            .contentShape(Circle().inset(by: CommandPanel.orbFrame * 0.18))
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { _ in model.onDragChanged() }
                    .onEnded { _ in model.onDragEnded() }
            )
            .onTapGesture { model.onOrbTap() }
            .help("SpaceLaunch: click to talk or type, drag to move. Space+\\ turns it on or off.")
    }
}

/// The caption window: the content pinned to the edge next to the orb.
struct CaptionView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        CaptionContent(model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.captionsAbove ? .bottom : .top)
    }
}

/// The bubble, the text field, and what you asked, at their natural height.
struct CaptionContent: View {
    @ObservedObject var model: PanelModel
    var measuring = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 6) { items }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)   // room for the bubble's shadow
            .frame(width: CommandPanel.captionWidth)
            .fixedSize(horizontal: false, vertical: true)
            .animation(measuring ? nil : .spring(response: 0.32, dampingFraction: 0.8), value: model.bubbleText)
            .animation(measuring ? nil : .spring(response: 0.32, dampingFraction: 0.8), value: model.inputOpen)
            .animation(measuring ? nil : .spring(response: 0.32, dampingFraction: 0.8), value: model.instruction)
    }

    @ViewBuilder private var items: some View {
        if !model.bubbleText.isEmpty {
            Bubble(text: model.bubbleText, emphasized: model.running)
                .transition(.opacity.combined(with: .offset(y: model.captionsAbove ? 6 : -6)))
        }
        if model.inputOpen {
            inputField.transition(.opacity.combined(with: .offset(y: model.captionsAbove ? 6 : -6)))
        }
        if !model.missingPermissions.isEmpty {
            Button { model.onFixPermissions() } label: {
                Text("Needs " + model.missingPermissions.joined(separator: " + ") + ". Click to set up.")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(coral)
            }
            .buttonStyle(.plain)
        }
    }

    private var inputField: some View {
        HStack(spacing: 8) {
            TextField("What should I do?", text: $model.input)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .focused($focused)
                .focusEffectDisabled()
                .onSubmit {
                    let t = model.input.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { return }
                    model.input = ""
                    model.onSubmit(t)
                }
                .onExitCommand { model.onToggleInput() }
            if model.running {
                Button { model.onStop() } label: {
                    Image(systemName: "stop.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 18, height: 18).background(Circle().fill(coral))
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 220)
        .background(Capsule().fill(Color.black.opacity(0.62)))
        .background(Capsule().fill(.ultraThinMaterial).environment(\.colorScheme, .dark))
        .overlay(Capsule().strokeBorder(coral.opacity(0.35), lineWidth: 1))
        .onAppear { if !measuring { DispatchQueue.main.async { focused = true } } }
    }
}

/// The "what I'm about to do" text: plain white text with a soft shadow, no background.
private struct Bubble: View {
    let text: String
    let emphasized: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
            .shadow(color: .black.opacity(0.3), radius: 8)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .frame(maxWidth: 210)
            .fixedSize(horizontal: false, vertical: true)
    }
}
