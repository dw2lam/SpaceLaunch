import CoreGraphics
import Foundation

/// "Show me where" tools: draw on the user's screen instead of acting.
/// Coordinates come in screenshot pixels and are mapped through the computer driver.
final class AnnotateTools: ToolProvider {
    private let driver: ComputerDriver

    init(driver: ComputerDriver) { self.driver = driver }

    var toolDefinitions: [JSON] {
        let shape: JSON = [
            "type": "object",
            "properties": [
                "type": ["type": "string", "enum": ["arrow", "circle", "box", "point", "label"],
                         "description": "arrow: x,y -> x2,y2 (head at x2,y2). circle: center x,y + radius. box: corners x,y and x2,y2. point: pulsing dot at x,y. label: text card centered at x,y."] as JSON,
                "x": ["type": "number"] as JSON,
                "y": ["type": "number"] as JSON,
                "x2": ["type": "number"] as JSON,
                "y2": ["type": "number"] as JSON,
                "radius": ["type": "number", "description": "Circle radius in screenshot pixels."] as JSON,
                "text": ["type": "string", "description": "Label text."] as JSON,
            ] as JSON,
            "required": ["type", "x", "y"],
            "additionalProperties": false,
        ]
        return [
            customTool(
                name: "annotate",
                description: "Draw pointers/shapes/notes on the user's screen to SHOW them where something is, instead of clicking it. Coordinates are screenshot pixels. Replaces any previous annotations; they disappear after 60 s or on clear_annotations.",
                properties: [
                    "shapes": ["type": "array", "items": shape, "minItems": 1] as JSON,
                    "note": ["type": "string", "description": "Short explanation shown in a card near the first shape."] as JSON,
                ],
                required: ["shapes"]
            ),
            customTool(
                name: "clear_annotations",
                description: "Remove everything drawn with annotate.",
                properties: [:],
                required: []
            ),
        ]
    }

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && (name == "annotate" || name == "clear_annotations")
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        switch name {
        case "annotate":
            guard let raw = input["shapes"] as? [Any], !raw.isEmpty else {
                throw ToolError("annotate needs a non-empty shapes array.")
            }
            var shapes: [AnnotationShape] = []
            for (i, item) in raw.enumerated() {
                guard let obj = item as? JSON else { throw ToolError("shapes[\(i)] must be an object.") }
                shapes.append(try shape(obj, index: i))
            }
            let note = input.string("note")
            await Overlay.shared.annotate(shapes, note: note)
            return .ok("Drew \(shapes.count) annotation\(shapes.count == 1 ? "" : "s").")
        case "clear_annotations":
            await Overlay.shared.clearAnnotations()
            return .ok("Cleared annotations.")
        default:
            throw ToolError("Unknown tool '\(name)'.")
        }
    }

    private func shape(_ o: JSON, index i: Int) throws -> AnnotationShape {
        guard let type = o.string("type") else { throw ToolError("shapes[\(i)] needs a type.") }
        guard let x = o.double("x"), let y = o.double("y") else { throw ToolError("shapes[\(i)] needs x and y.") }
        let p = try global(x, y, i)
        func second() throws -> CGPoint {
            guard let x2 = o.double("x2"), let y2 = o.double("y2") else {
                throw ToolError("shapes[\(i)] (\(type)) needs x2 and y2.")
            }
            return try global(x2, y2, i)
        }
        switch type {
        case "arrow":
            return .arrow(from: p, to: try second())
        case "circle":
            let r = o.double("radius") ?? 24
            guard r > 0, r <= 2000 else { throw ToolError("shapes[\(i)] radius must be between 0 and 2000.") }
            return .circle(center: p, radius: driver.screenshotLengthToGlobal(CGFloat(r)))
        case "box":
            let q = try second()
            return .box(CGRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(q.x - p.x), height: abs(q.y - p.y)))
        case "point":
            return .point(p)
        case "label":
            guard let text = o.string("text"), !text.isEmpty else { throw ToolError("shapes[\(i)] (label) needs text.") }
            return .label(text, at: p)
        default:
            throw ToolError("shapes[\(i)] type must be arrow, circle, box, point or label.")
        }
    }

    private func global(_ x: Double, _ y: Double, _ i: Int) throws -> CGPoint {
        do {
            return try driver.screenshotToGlobal(CGPoint(x: x, y: y))
        } catch let e as ToolError {
            throw ToolError("shapes[\(i)]: \(e.message)")
        }
    }
}
