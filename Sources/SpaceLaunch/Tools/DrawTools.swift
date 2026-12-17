import AppKit

/// Runs `body(i)` for i in 0..<count at a steady `hz` on a dedicated high-priority thread, with
/// absolute deadlines (no drift, no cooperative-pool jitter). Throws the body's first error.
enum EventPacer {
    static func run(count: Int, hz: Double, _ body: @escaping (Int) throws -> Void) async throws {
        guard count > 0 else { return }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let t = Thread {
                let start = Mono.now
                let period = UInt64(1e9 / hz)
                do {
                    for i in 0..<count {
                        try body(i)
                        let next = start + UInt64(i + 1) * period
                        let now = Mono.now
                        if next > now { usleep(useconds_t((next - now) / 1000)) }
                    }
                    c.resume()
                } catch {
                    c.resume(throwing: error)
                }
            }
            t.name = "SpaceLaunch.EventPacer"
            t.qualityOfService = .userInteractive
            t.start()
        }
    }
}

/// Path math for drawing (pure, unit-tested).
enum DrawPath {
    /// Catmull-Rom spline through the points (`closed` joins the end back to the start).
    static func smooth(_ pts: [CGPoint], closed: Bool, perSegment: Int = 12) -> [CGPoint] {
        guard pts.count >= 3 else { return pts }
        let n = pts.count
        func p(_ i: Int) -> CGPoint {
            if closed { return pts[((i % n) + n) % n] }
            return pts[min(max(i, 0), n - 1)]
        }
        var out: [CGPoint] = []
        let segments = closed ? n : n - 1
        for i in 0..<segments {
            let p0 = p(i - 1), p1 = p(i), p2 = p(i + 1), p3 = p(i + 2)
            for s in 0..<perSegment {
                let t = CGFloat(s) / CGFloat(perSegment)
                let t2 = t * t, t3 = t2 * t
                let x = 0.5 * ((2 * p1.x) + (-p0.x + p2.x) * t + (2 * p0.x - 5 * p1.x + 4 * p2.x - p3.x) * t2 + (-p0.x + 3 * p1.x - 3 * p2.x + p3.x) * t3)
                let y = 0.5 * ((2 * p1.y) + (-p0.y + p2.y) * t + (2 * p0.y - 5 * p1.y + 4 * p2.y - p3.y) * t2 + (-p0.y + 3 * p1.y - 3 * p2.y + p3.y) * t3)
                out.append(CGPoint(x: x, y: y))
            }
        }
        out.append(closed ? pts[0] : pts[n - 1])
        return out
    }

    static func length(_ pts: [CGPoint]) -> CGFloat {
        zip(pts, pts.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    /// `count` points evenly spaced by arc length along the polyline (first and last included).
    static func resample(_ pts: [CGPoint], count: Int) -> [CGPoint] {
        guard pts.count >= 2, count >= 2 else { return pts }
        let total = length(pts)
        guard total > 0 else { return Array(repeating: pts[0], count: count) }
        var out: [CGPoint] = []
        var seg = 0
        var segStart: CGFloat = 0
        var segLen = hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y)
        for k in 0..<count {
            let d = total * CGFloat(k) / CGFloat(count - 1)
            while d > segStart + segLen && seg < pts.count - 2 {
                segStart += segLen
                seg += 1
                segLen = hypot(pts[seg + 1].x - pts[seg].x, pts[seg + 1].y - pts[seg].y)
            }
            let t = segLen > 0 ? min(1, max(0, (d - segStart) / segLen)) : 0
            out.append(CGPoint(x: pts[seg].x + (pts[seg + 1].x - pts[seg].x) * t, y: pts[seg].y + (pts[seg + 1].y - pts[seg].y) * t))
        }
        return out
    }

    /// A closed circle (first point repeated at the end), starting at the top, clockwise on screen.
    static func circle(center c: CGPoint, radius r: CGFloat, points: Int = 72) -> [CGPoint] {
        var pts = (0..<points).map { i in
            let a = -CGFloat.pi / 2 + 2 * .pi * CGFloat(i) / CGFloat(points)
            return CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
        }
        pts.append(pts[0])
        return pts
    }
}

/// `draw_path` (A8): one smooth stroke through many points in a single call (draw a circle, a
/// signature, an arrow, a shape in a paint/notes canvas).
final class DrawTools: ToolProvider {
    private let driver: ComputerDriver
    init(driver: ComputerDriver) { self.driver = driver }

    let toolDefinitions: [JSON] = [
        customTool(
            name: "draw_path",
            description: "Draw one smooth stroke with the mouse in a single call: press at the first point, glide through all the points, release. Use for drawing in canvases (Notes sketch, Preview markup, Paint, Freeform, whiteboards): circles, shapes, lines, underlines, signatures, arrows. For a circle pass center + radius instead of points. Coordinates are screenshot pixels. Call it once per stroke; pick the drawing tool first.",
            properties: [
                "points": ["type": "array", "items": ["type": "array", "items": ["type": "number"] as JSON] as JSON,
                           "description": "[[x, y], …] in screenshot pixels, at least 2. Corners of a shape, or samples along a curve."] as JSON,
                "center": ["type": "array", "items": ["type": "number"] as JSON,
                           "description": "Circle center [x, y] (use with radius instead of points)."] as JSON,
                "radius": ["type": "number", "description": "Circle radius in screenshot pixels."] as JSON,
                "smooth": ["type": "boolean", "description": "Curve smoothly through the points (default true). false = straight segments with sharp corners (rectangles, stars)."] as JSON,
                "closed": ["type": "boolean", "description": "Return to the first point at the end (default false; circles are always closed)."] as JSON,
                "duration": ["type": "number", "description": "Seconds for the stroke, 0.2-10. Default scales with length (about 600 px/s)."] as JSON,
            ],
            required: []),
    ]

    func handles(name: String, toolset: String?) -> Bool { toolset == nil && name == "draw_path" }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        let global = try Self.globalPath(input, map: { try self.driver.screenshotToGlobal($0) })
        let shotLen = DrawPath.length(global) / max(0.01, driver.screenshotLengthToGlobal(1))
        var duration = input.double("duration") ?? Double(min(4, max(0.4, shotLen / 600)))
        duration = min(10, max(0.2, duration))
        let probe = Settle.begin(driver: driver)
        let r = try await driver.drawStroke(global, duration: duration)
        let s = await Settle.until(probe)
        return .ok("Drew a stroke through \(global.count) points (\(r.events) mouse events, \(String(format: "%.1f", Double(r.ms) / 1000)) s). \(Settle.effect(probe, s))")
    }

    /// Input -> the stroke in global points (smoothed and closed as asked).
    static func globalPath(_ input: JSON, map: (CGPoint) throws -> CGPoint) throws -> [CGPoint] {
        var shot: [CGPoint]
        var closed = input.bool("closed") ?? false
        var smooth = input.bool("smooth") ?? true
        if let c = input.point("center") {
            guard let r = input.double("radius"), r > 0 else { throw ToolError("A circle needs radius > 0 with center.") }
            shot = DrawPath.circle(center: c, radius: CGFloat(r))
            closed = false   // already closed
            smooth = false   // already dense
        } else {
            guard let raw = input["points"] as? [Any], raw.count >= 2 else {
                throw ToolError("draw_path needs points [[x, y], …] (at least 2), or center + radius for a circle.")
            }
            shot = try raw.map { p in
                guard let a = p as? [Any], a.count == 2, let x = (a[0] as? NSNumber)?.doubleValue, let y = (a[1] as? NSNumber)?.doubleValue else {
                    throw ToolError("Each point must be [x, y] in screenshot pixels.")
                }
                return CGPoint(x: x, y: y)
            }
        }
        if smooth && shot.count >= 3 {
            shot = DrawPath.smooth(shot, closed: closed)
        } else if closed, let f = shot.first {
            shot.append(f)
        }
        return try shot.map(map)
    }
}
