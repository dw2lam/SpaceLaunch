import AppKit
import Foundation

/// Clicky-style pointing (F1): the model ends a reply with `[POINT:x,y:label]` (screenshot pixels,
/// optional `:screenN`) or `[CIRCLE:x,y,r:label]` / `[CIRCLE:x,y,w,h:label]`, and the overlay flies
/// there. No tool call, no extra round trip. `[POINT:none]` means "nothing to point at".
struct PointTag: Equatable {
    enum Kind: Equatable {
        case point(CGPoint)
        case circle(CGRect)
        case none
    }
    var kind: Kind
    var label: String
    /// 1-based screen index from `:screenN`, if given.
    var screen: Int?

    /// Parses the inside of one tag, e.g. "POINT:420,88:Sketch button:screen1". Nil if malformed.
    static func parse(_ raw: String) -> PointTag? {
        let body = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        let upper = body.uppercased()
        let isPoint = upper.hasPrefix("POINT:"), isCircle = upper.hasPrefix("CIRCLE:")
        guard isPoint || isCircle else { return nil }
        var rest = String(body.dropFirst(isPoint ? 6 : 7))
        if isPoint, rest.trimmingCharacters(in: .whitespaces).lowercased() == "none" {
            return PointTag(kind: .none, label: "", screen: nil)
        }
        // numbers, then label, then optional screenN
        var parts = rest.components(separatedBy: ":")
        guard !parts.isEmpty else { return nil }
        let nums = parts.removeFirst().split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        var screen: Int?
        if let last = parts.last?.trimmingCharacters(in: .whitespaces).lowercased(), last.hasPrefix("screen"),
           let n = Int(last.dropFirst(6)) {
            screen = n
            parts.removeLast()
        }
        rest = parts.joined(separator: ":").trimmingCharacters(in: .whitespaces)
        if isPoint {
            guard nums.count == 2 else { return nil }
            return PointTag(kind: .point(CGPoint(x: nums[0], y: nums[1])), label: rest, screen: screen)
        }
        switch nums.count {
        case 3:
            let r = max(4, nums[2])
            return PointTag(kind: .circle(CGRect(x: nums[0] - r, y: nums[1] - r, width: 2 * r, height: 2 * r)), label: rest, screen: screen)
        case 4:
            return PointTag(kind: .circle(CGRect(x: nums[0], y: nums[1], width: max(4, nums[2]), height: max(4, nums[3]))), label: rest, screen: screen)
        default:
            return nil
        }
    }

    /// Where the overlay should land, in screenshot pixels.
    var anchor: CGPoint? {
        switch kind {
        case .point(let p): return p
        case .circle(let r): return CGPoint(x: r.midX, y: r.midY)
        case .none: return nil
        }
    }

    /// The area the user should click to "follow" this step (walkthroughs), screenshot pixels.
    var targetRect: CGRect? {
        switch kind {
        case .point(let p): return CGRect(x: p.x - 28, y: p.y - 28, width: 56, height: 56)
        case .circle(let r): return r.insetBy(dx: -12, dy: -12)
        case .none: return nil
        }
    }
}

/// Streaming filter: feed text chunks as they arrive; it returns the caption text with every tag
/// removed, and the tags found. Tags split across chunks ("[POI" + "NT:10,20:x]") are held back
/// until complete, so the caption never flashes half a tag.
final class PointTagStream {
    private var pending = ""
    private(set) var tags: [PointTag] = []
    /// All visible (tag-free) text so far.
    private(set) var visible = ""

    /// Returns the newly visible text for this chunk.
    @discardableResult
    func feed(_ chunk: String) -> String {
        pending += chunk
        var out = ""
        while !pending.isEmpty {
            guard let open = pending.firstIndex(of: "[") else {
                out += pending; pending = ""; break
            }
            out += pending[..<open]
            let tail = String(pending[open...])
            if let close = tail.firstIndex(of: "]") {
                let inner = String(tail[tail.index(after: tail.startIndex)..<close])
                if let tag = PointTag.parse(inner) {
                    tags.append(tag)
                } else {
                    out += tail[...close]
                }
                pending = String(tail[tail.index(after: close)...])
                continue
            }
            // No closing bracket yet: hold back only if this could still become a tag.
            let probe = tail.dropFirst().uppercased()
            let couldBeTag = "POINT:".hasPrefix(probe.prefix(6)) || "CIRCLE:".hasPrefix(probe.prefix(7))
                || probe.hasPrefix("POINT:") || probe.hasPrefix("CIRCLE:")
            if couldBeTag && tail.count < 200 {
                pending = tail
                break
            }
            out += "["
            pending = String(tail.dropFirst())
        }
        visible += out
        return out
    }

    /// Ends the stream: any held-back partial tag is released as plain text.
    @discardableResult
    func finish() -> String {
        let rest = pending
        pending = ""
        visible += rest
        return rest
    }

    /// Strips every complete tag from a finished text (non-streaming use).
    static func strip(_ text: String) -> (text: String, tags: [PointTag]) {
        let s = PointTagStream()
        s.feed(text)
        s.finish()
        let cleaned = s.visible.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned, s.tags)
    }
}

/// Shows pointing tags on screen with the overlay's cursor buddy (`Overlay.point(at:label:display:hold:)`
/// flies the ghost cursor there on an arc and shows the label; `Overlay.circle(rect:label:hold:)`
/// rings an area). The handlers can be swapped (tests, other UIs).
@MainActor
enum Pointing {
    /// (global Quartz point, label, display id, seconds to hold).
    static var pointHandler: (CGPoint, String, CGDirectDisplayID?, TimeInterval) -> Void = { p, label, display, hold in
        AvatarGuide.visit(p)
        Overlay.shared.point(at: p, label: label.isEmpty ? nil : label, display: display, hold: hold)
    }
    /// (global Quartz rect, label, seconds to hold).
    static var circleHandler: (CGRect, String, TimeInterval) -> Void = { r, label, hold in
        AvatarGuide.visit(CGPoint(x: r.minX, y: r.minY))
        Overlay.shared.circle(rect: r, label: label.isEmpty ? nil : label, hold: hold)
    }
    /// Removes whatever is being pointed at.
    static var clearHandler: () -> Void = {
        Overlay.shared.clearPointing()
        Overlay.shared.hideGhost()
    }
    /// Self-test hook: every tag shown (global coordinates), newest last.
    static var shownForTesting: [(CGPoint, String)] = []

    /// Shows one tag. `toGlobal` maps screenshot pixels to global points (the driver's mapping).
    /// Returns the global rect the user should click to follow it (walkthroughs), or nil.
    @discardableResult
    static func show(_ tag: PointTag, toGlobal: (CGPoint) -> CGPoint?, display: CGDirectDisplayID?, hold: TimeInterval = 4) -> CGRect? {
        switch tag.kind {
        case .none:
            return nil
        case .point(let p):
            guard let g = toGlobal(p) else { return nil }
            shownForTesting.append((g, tag.label))
            pointHandler(g, tag.label, display, hold)
        case .circle(let r):
            guard let a = toGlobal(r.origin), let b = toGlobal(CGPoint(x: r.maxX, y: r.maxY)) else { return nil }
            let gr = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            shownForTesting.append((CGPoint(x: gr.midX, y: gr.midY), tag.label))
            circleHandler(gr, tag.label, hold)
        }
        guard let t = tag.targetRect, let a = toGlobal(t.origin) ?? toGlobal(tag.anchor ?? .zero),
              let b = toGlobal(CGPoint(x: t.maxX, y: t.maxY)) ?? toGlobal(tag.anchor ?? .zero) else { return nil }
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: max(1, abs(b.x - a.x)), height: max(1, abs(b.y - a.y)))
    }
}
