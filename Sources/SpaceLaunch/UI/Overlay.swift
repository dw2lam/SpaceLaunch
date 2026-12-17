import AppKit
import QuartzCore

/// Shapes Claude can draw for "show me where" mode. Coordinates are GLOBAL display points
/// (Quartz space: origin top-left of the main display, y grows downward), the same space
/// CGEvent uses. Converting from screenshot pixels is the caller's job.
enum AnnotationShape {
    case arrow(from: CGPoint, to: CGPoint)
    case circle(center: CGPoint, radius: CGFloat)
    case box(CGRect)
    case point(CGPoint)
    case label(String, at: CGPoint)
}

/// Click-through transparent overlay on every display: SpaceLaunch's ghost cursor, annotations,
/// and an "acting" border. All methods are main-actor.
///
/// One borderless, non-activating, click-through panel per screen, at screen-saver level and
/// excluded from screen capture (`sharingType = .none`; the driver also excludes SpaceLaunch's whole
/// app from ScreenCaptureKit). Panels are ordered out while they have nothing to show.
@MainActor
final class Overlay {
    static let shared = Overlay()

    // MARK: style

    static let coral = CGColor(srgbRed: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0, alpha: 1)
    private static let cardColor = CGColor(srgbRed: 0.09, green: 0.09, blue: 0.10, alpha: 0.88)
    /// Ghost flight time, from Settings → Action speed (A9).
    private static var ghostDuration: CFTimeInterval { ComputerDriver.actionSpeed.ghostSeconds }
    private static let fadeDuration: CFTimeInterval = 0.25
    private static let annotationLifetime: Duration = .seconds(60)

    // MARK: state

    private final class ScreenOverlay {
        let panel: NSPanel
        let root: CALayer
        let border: CAShapeLayer
        let annotations: CALayer
        /// Cocoa frame (bottom-left origin of the primary screen, y up).
        let cocoaFrame: CGRect
        /// Same rect in Quartz global points (top-left origin, y down).
        let quartzFrame: CGRect
        let scale: CGFloat
        /// Primary screen height when this overlay was built (screens rebuild on any change).
        let primaryHeight: CGFloat

        init(panel: NSPanel, root: CALayer, border: CAShapeLayer, annotations: CALayer,
             cocoaFrame: CGRect, primaryHeight: CGFloat, scale: CGFloat) {
            self.panel = panel; self.root = root; self.border = border; self.annotations = annotations
            self.cocoaFrame = cocoaFrame; self.primaryHeight = primaryHeight; self.scale = scale
            self.quartzFrame = Overlay.cocoaToQuartz(cocoaFrame, primaryHeight: primaryHeight)
        }

        /// Global Quartz point -> this panel's layer coordinates (origin bottom-left, y up).
        func local(_ q: CGPoint) -> CGPoint {
            let c = Overlay.quartzToCocoa(q, primaryHeight: primaryHeight)
            return CGPoint(x: c.x - cocoaFrame.minX, y: c.y - cocoaFrame.minY)
        }
    }

    private var screens: [ScreenOverlay] = []
    private var observer: NSObjectProtocol?
    private var acting = false

    private let ghost = CAShapeLayer()
    private weak var ghostHost: ScreenOverlay?
    private var ghostVisible = false

    private var lastAnnotations: (shapes: [AnnotationShape], note: String?)?
    /// Pointing (F1): the label bubble and halo, and until when the ghost must stay put.
    private var pointLayers: [CALayer] = []
    private var pointUntil: Date = .distantPast
    private var pointGeneration = 0
    private var annotationGeneration = 0

    private init() {
        configureGhost()
    }

    // MARK: public API

    /// Create the overlay windows (one per screen). Safe to call more than once.
    func setup() {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.rebuild() }
            }
        }
        if screens.isEmpty { rebuild() }
    }

    /// Show / hide the thin "SpaceLaunch is acting" border.
    func setActing(_ on: Bool) {
        setup()
        acting = on
        // No screen border: the owner doesn't want the orange ring. Keep it hidden.
        for s in screens {
            s.border.opacity = 0
        }
        refreshVisibility()
    }

    /// Animate the ghost cursor to a global point. At Deliberate speed this returns when it
    /// arrives; otherwise it returns at once (A9: never hold up the action for the animation).
    func animateGhost(to point: CGPoint) async {
        guard ComputerDriver.actionSpeed.awaitGhost else { flyGhost(to: point); return }
        let d = Self.ghostDuration
        flyGhost(to: point, duration: d)
        try? await Task.sleep(nanoseconds: UInt64(d * 1e9))
    }

    /// Fire-and-forget ghost flight to a global point (`duration` nil = the action-speed default).
    /// `arc` curves the path a little, like a hand moving the pointer.
    func flyGhost(to point: CGPoint, duration: Double? = nil, arc: Bool = false) {
        setup()
        guard let target = overlay(containing: point) else { return }
        let dest = target.local(point)
        show(target)
        let d = duration ?? Self.ghostDuration

        // presentation() lags uncommitted model changes, so on (re)entry use the values set here.
        var from = ghost.presentation()?.position ?? ghost.position
        var fromOpacity = ghost.presentation()?.opacity ?? ghost.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if ghostHost !== target || !ghostVisible {
            // Enter on this screen: start from the real cursor if it is here, else at the target.
            ghost.removeAllAnimations()
            ghost.removeFromSuperlayer()
            ghost.contentsScale = target.scale
            target.root.addSublayer(ghost)
            ghostHost = target
            let cursor = CGEvent(source: nil)?.location
            let start = cursor.flatMap { Self.rect(target.quartzFrame, contains: $0) ? target.local($0) : nil } ?? dest
            ghost.position = start
            from = start
            if !ghostVisible { ghost.opacity = 0; fromOpacity = 0 }
        }
        ghost.position = dest
        ghost.opacity = 1
        CATransaction.commit()
        ghostVisible = true

        CATransaction.begin()
        let dist = hypot(dest.x - from.x, dest.y - from.y)
        if arc && dist > 40 {
            let path = CGMutablePath()
            path.move(to: from)
            // Bow the path sideways by ~18% of its length.
            let mid = CGPoint(x: (from.x + dest.x) / 2, y: (from.y + dest.y) / 2)
            let nx = -(dest.y - from.y) / dist, ny = (dest.x - from.x) / dist
            path.addQuadCurve(to: dest, control: CGPoint(x: mid.x + nx * dist * 0.18, y: mid.y + ny * dist * 0.18))
            let move = CAKeyframeAnimation(keyPath: "position")
            move.path = path
            move.duration = d
            move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ghost.add(move, forKey: "move")
        } else {
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = NSValue(point: from)
            move.toValue = NSValue(point: dest)
            move.duration = d
            move.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ghost.add(move, forKey: "move")
        }
        if fromOpacity < 1 {
            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = fromOpacity
            fadeIn.toValue = 1
            fadeIn.duration = min(d, 0.15)
            ghost.add(fadeIn, forKey: "fadeIn")
        }
        CATransaction.commit()
        refreshVisibility()   // the screen the ghost left may have nothing else to show
    }

    // MARK: pointing (F1)

    /// Fly the ghost cursor to a GLOBAL point (Quartz points) and show `label` in a soft bubble
    /// next to it, for `hold` seconds (then both fade). `display`, if given, keeps the point on
    /// that display (clamped inside it). Replaces any previous pointing.
    func point(at p: CGPoint, label: String?, display: CGDirectDisplayID? = nil, hold: TimeInterval = 3) {
        setup()
        var q = p
        if let display {
            let b = CGDisplayBounds(display)
            if b.width > 0 { q = CGPoint(x: min(max(p.x, b.minX + 2), b.maxX - 2), y: min(max(p.y, b.minY + 2), b.maxY - 2)) }
        }
        clearPointing()
        let flight = 0.45
        flyGhost(to: q, duration: flight, arc: true)
        guard let s = overlay(containing: q) else { return }
        var layers: [CALayer] = []
        // Soft halo under the tip.
        let halo = CAShapeLayer()
        let d: CGFloat = 26
        halo.contentsScale = s.scale
        halo.bounds = CGRect(x: -d / 2, y: -d / 2, width: d, height: d)
        halo.position = s.local(q)
        halo.path = CGPath(ellipseIn: halo.bounds, transform: nil)
        halo.fillColor = Self.coral.copy(alpha: 0.22)
        halo.opacity = 0
        layers.append(halo)
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            let card = makeCard(label, fontSize: 13, maxWidth: 260, scale: s.scale)
            let tip = s.local(q)
            // Below-right of the pointer tip (y-up: below = smaller y).
            let origin = CGPoint(x: tip.x + 18, y: tip.y - 22 - card.bounds.height)
            card.frame.origin = clamp(origin, size: card.bounds.size, in: s.root.bounds)
            card.opacity = 0
            layers.append(card)
        }
        for l in layers { s.annotations.addSublayer(l) }
        pointLayers = layers
        pointUntil = Date().addingTimeInterval(flight + hold)
        pointGeneration += 1
        let gen = pointGeneration
        refreshVisibility()
        // Bubble and halo appear as the ghost lands.
        DispatchQueue.main.asyncAfter(deadline: .now() + flight * 0.8) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pointGeneration == gen else { return }
                for l in layers { self.fade(l, to: 1) {} }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + flight + hold) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pointGeneration == gen else { return }
                self.clearPointing()
                self.hideGhost()
            }
        }
    }

    /// Draw a ring around a GLOBAL rect (Quartz points) with an optional label, for `hold` seconds.
    func circle(rect: CGRect, label: String?, hold: TimeInterval = 3) {
        setup()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard let s = overlay(containing: center) else { return }
        clearPointing()
        let a = s.local(CGPoint(x: rect.minX, y: rect.minY)), b = s.local(CGPoint(x: rect.maxX, y: rect.maxY))
        let r = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y)).insetBy(dx: -8, dy: -8)
        let ring = strokeLayer(CGPath(ellipseIn: r, transform: nil), scale: s.scale)
        ring.fillColor = Self.coral.copy(alpha: 0.05)
        ring.strokeEnd = 1
        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0; draw.toValue = 1; draw.duration = 0.45
        draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(draw, forKey: "draw")
        var layers: [CALayer] = [ring]
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            let card = makeCard(label, fontSize: 13, maxWidth: 260, scale: s.scale)
            let origin = CGPoint(x: r.midX - card.bounds.width / 2, y: r.minY - 10 - card.bounds.height)
            card.frame.origin = clamp(origin, size: card.bounds.size, in: s.root.bounds)
            layers.append(card)
        }
        for l in layers { s.annotations.addSublayer(l) }
        pointLayers = layers
        pointUntil = Date().addingTimeInterval(hold)
        pointGeneration += 1
        let gen = pointGeneration
        // The ghost glides to the ring's lower-right edge.
        let edge = CGPoint(x: rect.midX + rect.width * 0.36 + 6, y: rect.midY + rect.height * 0.36 + 6)
        flyGhost(to: edge, duration: 0.45, arc: true)
        refreshVisibility()
        DispatchQueue.main.asyncAfter(deadline: .now() + hold + 0.45) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pointGeneration == gen else { return }
                self.clearPointing()
                self.hideGhost()
            }
        }
    }

    /// Remove the pointing bubble/halo/ring now.
    func clearPointing() {
        pointGeneration += 1
        pointUntil = .distantPast
        let layers = pointLayers
        pointLayers = []
        for l in layers {
            fade(l, to: 0) { [weak self] in
                l.removeFromSuperlayer()
                self?.refreshVisibility()
            }
        }
    }

    /// True while a point/circle is being shown.
    var isPointing: Bool { Date() < pointUntil }

    /// Hide the ghost cursor (task ended).
    func hideGhost() {
        guard ghostVisible else { return }
        // Pointing keeps the ghost up until its hold ends (it hides itself then).
        if isPointing { return }
        ghostVisible = false
        fade(ghost, to: 0) { [weak self] in
            guard let self, !self.ghostVisible else { return }
            self.ghost.removeFromSuperlayer()
            self.ghostHost = nil
            self.refreshVisibility()
        }
    }

    /// Draw annotations (replaces any previous ones). `note` shows in a small card near them.
    func annotate(_ shapes: [AnnotationShape], note: String?) {
        setup()
        lastAnnotations = (shapes, note)
        annotationGeneration += 1
        let generation = annotationGeneration
        render(shapes, note: note)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.annotationLifetime)
            guard let self, self.annotationGeneration == generation else { return }
            self.clearAnnotations()
        }
    }

    func clearAnnotations() {
        lastAnnotations = nil
        annotationGeneration += 1
        for s in screens {
            let layers = s.annotations.sublayers ?? []
            guard !layers.isEmpty else { continue }
            fade(s.annotations, to: 0) { [weak self] in
                for l in layers { l.removeFromSuperlayer() }
                s.annotations.opacity = 1
                self?.refreshVisibility()
            }
        }
    }

    // MARK: coordinate helpers

    /// Height of the primary screen (NSScreen.screens[0]), whose bottom-left is Cocoa's origin.
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    /// Quartz global (top-left origin of the primary display, y down) -> Cocoa global
    /// (bottom-left origin of the primary display, y up). Valid on every display, because both
    /// spaces are anchored to the primary display; only y flips about its height.
    nonisolated static func quartzToCocoa(_ p: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    nonisolated static func cocoaToQuartz(_ p: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    /// Rect version: the rect's top edge in Quartz becomes its max-y edge in Cocoa.
    nonisolated static func quartzToCocoa(_ r: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    nonisolated static func cocoaToQuartz(_ r: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// Half-open containment so a point on a shared edge belongs to exactly one screen.
    nonisolated static func rect(_ r: CGRect, contains p: CGPoint) -> Bool {
        p.x >= r.minX && p.x < r.maxX && p.y >= r.minY && p.y < r.maxY
    }

    private func overlay(containing q: CGPoint) -> ScreenOverlay? {
        if let s = screens.first(where: { Self.rect($0.quartzFrame, contains: q) }) { return s }
        // Off every screen: use the nearest one.
        return screens.min { distance(q, $0.quartzFrame) < distance(q, $1.quartzFrame) }
    }

    private func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy)
    }

    // MARK: panels

    private final class OverlayPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private func rebuild() {
        for s in screens { s.panel.orderOut(nil); s.panel.close() }
        screens.removeAll()
        ghost.removeAllAnimations()
        ghost.removeFromSuperlayer()
        ghostHost = nil
        ghostVisible = false

        let ph = Self.primaryHeight
        for screen in NSScreen.screens {
            let frame = screen.frame
            let panel = OverlayPanel(contentRect: NSRect(origin: .zero, size: frame.size),
                                     styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.sharingType = .none
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.animationBehavior = .none
            panel.isExcludedFromWindowsMenu = true
            panel.setFrame(frame, display: false)

            let scale = screen.backingScaleFactor
            let root = CALayer()
            root.frame = CGRect(origin: .zero, size: frame.size)
            root.contentsScale = scale
            let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
            view.layer = root          // layer-hosting: sublayers are ours, implicit actions off below
            view.wantsLayer = true
            view.focusRingType = .none
            panel.contentView = view

            let annotations = CALayer()
            annotations.frame = root.bounds
            annotations.contentsScale = scale
            root.addSublayer(annotations)

            let border = makeBorder(size: frame.size, scale: scale)
            border.opacity = acting ? 1 : 0
            root.addSublayer(border)

            screens.append(ScreenOverlay(panel: panel, root: root, border: border, annotations: annotations,
                                         cocoaFrame: frame, primaryHeight: ph, scale: scale))
        }
        if let last = lastAnnotations { render(last.shapes, note: last.note) }
        refreshVisibility()
    }

    private func show(_ s: ScreenOverlay) {
        if !s.panel.isVisible { s.panel.orderFrontRegardless() }
    }

    /// Order panels out when they show nothing, so idle overlays cost nothing.
    private func refreshVisibility() {
        for s in screens {
            let needed = (ghostVisible && ghostHost === s) || !(s.annotations.sublayers ?? []).isEmpty
            if needed { show(s) } else if s.panel.isVisible { s.panel.orderOut(nil) }
        }
    }

    private func fade(_ layer: CALayer, to opacity: Float, completion: @escaping () -> Void) {
        let from = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion() } }
        layer.opacity = opacity
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = from
        a.toValue = opacity
        a.duration = Self.fadeDuration
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(a, forKey: "fade")
        CATransaction.commit()
    }

    // MARK: ghost cursor

    private func configureGhost() {
        // Classic pointer silhouette, tip at (0,0), drawn in y-up layer space.
        let pts: [(CGFloat, CGFloat)] = [(0, 0), (0, 17), (4.3, 13.1), (7.0, 19.3), (9.9, 18.1), (7.3, 12.1), (12.8, 12.1)]
        let k: CGFloat = 1.15
        let path = CGMutablePath()
        path.move(to: CGPoint(x: pts[0].0 * k, y: -pts[0].1 * k))
        for p in pts.dropFirst() { path.addLine(to: CGPoint(x: p.0 * k, y: -p.1 * k)) }
        path.closeSubpath()

        ghost.path = path
        ghost.bounds = .zero           // zero-size bounds: `position` is the pointer tip
        ghost.anchorPoint = .zero
        ghost.fillColor = Self.coral
        ghost.strokeColor = CGColor(gray: 1, alpha: 1)
        ghost.lineWidth = 1.5
        ghost.lineJoin = .round
        ghost.shadowPath = path
        ghost.shadowColor = CGColor(gray: 0, alpha: 1)
        ghost.shadowOpacity = 0.35
        ghost.shadowRadius = 3
        ghost.shadowOffset = CGSize(width: 0, height: -1.5)
        ghost.opacity = 0
        ghost.zPosition = 10
        ghost.actions = ["position": NSNull(), "opacity": NSNull(), "contents": NSNull()]
    }

    // MARK: acting border

    private func makeBorder(size: CGSize, scale: CGFloat) -> CAShapeLayer {
        let border = CAShapeLayer()
        border.frame = CGRect(origin: .zero, size: size)
        border.contentsScale = scale
        let inset: CGFloat = 1.5
        border.path = CGPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset),
                             cornerWidth: 10, cornerHeight: 10, transform: nil)
        border.fillColor = nil
        border.strokeColor = Self.coral.copy(alpha: 0.9)
        border.lineWidth = 3
        border.shadowColor = Self.coral
        border.shadowOpacity = 0.85
        border.shadowRadius = 9
        border.shadowOffset = .zero
        border.actions = ["opacity": NSNull()]
        return border
    }

    // MARK: annotations

    private func render(_ shapes: [AnnotationShape], note: String?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for s in screens {
            s.annotations.removeAllAnimations()
            s.annotations.opacity = 1
            s.annotations.sublayers?.forEach { $0.removeFromSuperlayer() }
        }
        for shape in shapes {
            let anchor = Self.anchor(of: shape)
            guard let s = overlay(containing: anchor) else { continue }
            for l in makeLayers(shape, on: s) { s.annotations.addSublayer(l) }
        }
        if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            let near = shapes.first.map(Self.noteAnchor) ?? CGEvent(source: nil)?.location ?? .zero
            if let s = overlay(containing: near) {
                let card = makeCard(note, fontSize: 13, maxWidth: 300, scale: s.scale)
                var p = s.local(near)
                // Below-right of the anchor (y-up: below = smaller y).
                p = CGPoint(x: p.x + 16, y: p.y - 16 - card.bounds.height)
                card.frame.origin = clamp(p, size: card.bounds.size, in: s.root.bounds)
                s.annotations.addSublayer(card)
            }
        }
        CATransaction.commit()
        refreshVisibility()
    }

    /// Point that decides which screen a shape is drawn on.
    private static func anchor(of shape: AnnotationShape) -> CGPoint {
        switch shape {
        case .arrow(_, let to): return to
        case .circle(let c, _): return c
        case .box(let r): return CGPoint(x: r.midX, y: r.midY)
        case .point(let p): return p
        case .label(_, let p): return p
        }
    }

    /// Where the note card goes, in Quartz points: away from the thing being pointed at.
    private static func noteAnchor(of shape: AnnotationShape) -> CGPoint {
        switch shape {
        case .arrow(let from, _): return from
        case .circle(let c, let r): return CGPoint(x: c.x, y: c.y + r)
        case .box(let r): return CGPoint(x: r.minX, y: r.maxY)
        case .point(let p): return p
        case .label(_, let p): return CGPoint(x: p.x, y: p.y + 14)
        }
    }

    private func strokeLayer(_ path: CGPath, scale: CGFloat) -> CAShapeLayer {
        let l = CAShapeLayer()
        l.contentsScale = scale
        l.path = path
        l.strokeColor = Self.coral
        l.fillColor = nil
        l.lineWidth = 3
        l.lineCap = .round
        l.lineJoin = .round
        l.shadowColor = Self.coral
        l.shadowOpacity = 0.55
        l.shadowRadius = 6
        l.shadowOffset = .zero
        return l
    }

    private func makeLayers(_ shape: AnnotationShape, on s: ScreenOverlay) -> [CALayer] {
        switch shape {
        case .arrow(let from, let to):
            let a = s.local(from), b = s.local(to)
            let len = hypot(b.x - a.x, b.y - a.y)
            guard len > 1 else { return makeLayers(.point(to), on: s) }
            let ux = (b.x - a.x) / len, uy = (b.y - a.y) / len
            let head: CGFloat = min(16, len * 0.5), halfWidth: CGFloat = head * 0.55
            let base = CGPoint(x: b.x - ux * head, y: b.y - uy * head)
            let path = CGMutablePath()
            path.move(to: a)
            path.addLine(to: base)
            path.move(to: b)
            path.addLine(to: CGPoint(x: base.x - uy * halfWidth, y: base.y + ux * halfWidth))
            path.addLine(to: CGPoint(x: base.x + uy * halfWidth, y: base.y - ux * halfWidth))
            path.closeSubpath()
            let l = strokeLayer(path, scale: s.scale)
            l.fillColor = Self.coral
            return [l]

        case .circle(let c, let r):
            let p = s.local(c)
            let rad = max(4, r)
            let l = strokeLayer(CGPath(ellipseIn: CGRect(x: p.x - rad, y: p.y - rad, width: rad * 2, height: rad * 2), transform: nil),
                                scale: s.scale)
            l.fillColor = Self.coral.copy(alpha: 0.06)
            return [l]

        case .box(let r):
            let a = s.local(CGPoint(x: r.minX, y: r.minY)), b = s.local(CGPoint(x: r.maxX, y: r.maxY))
            let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            let corner = min(6, rect.width / 2, rect.height / 2)
            let l = strokeLayer(CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil), scale: s.scale)
            l.fillColor = Self.coral.copy(alpha: 0.06)
            return [l]

        case .point(let q):
            let p = s.local(q)
            let d: CGFloat = 12
            let dotRect = CGRect(x: -d / 2, y: -d / 2, width: d, height: d)

            let pulse = CAShapeLayer()
            pulse.contentsScale = s.scale
            pulse.bounds = dotRect
            pulse.position = p
            pulse.path = CGPath(ellipseIn: dotRect, transform: nil)
            pulse.fillColor = Self.coral.copy(alpha: 0.45)
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 1; grow.toValue = 3.2
            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 0.9; fadeOut.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [grow, fadeOut]
            group.duration = 1.4
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.isRemovedOnCompletion = false
            pulse.add(group, forKey: "pulse")

            let dot = CAShapeLayer()
            dot.contentsScale = s.scale
            dot.bounds = dotRect
            dot.position = p
            dot.path = CGPath(ellipseIn: dotRect, transform: nil)
            dot.fillColor = Self.coral
            dot.strokeColor = CGColor(gray: 1, alpha: 1)
            dot.lineWidth = 2
            dot.shadowColor = Self.coral
            dot.shadowOpacity = 0.6
            dot.shadowRadius = 5
            dot.shadowOffset = .zero
            return [pulse, dot]

        case .label(let text, let q):
            let card = makeCard(text, fontSize: 12, maxWidth: 240, scale: s.scale)
            let p = s.local(q)
            let origin = CGPoint(x: p.x - card.bounds.width / 2, y: p.y - card.bounds.height / 2)
            card.frame.origin = clamp(origin, size: card.bounds.size, in: s.root.bounds)
            return [card]
        }
    }

    /// Small rounded dark card with white text.
    private func makeCard(_ text: String, fontSize: CGFloat, maxWidth: CGFloat, scale: CGFloat) -> CALayer {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byWordWrapping
        let attr = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor.white, .paragraphStyle: para,
        ])
        let measured = attr.boundingRect(with: CGSize(width: maxWidth, height: 2000),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading])
        let textSize = CGSize(width: ceil(measured.width) + 1, height: ceil(measured.height))
        let pad = CGSize(width: 10, height: 6)

        let card = CALayer()
        card.contentsScale = scale
        card.bounds = CGRect(x: 0, y: 0, width: textSize.width + pad.width * 2, height: textSize.height + pad.height * 2)
        card.anchorPoint = .zero
        card.backgroundColor = Self.cardColor
        card.cornerRadius = 8
        card.cornerCurve = .continuous
        card.borderColor = CGColor(gray: 1, alpha: 0.10)
        card.borderWidth = 0.5
        card.shadowColor = CGColor(gray: 0, alpha: 1)
        card.shadowOpacity = 0.25
        card.shadowRadius = 8
        card.shadowOffset = CGSize(width: 0, height: -2)

        let label = CATextLayer()
        label.contentsScale = scale
        label.string = attr
        label.isWrapped = true
        label.alignmentMode = .left
        label.frame = CGRect(origin: CGPoint(x: pad.width, y: pad.height), size: textSize)
        card.addSublayer(label)
        return card
    }

    private func clamp(_ origin: CGPoint, size: CGSize, in bounds: CGRect) -> CGPoint {
        let m: CGFloat = 8
        let x = min(max(origin.x, bounds.minX + m), max(bounds.minX + m, bounds.maxX - m - size.width))
        let y = min(max(origin.y, bounds.minY + m), max(bounds.minY + m, bounds.maxY - m - size.height))
        return CGPoint(x: x, y: y)
    }
}

/// Runs a closure at most once (main-thread use only).
private final class Once {
    private var block: (() -> Void)?
    init(_ block: @escaping () -> Void) { self.block = block }
    func fire() { let b = block; block = nil; b?() }
}
