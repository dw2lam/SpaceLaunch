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
    /// Static rendering (app icon): a fixed frame.
    var frozenTime: Double? = nil
    /// Ball radius as a fraction of the view's half-size. The blur needs the rest.
    var size: CGFloat = 0.46

    @State private var snapAt = -100.0
    @State private var actionAt = -100.0
    @State private var doneAt = -100.0
    @State private var failAt = -100.0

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
        .opacity(off ? 0.35 : 1)
        .animation(.easeInOut(duration: 0.35), value: off)
        .onChange(of: snapPulse) { _, _ in snapAt = Self.now }
        .onChange(of: actionPulse) { _, _ in actionAt = Self.now }
        .onChange(of: donePulse) { _, _ in doneAt = Self.now }
        .onChange(of: failPulse) { _, _ in failAt = Self.now }
    }

    /// A damped spring kick: starts at 1, wobbles back to 0 over about `length` seconds.
    private static func kick(_ since: Double, length: Double = 0.6, wobbles: Double = 2) -> Double {
        guard since >= 0, since < length else { return 0 }
        let p = since / length
        return cos(p * .pi * 2 * wobbles) * pow(1 - p, 2)
    }

    private func canvas(t: Double) -> some View {
        let grey = paused || off
        func c(_ color: Color, _ g: Double) -> Color { grey ? Color(white: g) : color }

        // Scale and motion, all computed here so nothing ever leaves the frame.
        var scale = 1 + 0.025 * sin(t * (thinking ? 4.2 : 1.3))
        if listening { scale += 0.035 * (0.5 + 0.5 * sin(t * 6)) }
        if dragging { scale += 0.06 }
        scale += 0.08 * Self.kick(t - actionAt, length: 0.45, wobbles: 1)
        var sx = scale, sy = scale
        let snap = Self.kick(t - snapAt, length: 0.6, wobbles: 2)
        sx += 0.08 * snap; sy -= 0.08 * snap
        let hop = -0.08 * max(0, Self.kick(t - doneAt, length: 0.55, wobbles: 1))
        let shake = 0.06 * Self.kick(t - failAt, length: 0.5, wobbles: 3)

        // Rotation: a slow drift, a steady spin while thinking.
        let spin = thinking ? t * 1.6 : (running ? t * 0.5 : sin(t * 0.3) * 0.08)
        let reach = listening ? 0.06 * (0.5 + 0.5 * sin(t * 6)) : 0

        return Canvas { gc, sz in
            let half = min(sz.width, sz.height) / 2
            let R = half * size * 1.35   // ray length
            let center = CGPoint(x: sz.width / 2 + CGFloat(shake) * half, y: sz.height / 2 + CGFloat(hop) * half)

            // Soft glow behind the spark.
            gc.drawLayer { g in
                g.addFilter(.blur(radius: half * 0.2))
                let gr = R * 0.62
                g.fill(Path(ellipseIn: CGRect(x: center.x - gr, y: center.y - gr, width: gr * 2, height: gr * 2)),
                       with: .color(c(Self.coral, 0.7).opacity(thinking ? 0.5 : 0.32)))
            }

            // The spark, as overlapping see-through petals in alternating shades (like Apple's
            // Breathe / Cycle Tracking flowers, but softer). Where petals overlap, color deepens.
            gc.drawLayer { g in
                g.addFilter(.blur(radius: half * 0.1))
                // Just two shades of the same coral, alternating.
                let palette: [Color] = [c(Self.coral, 0.62), c(Self.apricot, 0.78)]
                let n = Self.rays.count
                for (i, f) in Self.rays.enumerated() {
                    let a = spin + Double(i) / Double(n) * 2 * .pi + (i % 2 == 0 ? 0.04 : -0.03)
                    let len = R * f * CGFloat(1 + reach * (i % 2 == 0 ? 1 : -0.5))
                    let petal = Self.petalPath(center: center, angle: a, length: len, width: R * 0.46,
                                               sx: CGFloat(sx), sy: CGFloat(sy))
                    let tip = CGPoint(x: center.x + CGFloat(cos(a)) * len * CGFloat(sx),
                                      y: center.y + CGFloat(sin(a)) * len * CGFloat(sy))
                    let color = palette[i % palette.count]
                    g.fill(petal, with: .linearGradient(
                        Gradient(colors: [color.opacity(0.45), color.opacity(0.7)]),
                        startPoint: center, endPoint: tip))
                }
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

    /// Ray lengths (fraction of the longest), going around: uneven, like Claude's spark.
    private static let rays: [CGFloat] = [1.0, 0.8, 0.95, 0.76, 0.98, 0.84, 0.93, 0.78, 1.0, 0.82, 0.9, 0.77]

    /// Claude-style spark: tapered rays with rounded ends around a solid center.
    static func sparkPath(center c: CGPoint, length L: CGFloat, sx: CGFloat, sy: CGFloat,
                          rotation: Double, reach: Double) -> Path {
        var p = Path()
        let n = rays.count
        for (i, f) in rays.enumerated() {
            let a = rotation + Double(i) / Double(n) * 2 * .pi + (i % 2 == 0 ? 0.04 : -0.03)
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
