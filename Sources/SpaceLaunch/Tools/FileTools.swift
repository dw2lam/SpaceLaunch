import AppKit
import ApplicationServices
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Files: read_file (PDF / image / text / rich documents), finder_selection, trash_file (undoable).
final class FileTools: ToolProvider {
    init() {}

    let toolDefinitions: [JSON] = [
        customTool(
            name: "read_file",
            description: "Read a file from disk so you can see it: images come back as an image; PDFs as their text plus page images; text, code, RTF/Word/HTML as text. `~` is allowed. Use with finder_selection for \"what's this file\" / \"summarize the PDF I selected\".",
            properties: [
                "path": ["type": "string", "description": "Absolute path or ~/…"] as JSON,
                "pages": ["type": "string", "description": "PDF page range to render, e.g. \"1-3\" (default the first 2 pages; the text covers up to 40 pages)."] as JSON,
            ],
            required: ["path"]),
        customTool(
            name: "finder_selection",
            description: "The files and folders selected in Finder's front window (full paths), plus that window's folder. No clicks.",
            properties: [:],
            required: []),
        customTool(
            name: "trash_file",
            description: "Move a file or folder to the Trash (recoverable; undo_last puts it back). Use instead of shell rm.",
            properties: ["path": ["type": "string"] as JSON],
            required: ["path"]),
    ]

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && ["read_file", "finder_selection", "trash_file"].contains(name)
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        switch name {
        case "read_file":
            guard let p = input.string("path"), !p.isEmpty else { throw ToolError("Missing `path`.") }
            let pages = input.string("pages")
            let r = try await Task.detached { try FileTools.read(path: p, pages: pages) }.value
            return r.output
        case "finder_selection":
            return try await finderSelection()
        case "trash_file":
            guard let p = input.string("path"), !p.isEmpty else { throw ToolError("Missing `path`.") }
            return .ok(try FileTools.trash(path: p))
        default:
            throw ToolError("Unknown tool \(name)")
        }
    }

    // MARK: read_file

    struct ReadResult {
        var kind: String          // "image", "pdf", "text", "document"
        var text: String?
        var jpeg: Data?
        /// The raw PDF, for sending as a `document` block once ToolOutput supports it.
        var pdfData: Data?
        var output: ToolOutput {
            var o = ToolOutput(text: text, imageJPEG: jpeg)
            if let pdfData, pdfData.count < 10_000_000 { o.documentPDF = pdfData; o.imageJPEG = nil }
            return o
        }
    }

    static func expand(_ p: String) -> URL {
        URL(fileURLWithPath: (p.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath).standardizedFileURL
    }

    static func read(path: String, pages: String? = nil) throws -> ReadResult {
        let url = expand(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { throw ToolError("No file at \(url.path).") }
        if isDir.boolValue {
            let items = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            return ReadResult(kind: "folder", text: "\(url.path) is a folder with \(items.count) items: "
                              + items.sorted().prefix(200).joined(separator: ", "))
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let type = UTType(filenameExtension: url.pathExtension.lowercased())
        let header = "\(url.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)))"

        if type?.conforms(to: .pdf) == true {
            guard size < 60_000_000, let data = try? Data(contentsOf: url), let doc = PDFDocument(data: data) else {
                throw ToolError("Couldn't open the PDF \(url.lastPathComponent).")
            }
            if doc.isLocked { throw ToolError("\(url.lastPathComponent) is password-protected.") }
            let n = doc.pageCount
            var text = ""
            for i in 0..<min(n, 40) {
                if let s = doc.page(at: i)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    text += "\n--- page \(i + 1) ---\n" + s
                }
                if text.count > 60_000 { text += "\n…[text truncated]"; break }
            }
            let range = pageRange(pages, count: n)
            let img = renderPages(doc, range)
            let note = "\(header): PDF, \(n) page\(n == 1 ? "" : "s")"
                + (img != nil ? "; image shows page\(range.count > 1 ? "s" : "") \(range.lowerBound + 1)–\(range.upperBound + 1)" : "")
                + (text.isEmpty ? ". No text layer (scanned?); read the image." : ".\n" + text)
            return ReadResult(kind: "pdf", text: note, jpeg: img, pdfData: data)
        }

        if type?.conforms(to: .image) == true {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let jpeg = downscaledJPEG(src, maxEdge: 1568) else { throw ToolError("Couldn't decode the image \(url.lastPathComponent).") }
            var dims = ""
            if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int { dims = ", \(w)x\(h) px" }
            return ReadResult(kind: "image", text: "\(header)\(dims).", jpeg: jpeg)
        }

        // Rich documents → plain text.
        let rich: Set<String> = ["rtf", "rtfd", "doc", "docx", "odt", "html", "htm", "webarchive"]
        if rich.contains(url.pathExtension.lowercased()),
           let a = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) {
            return ReadResult(kind: "document", text: "\(header):\n" + clip(a.string, 60_000))
        }

        // Text (anything that decodes as UTF-8 / Latin-1 without binary noise).
        guard size < 20_000_000, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw ToolError("\(url.lastPathComponent) is too large (\(header)).")
        }
        let sample = data.prefix(8192)
        if sample.contains(0) { throw ToolError("\(header) is a binary file (\(type?.localizedDescription ?? url.pathExtension)); it can't be read as text or an image.") }
        let s = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return ReadResult(kind: "text", text: "\(header):\n" + clip(s, 60_000))
    }

    static func pageRange(_ spec: String?, count: Int) -> ClosedRange<Int> {
        guard count > 0 else { return 0...0 }
        var lo = 0, hi = min(count, 2) - 1
        if let spec, !spec.isEmpty {
            let parts = spec.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if let a = parts.first { lo = max(0, min(count - 1, a - 1)); hi = lo }
            if parts.count > 1 { hi = max(lo, min(count - 1, parts[1] - 1)) }
        }
        hi = min(hi, lo + 3)   // at most 4 pages in one image
        return lo...hi
    }

    /// Renders pages stacked vertically into one JPEG (long edge ≤ 1568).
    static func renderPages(_ doc: PDFDocument, _ range: ClosedRange<Int>) -> Data? {
        let pages = range.compactMap { doc.page(at: $0) }
        guard !pages.isEmpty else { return nil }
        let boxes = pages.map { $0.bounds(for: .mediaBox) }
        let w = boxes.map(\.width).max() ?? 0, h = boxes.map(\.height).reduce(0, +)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1568 / max(w, h), 2.0)
        let W = Int(w * scale), H = Int(h * scale)
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        var y = CGFloat(H)
        for (p, b) in zip(pages, boxes) {
            y -= b.height * scale
            ctx.saveGState()
            ctx.translateBy(x: 0, y: y)
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -b.minX, y: -b.minY)
            p.draw(with: .mediaBox, to: ctx)
            ctx.restoreGState()
        }
        guard let img = ctx.makeImage() else { return nil }
        return jpeg(img)
    }

    static func downscaledJPEG(_ src: CGImageSource, maxEdge: Int) -> Data? {
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxEdge,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return jpeg(img)
    }

    static func jpeg(_ img: CGImage, quality: CGFloat = 0.8) -> Data? {
        let d = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? d as Data : nil
    }

    static func clip(_ s: String, _ n: Int) -> String {
        s.count <= n ? s : String(s.prefix(n)) + "\n…[\(s.count - n) more characters]"
    }

    // MARK: trash

    static func trash(path: String) throws -> String {
        let url = expand(path)
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError("No file at \(url.path).") }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        guard url.path != home, url.path != "/", url.pathComponents.count > 3 else { throw ToolError("Refused: won't trash \(url.path).") }
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        let trashed = (result as URL?) ?? url
        UndoLog.shared.record(kind: .trash, pid: ProcessInfo.processInfo.processIdentifier,
                              detail: "trashed \(url.lastPathComponent)", inverse: .restoreTrash(original: url, trashed: trashed))
        return "Moved \(url.path) to the Trash (undo_last restores it)."
    }

    // MARK: finder_selection

    private func finderSelection() async throws -> ToolOutput {
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            throw ToolError("Finder isn't running.")
        }
        let (paths, folder, how) = await Task.detached { FileTools.finderSelection(pid: finder.processIdentifier) }.value
        var lines: [String] = []
        if let folder { lines.append("Front Finder window: \(folder)") }
        lines.append(paths.isEmpty ? "Nothing is selected in Finder." : "Selected (\(paths.count)):\n" + paths.prefix(200).joined(separator: "\n"))
        lines.append("(read via \(how))")
        return .ok(lines.joined(separator: "\n"))
    }

    /// Selected paths via Accessibility (AXSelectedChildren / AXSelectedRows → AXURL), falling back to
    /// AppleScript only if Finder's Automation permission is already granted (never prompts).
    static func finderSelection(pid: pid_t) -> (paths: [String], folder: String?, how: String) {
        let (paths, folder) = finderSelectionAX(pid: pid)
        if !paths.isEmpty || folder != nil { return (paths, folder, "Accessibility") }
        if Automation.state("com.apple.finder") == .granted {
            let script = """
                tell application "Finder"
                  set out to ""
                  repeat with i in (get selection)
                    set out to out & POSIX path of (i as alias) & linefeed
                  end repeat
                  return out
                end tell
                """
            if let r = SysProcess.runSync("/usr/bin/osascript", ["-e", script], timeout: 3) {
                return (r.split(separator: "\n").map(String.init).filter { !$0.isEmpty }, nil, "AppleScript")
            }
        }
        return ([], nil, "Accessibility (no selection found)")
    }

    static func finderSelectionAX(pid: pid_t) -> ([String], String?) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.6)
        guard let w = Focus.mainWindow(app) else { return ([], nil) }
        var folder: String?
        if let doc = DesktopMap.attr(w, kAXDocumentAttribute) as? String, let u = URL(string: doc) { folder = u.path }
        var paths: [String] = []
        var queue: [(AXUIElement, Int)] = [(w, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 3000 {
            let (e, d) = queue.removeFirst()
            seen += 1
            for key in ["AXSelectedChildren", kAXSelectedRowsAttribute] {
                guard let sel = DesktopMap.attr(e, key) as? [AXUIElement], !sel.isEmpty else { continue }
                for item in sel {
                    if let u = url(of: item) { paths.append(u.path) }
                }
            }
            if !paths.isEmpty { break }
            if d < 14 { queue += DesktopMap.children(e).map { ($0, d + 1) } }
        }
        var unique: [String] = []
        for p in paths where !unique.contains(p) { unique.append(p) }
        return (unique, folder)
    }

    /// AXURL on the item or its descendants (list rows keep it on a cell).
    private static func url(of item: AXUIElement) -> URL? {
        var queue: [(AXUIElement, Int)] = [(item, 0)]
        while !queue.isEmpty {
            let (e, d) = queue.removeFirst()
            if let v = DesktopMap.attr(e, kAXURLAttribute) {
                if let u = v as? URL { return u }
                if let s = v as? String, let u = URL(string: s) { return u }
            }
            if d < 3 { queue += DesktopMap.children(e).map { ($0, d + 1) } }
        }
        return nil
    }
}
