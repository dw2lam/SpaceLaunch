import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Set-of-marks: draws each listed element's AX id as a small numbered tag on a COPY of a
/// screenshot, so the model can match what an icon looks like to the id it can `ax_press`.
/// Tag "14" means element e14. All rects are in screenshot pixels (top-left origin).
enum Marks {
    struct Mark {
        let id: String      // "e14"
        let rect: CGRect    // element frame in screenshot pixels
    }

    static let maxMarks = 60
    static let fontSize: CGFloat = 11
    static let tagHeight: CGFloat = 14

    /// Tag background colours, cycled so neighbouring tags are easy to tell apart.
    static let palette: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
        (0.92, 0.10, 0.36), (0.05, 0.42, 0.95), (0.00, 0.58, 0.32), (0.62, 0.20, 0.85),
    ]

    static func label(_ id: String) -> String { id.hasPrefix("e") ? String(id.dropFirst()) : id }

    /// Width of the tag for `id` (text width + padding).
    static func tagWidth(_ id: String) -> CGFloat {
        let line = ctLine(label(id))
        return ceil(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))) + 6
    }

    /// Where the tag for a mark goes (screenshot pixels, top-left origin): just above the element's
    /// top-left corner so it doesn't hide the icon; inside the top edge when there's no room above.
    static func tagRect(for m: Mark, imageSize: CGSize) -> CGRect {
        let w = tagWidth(m.id)
        var x = m.rect.minX
        var y = m.rect.minY - tagHeight
        if y < 0 { y = m.rect.minY }
        x = min(max(0, x), max(0, imageSize.width - w))
        y = min(max(0, y), max(0, imageSize.height - tagHeight))
        return CGRect(x: x, y: y, width: w, height: tagHeight)
    }

    static func decode(_ jpeg: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Returns a JPEG of `jpeg` with the marks drawn on it.
    static func draw(on jpeg: Data, marks: [Mark]) throws -> Data {
        guard let base = decode(jpeg) else { throw ToolError("Couldn't decode the screenshot for marking.") }
        return try ComputerDriver.jpeg(try draw(on: base, marks: marks))
    }

    static func draw(on base: CGImage, marks: [Mark]) throws -> CGImage {
        let w = base.width, h = base.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw ToolError("Couldn't create a drawing context for marks.") }
        let H = CGFloat(h)
        let size = CGSize(width: w, height: h)
        ctx.draw(base, in: CGRect(origin: .zero, size: size))
        // Flip a top-left rect into CG's bottom-left space.
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: H - r.maxY, width: r.width, height: r.height) }

        for (i, m) in marks.prefix(maxMarks).enumerated() {
            let c = palette[i % palette.count]
            let color = CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
            // Element outline.
            let r = m.rect.intersection(CGRect(origin: .zero, size: size))
            if !r.isNull && r.width > 1 && r.height > 1 {
                ctx.setStrokeColor(color.copy(alpha: 0.85) ?? color)
                ctx.setLineWidth(1.5)
                ctx.stroke(flip(r).insetBy(dx: 0.75, dy: 0.75))
            }
            // Tag.
            let t = tagRect(for: m, imageSize: size)
            let path = CGPath(roundedRect: flip(t), cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(color)
            ctx.fillPath()
            let line = ctLine(label(m.id))
            var descent: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, nil, &descent, nil)
            let ft = flip(t)
            ctx.textPosition = CGPoint(x: ft.minX + 3, y: ft.minY + descent + 1.5)
            CTLineDraw(line, ctx)
        }
        guard let out = ctx.makeImage() else { throw ToolError("Couldn't render the marked screenshot.") }
        return out
    }

    private static let font: CTFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
        ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)

    private static func ctLine(_ s: String) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
    }
}
