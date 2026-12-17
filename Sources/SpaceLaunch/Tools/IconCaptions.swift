import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Names icon-only controls that have no accessibility label at all (custom-drawn Electron /
/// SwiftUI icons). Icons are cropped from a window capture, looked up in a per-app cache by a
/// perceptual hash (or the element's AXIdentifier), and the misses are named in ONE batched
/// Haiku call. Captions persist in ~/Library/Application Support/SpaceLaunch/icons.json, so each
/// app costs about one tiny call, ever.
final class IconCaptions: @unchecked Sendable {
    static let shared = IconCaptions(cacheURL: AppPaths.support.appendingPathComponent("icons.json"))

    static let model = "claude-haiku-5-5"
    static let maxPerCall = 24

    struct Item {
        let id: String           // element id (e14), only used to key the result
        let image: CGImage       // the cropped icon
        let identifier: String?  // usable AXIdentifier, if any
    }

    let cacheURL: URL
    private let lock = NSLock()
    private var cache: [String: [String: String]] = [:]   // bundle id → key → caption
    private var loaded = false
    private var failedUntil: [String: Date] = [:]          // bundle → don't call the API before
    /// Number of API calls made (for tests and logs).
    private(set) var apiCalls = 0
    /// The model's last raw reply (for logs and tests).
    private(set) var lastReply = ""

    init(cacheURL: URL) { self.cacheURL = cacheURL }

    // MARK: cache

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let d = try? Data(contentsOf: cacheURL),
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: [String: String]] {
            cache = obj
        }
    }

    private func save() {
        let snapshot = lock.withLock { cache }
        guard let d = try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys, .prettyPrinted]) else { return }
        try? d.write(to: cacheURL, options: .atomic)
    }

    func cached(bundle: String, key: String) -> String? {
        lock.withLock {
            loadIfNeeded()
            return cache[bundle]?[key]
        }
    }

    func store(bundle: String, _ entries: [String: String]) {
        guard !entries.isEmpty else { return }
        lock.withLock {
            loadIfNeeded()
            var b = cache[bundle] ?? [:]
            for (k, v) in entries { b[k] = v }
            // Keep each app's table bounded.
            if b.count > 600 { b = Dictionary(uniqueKeysWithValues: b.sorted { $0.key < $1.key }.suffix(500)) }
            cache[bundle] = b
        }
        save()
    }

    static func identifierKey(_ identifier: String) -> String { "id:" + identifier }
    static func pixelKey(_ image: CGImage) -> String { "px:" + String(format: "%016llx", dHash(image)) }

    // MARK: captioning

    /// Captions for `items` (element id → caption). Cache hits are free; misses go to Haiku in one
    /// call when `allowNetwork` is true. An empty caption means "asked, but the model couldn't
    /// tell" (cached too, so it isn't asked again). Items missing from the result weren't
    /// resolved (no network, API error). Never throws.
    func captions(bundle: String, appName: String, items: [Item], allowNetwork: Bool = true) async -> [String: String] {
        var result: [String: String] = [:]
        var misses: [(item: Item, px: String)] = []
        var seenPx: [String: [String]] = [:]   // identical icons share one caption request
        for it in items {
            if let ident = it.identifier, let c = cached(bundle: bundle, key: Self.identifierKey(ident)), !c.isEmpty { result[it.id] = c; continue }
            let px = Self.pixelKey(it.image)
            if let c = cached(bundle: bundle, key: px) { result[it.id] = c; continue }
            if seenPx[px] != nil { seenPx[px]!.append(it.id); continue }
            seenPx[px] = [it.id]
            misses.append((it, px))
        }
        guard allowNetwork, !misses.isEmpty else { return result }
        let blocked = lock.withLock { failedUntil[bundle].map { $0 > Date() } ?? false }
        if blocked { return result }

        let batch = Array(misses.prefix(Self.maxPerCall))
        do {
            let names = try await askHaiku(appName: appName, images: batch.map(\.item.image))
            var newEntries: [String: String] = [:]
            for (i, m) in batch.enumerated() {
                let name = i < names.count ? (names[i] ?? "") : ""
                newEntries[m.px] = name
                if name.isEmpty { for id in seenPx[m.px] ?? [m.item.id] { result[id] = "" }; continue }
                if let ident = m.item.identifier { newEntries[Self.identifierKey(ident)] = name }
                for id in seenPx[m.px] ?? [m.item.id] { result[id] = name }
            }
            store(bundle: bundle, newEntries)
            LaunchLog.shared.event("icon_captions", ["app": bundle, "asked": batch.count, "named": newEntries.values.filter { !$0.isEmpty }.count])
        } catch {
            lock.withLock { failedUntil[bundle] = Date().addingTimeInterval(300) }
            LaunchLog.shared.event("icon_captions.error", ["app": bundle, "error": "\(error)".prefix(300).description])
        }
        return result
    }

    /// One Haiku call: "Icon N:" + image for each, answer `N: name` lines. Returns one name (or nil) per image.
    private func askHaiku(appName: String, images: [CGImage]) async throws -> [String?] {
        var content: [JSON] = []
        for (i, img) in images.enumerated() {
            guard let png = Self.png(Self.padded(Self.autoContrast(img))) else { continue }
            content.append(["type": "text", "text": "Icon \(i + 1):"])
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": png.base64EncodedString()] as JSON])
        }
        content.append(["type": "text", "text": """
            These are toolbar/button icons cropped from the macOS app "\(appName)". For each icon, give the action or meaning \
            a user would hover-label it with, in at most 3 words (e.g. "New note", "Share", "Toggle sidebar", "Play"). \
            Reply with exactly one line per icon, formatted `N: name`, nothing else. Use `N: ?` if you can't tell.
            """])
        let body: JSON = [
            "model": Self.model,
            // Haiku 5.5 thinks adaptively by default and thinking counts toward max_tokens: low effort,
            // with room to spare, or the reply can stop after a thinking block with no text.
            "max_tokens": 1200,
            "output_config": ["effort": "low"] as JSON,
            "messages": [["role": "user", "content": content] as JSON],
        ]
        lock.withLock { apiCalls += 1 }
        let resp = try await ClaudeClient().stream(body: body, betas: [], handlers: ClaudeClient.Handlers())
        let text = resp.content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        lock.withLock { lastReply = text.isEmpty ? "(no text; stop_reason \(resp.stopReason ?? "?"))" : text }
        return Self.parseNames(text, count: images.count)
    }

    /// Parses `N: name` lines. Names are trimmed to 3 words; "?" or empty → nil.
    static func parseNames(_ text: String, count: Int) -> [String?] {
        var out = [String?](repeating: nil, count: count)
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "-*` "))
            guard let colon = line.firstIndex(of: ":") else { continue }
            let numPart = line[..<colon].lowercased().replacingOccurrences(of: "icon", with: "").trimmingCharacters(in: .whitespaces)
            guard let n = Int(numPart), n >= 1, n <= count else { continue }
            var name = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'`.*"))
            let words = name.split(separator: " ")
            if words.count > 3 { name = words.prefix(3).joined(separator: " ") }
            if name.isEmpty || name == "?" || name.lowercased() == "unknown" { continue }
            out[n - 1] = String(name.prefix(40))
        }
        return out
    }

    // MARK: image helpers

    /// Difference hash: 9×8 grayscale, one bit per horizontal neighbour comparison.
    static func dHash(_ image: CGImage) -> UInt64 {
        let w = 9, h = 8
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return 0 }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var hash: UInt64 = 0
        for y in 0..<h {
            for x in 0..<(w - 1) {
                hash <<= 1
                if px[y * w + x] > px[y * w + x + 1] { hash |= 1 }
            }
        }
        return hash
    }

    /// Stretches the crop's brightness range to full contrast (dark-mode icons are often black on
    /// dark grey, which the model can't make out).
    static func autoContrast(_ image: CGImage) -> CGImage {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var lo = 255, hi = 0
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let l = (Int(px[i]) * 3 + Int(px[i + 1]) * 6 + Int(px[i + 2])) / 10
            lo = min(lo, l); hi = max(hi, l)
        }
        let range = hi - lo
        guard range > 4, range < 200 else { return image } // already contrasty, or flat
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            for c in 0..<3 { px[i + c] = UInt8(max(0, min(255, (Int(px[i + c]) - lo) * 255 / range))) }
        }
        return ctx.makeImage() ?? image
    }

    /// Puts small icons on a neutral canvas at least 64 px tall so the model can see them.
    static func padded(_ image: CGImage) -> CGImage {
        let minSide: CGFloat = 64
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let k = max(1, minSide / max(1, min(w, h)))
        let W = Int((w * k).rounded()) + 8, H = Int((h * k).rounded()) + 8
        guard k > 1 || image.width < 8,
              let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        ctx.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 4, y: 4, width: CGFloat(W - 8), height: CGFloat(H - 8)))
        return ctx.makeImage() ?? image
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
