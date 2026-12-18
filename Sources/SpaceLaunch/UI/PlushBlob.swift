import SwiftUI

/// SpaceLaunch's avatar: a soft Claude-style spark in warm coral, with a gentle glow.
///
/// Every motion is computed inside the drawing and kept within the view's bounds (the ball plus
/// its blur never reaches the edge), so it can't be clipped.
///
/// It reacts to what it's doing:
///  - idle: slow breathing
///  - listening: a gentle pulse
///  - thinking (waiting on Claude): the spark spins
///  - acting: a quick swell each time it clicks, types or opens something
///  - done: a little hop · failed: a small shake
///  - paused: muted grey · off: faded
///  - dragging: grows a little · snapped: squash and spring back
struct Orb: View {
    var running = false
    var thinking = false
    var listening = false
    var paused = false
    var off = false
    var dragging = false
    var snapPulse = 0
    var actionPulse = 0
    var donePulse = 0
    var failPulse = 0
    /// Switched on or off: a jump (on: a happy jump with a twirl; off: a small hop, then it
    /// squashes down sleepily and fades).
    var powerPulse = 0
    var powerOn = true
    /// Previews only: seconds since the on/off jump started (nil = use the real pulse).
    var previewPowerElapsed: Double? = nil
    /// Static rendering (app icon): a fixed frame.
    var frozenTime: Double? = nil
    /// Ball radius as a fraction of the view's half-size. The blur needs the rest.
    var size: CGFloat = 0.46

    @State private var snapAt = -100.0
    @State private var actionAt = -100.0
    @State private var doneAt = -100.0
    @State private var failAt = -100.0
    @State private var powerAt = -100.0

    static let cream = Color(red: 1.00, green: 0.90, blue: 0.80)
    static let peach = Color(red: 1.00, green: 0.76, blue: 0.60)
    static let apricot = Color(red: 0.98, green: 0.62, blue: 0.44)
    static let coral = Color(red: 0.85, green: 0.47, blue: 0.34)
    static let rose = Color(red: 0.94, green: 0.56, blue: 0.53)
    static let ember = Color(red: 0.76, green: 0.37, blue: 0.26)

    private static var now: Double { Date().timeIntervalSinceReferenceDate }

    var body: some View {
        Group {
            if let t = frozenTime {
                canvas(t: t)
            } else {
                TimelineView(.animation(minimumInterval: 1 / 60, paused: false)) { ctx in
                    canvas(t: ctx.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .opacity(off ? 0.5 : 1)
        // Fade only after the off-hop has landed.
        .animation(.easeInOut(duration: 0.4).delay(off ? 0.6 : 0), value: off)
        .onChange(of: snapPulse) { _, _ in snapAt = Self.now }
        .onChange(of: actionPulse) { _, _ in actionAt = Self.now }
        .onChange(of: donePulse) { _, _ in doneAt = Self.now }
        .onChange(of: failPulse) { _, _ in failAt = Self.now }
        .onChange(of: powerPulse) { _, _ in powerAt = Self.now }
    }

    /// A damped spring kick: starts at 1, wobbles back to 0 over about `length` seconds.
    private static func kick(_ since: Double, length: Double = 0.6, wobbles: Double = 2) -> Double {
        guard since >= 0, since < length else { return 0 }
        let p = since / length
        return cos(p * .pi * 2 * wobbles) * pow(1 - p, 2)
    }

    private func canvas(t: Double) -> some View {
        let pt = previewPowerElapsed ?? (t - powerAt)        // time since switched on/off
        let jumping = pt >= 0 && pt < 1.0
        // While the off-hop plays it keeps its colour; it greys once it has landed.
        let grey = paused || (off && !(jumping && pt < 0.6))
        func c(_ color: Color, _ g: Double) -> Color { grey ? Color(white: g) : color }

        // Scale and motion, all computed here so nothing ever leaves the frame.
        var scale = 1 + 0.025 * sin(t * (thinking ? 4.2 : 1.3))
        if listening { scale += 0.035 * (0.5 + 0.5 * sin(t * 6)) }
        if dragging { scale += 0.06 }
        scale += 0.08 * Self.kick(t - actionAt, length: 0.45, wobbles: 1)
        var sx = scale, sy = scale
        let snap = Self.kick(t - snapAt, length: 0.6, wobbles: 2)
        sx += 0.08 * snap; sy -= 0.08 * snap
        var hop = -0.08 * max(0, Self.kick(t - doneAt, length: 0.55, wobbles: 1))
        let shake = 0.06 * Self.kick(t - failAt, length: 0.5, wobbles: 3)
        var twirl = 0.0

        // On/off jump: crouch, leap, land with a squash.
        if jumping {
            let height = powerOn ? 0.26 : 0.14
            let crouch = 0.08, air = powerOn ? 0.42 : 0.34
            if pt < crouch {
                let k = sin(pt / crouch * .pi)
                sx += 0.07 * k; sy -= 0.07 * k
            } else if pt < crouch + air {
                let p = (pt - crouch) / air
                hop -= height * sin(p * .pi)
                sx -= 0.05 * sin(p * .pi); sy += 0.06 * sin(p * .pi)    // stretch in the air
                if powerOn { twirl = (1 - cos(p * .pi)) / 2 * (2 * .pi / 6) }   // a sixth of a turn
            } else {
                let land = pt - crouch - air
                let k = Self.kick(land, length: powerOn ? 0.4 : 0.55, wobbles: powerOn ? 1.5 : 1)
                let squash = (powerOn ? 0.12 : 0.18) * k
                sx += squash; sy -= squash
                if powerOn { twirl = 2 * .pi / 6 }
            }
        }

        // Rotation: a slow drift, a steady spin while thinking.
        let spin = (thinking ? t * 1.6 : (running ? t * 0.5 : sin(t * 0.3) * 0.08)) + twirl
        let reach = listening ? 0.06 * (0.5 + 0.5 * sin(t * 6)) : 0

        return Canvas { gc, sz in
            let half = min(sz.width, sz.height) / 2
            let R = half * size * 1.35   // ray length
            let center = CGPoint(x: sz.width / 2 + CGFloat(shake) * half, y: sz.height / 2 + CGFloat(hop) * half)

            // A soft shadow on the "floor" under it: smaller and fainter while it's in the air.
            let lift = CGFloat(max(0, -hop))
            gc.drawLayer { g in
                g.addFilter(.blur(radius: half * 0.07))
                let w = R * (1.15 - lift * 1.6), h = R * 0.22
                let floorY = sz.height / 2 + R * 0.86
                g.fill(Path(ellipseIn: CGRect(x: sz.width / 2 - w / 2, y: floorY - h / 2, width: w, height: h)),
                       with: .color(c(Self.ember, 0.35).opacity(Double(0.22 - lift * 0.5))))
            }

            // A faint warm halo only while thinking.
            if thinking {
                gc.drawLayer { g in
                    g.addFilter(.blur(radius: half * 0.12))
                    let gr = R * 0.75
                    g.fill(Path(ellipseIn: CGRect(x: center.x - gr, y: center.y - gr, width: gr * 2, height: gr * 2)),
                           with: .color(c(Self.apricot, 0.75).opacity(0.3)))
                }
            }

            // The plush body: solid petals in two coral shades, only lightly softened at the edges.
            // Each petal is lighter near the middle and a little deeper at the tip, like stuffed fabric.
            gc.drawLayer { g in
                g.addFilter(.blur(radius: half * 0.008))
                let shades: [(Color, Color, Double, Double)] = [
                    (Self.apricot, Self.coral, 0.80, 0.62),     // deeper petals
                    (Self.peach, Self.apricot, 0.90, 0.74),     // lighter petals
                ]
                let n = Self.rays.count
                // Deeper petals first, lighter ones on top, so the shape reads as layered fabric.
                for pass in 0..<2 {
                    for (i, f) in Self.rays.enumerated() where i % 2 == pass {
                        let a = spin + Double(i) / Double(n) * 2 * .pi
                        let len = R * f * CGFloat(1 + reach * (i % 2 == 0 ? 1 : -0.5))
                        let petal = Self.petalPath(center: center, angle: a, length: len, width: R * 0.6,
                                                   sx: CGFloat(sx), sy: CGFloat(sy))
                        let tip = CGPoint(x: center.x + CGFloat(cos(a)) * len * CGFloat(sx),
                                          y: center.y + CGFloat(sin(a)) * len * CGFloat(sy))
                        let (inner, outer, gi, go) = shades[pass]
                        g.fill(petal, with: .linearGradient(
                            Gradient(colors: [c(inner, gi), c(outer, go)]),
                            startPoint: center, endPoint: tip))
                        // A soft seam, so each petal reads like a stitched piece of fabric.
                        g.stroke(petal, with: .color(c(Self.ember, 0.5).opacity(grey ? 0.12 : 0.18)), lineWidth: max(0.6, half * 0.014))
                    }
                }
                // A puffy, cushion-like middle.
                let hub = R * 0.42
                let hubRect = CGRect(x: center.x - hub * CGFloat(sx), y: center.y - hub * CGFloat(sy),
                                     width: hub * 2 * CGFloat(sx), height: hub * 2 * CGFloat(sy))
                g.fill(Path(ellipseIn: hubRect), with: .radialGradient(
                    Gradient(colors: [c(Self.cream, 0.96), c(Self.peach, 0.88), c(Self.apricot, 0.8).opacity(0)]),
                    center: CGPoint(x: center.x - hub * 0.15, y: center.y - hub * 0.2), startRadius: 0, endRadius: hub * 1.05))
            }

            // Soft sheen up and to the left, like light on a plush toy.
            gc.drawLayer { g in
                g.addFilter(.blur(radius: half * 0.09))
                let hr = R * 0.36
                let hc = CGPoint(x: center.x - R * 0.28, y: center.y - R * 0.34)
                g.fill(Path(ellipseIn: CGRect(x: hc.x - hr, y: hc.y - hr * 0.75, width: hr * 2, height: hr * 1.5)),
                       with: .color(.white.opacity(grey ? 0.18 : 0.32)))
            }
        }
    }

    /// One petal: a long rounded shape from near the center out to `length`, widest a little
    /// past the middle, with a round tip.
    static func petalPath(center c: CGPoint, angle a: Double, length L: CGFloat, width W: CGFloat,
                          sx: CGFloat, sy: CGFloat) -> Path {
        let dir = CGPoint(x: CGFloat(cos(a)), y: CGFloat(sin(a)))
        let perp = CGPoint(x: -dir.y, y: dir.x)
        func pt(_ along: CGFloat, _ side: CGFloat) -> CGPoint {
            CGPoint(x: c.x + (dir.x * along + perp.x * side) * sx, y: c.y + (dir.y * along + perp.y * side) * sy)
        }
        let w = W / 2
        var p = Path()
        p.move(to: pt(L * 0.02, 0))
        p.addCurve(to: pt(L, 0), control1: pt(L * 0.3, w * 1.15), control2: pt(L * 1.02, w * 0.95))
        p.addCurve(to: pt(L * 0.02, 0), control1: pt(L * 1.02, -w * 0.95), control2: pt(L * 0.3, -w * 1.15))
        p.closeSubpath()
        return p
    }

    /// Ray lengths (fraction of the longest), going around: an even ring of six long back petals
    /// with six shorter front petals sitting exactly between them.
    private static let rays: [CGFloat] = (0..<12).map { $0 % 2 == 0 ? 1.0 : 0.82 }

    /// Claude-style spark: tapered rays with rounded ends around a solid center.
    static func sparkPath(center c: CGPoint, length L: CGFloat, sx: CGFloat, sy: CGFloat,
                          rotation: Double, reach: Double) -> Path {
        var p = Path()
        let n = rays.count
        for (i, f) in rays.enumerated() {
            let a = rotation + Double(i) / Double(n) * 2 * .pi
            let len = L * f * CGFloat(1 + reach * (i % 2 == 0 ? 1 : -0.5))
            let dir = CGPoint(x: CGFloat(cos(a)), y: CGFloat(sin(a)))
            let perp = CGPoint(x: -dir.y, y: dir.x)
            let wb = L * 0.085, wt = L * 0.06          // half-widths at base and tip
            func pt(_ along: CGFloat, _ side: CGFloat) -> CGPoint {
                CGPoint(x: c.x + (dir.x * along + perp.x * side) * sx, y: c.y + (dir.y * along + perp.y * side) * sy)
            }
            let tipCenter = len - wt
            p.move(to: pt(0, wb))
            p.addLine(to: pt(tipCenter, wt))
            p.addQuadCurve(to: pt(tipCenter, -wt), control: pt(len + wt * 0.9, 0))
            p.addLine(to: pt(0, -wb))
            p.closeSubpath()
        }
        let hub = L * 0.2
        p.addEllipse(in: CGRect(x: c.x - hub * sx, y: c.y - hub * sy, width: hub * 2 * sx, height: hub * 2 * sy))
        return p
    }
}

/// The app icon: the soft spark on a warm cream squircle, sized by its frame.
struct AppIconView: View {
    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            // macOS icon grid: the squircle is 824/1024 of the canvas, centered.
            let tile = s * 824 / 1024
            ZStack {
                RoundedRectangle(cornerRadius: tile * 0.2237, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 1.0, green: 0.975, blue: 0.95),
                                                  Color(red: 0.97, green: 0.92, blue: 0.87)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: tile, height: tile)
                Orb(frozenTime: 3.0, size: 0.5)
                    .frame(width: tile * 0.9, height: tile * 0.9)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Off-screen renders of the avatar for review (self-test only, never shown in the app).
enum AvatarPreview {
    /// Frames of the on or off jump, left to right, with the note under the last frames,
    /// on a desktop-like backdrop.
    @MainActor
    static func strip(on: Bool, note: String) -> CGImage? {
        let times: [Double] = [0, 0.06, 0.18, 0.3, 0.42, 0.52, 0.62, 0.8, 1.4]
        let v = HStack(alignment: .top, spacing: 6) {
            ForEach(Array(times.enumerated()), id: \.offset) { i, t in
                VStack(spacing: -10) {
                    Orb(off: !on && t >= 0.6, powerOn: on, previewPowerElapsed: t, frozenTime: 3.0)
                        .frame(width: 104, height: 104)
                    VStack(spacing: 2) {
                        let parts = note.split(separator: "\n", maxSplits: 1).map(String.init)
                        Text(parts.first ?? "").font(.system(size: 13, weight: .semibold, design: .rounded))
                        if parts.count > 1 {
                            Text(parts[1]).font(.system(size: 11, weight: .medium, design: .rounded)).opacity(0.8)
                        }
                    }
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                    .shadow(color: .black.opacity(0.3), radius: 8)
                    .frame(width: 130, height: 40, alignment: .top)
                    .opacity(t >= 0.18 ? 1 : 0)
                    Text(String(format: "%.2f s", t)).font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5)).padding(.top, 14)
                }
                .frame(width: 130)
            }
        }
        .padding(18)
        .background(LinearGradient(colors: [Color(red: 0.16, green: 0.20, blue: 0.30), Color(red: 0.32, green: 0.36, blue: 0.48)],
                                   startPoint: .top, endPoint: .bottom))
        let r = ImageRenderer(content: v)
        r.scale = 2
        return r.cgImage
    }

    /// The avatar at rest, large, on light and dark backdrops, plus the app icon.
    @MainActor
    static func still() -> CGImage? {
        let v = HStack(spacing: 0) {
            Orb(frozenTime: 3.0).frame(width: 260, height: 260).padding(20)
                .background(Color(red: 0.16, green: 0.20, blue: 0.30))
            Orb(frozenTime: 3.0).frame(width: 260, height: 260).padding(20)
                .background(Color(red: 0.96, green: 0.95, blue: 0.93))
            Orb(frozenTime: 3.0).frame(width: 104, height: 104).padding(20)
                .background(Color(red: 0.55, green: 0.6, blue: 0.68))
            AppIconView().frame(width: 260, height: 260).padding(20)
                .background(Color(red: 0.92, green: 0.92, blue: 0.94))
        }
        let r = ImageRenderer(content: v)
        r.scale = 2
        return r.cgImage
    }
}
