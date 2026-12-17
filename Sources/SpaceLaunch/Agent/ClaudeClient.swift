import Foundation

/// Minimal streaming client for the Claude Messages API (raw HTTPS + SSE; there is no
/// official Swift SDK). Content blocks are accumulated as loose JSON so every field the API
/// returns (thinking signatures, fallback blocks, toolset_name, …) is passed back unchanged.
final class ClaudeClient {
    struct Usage {
        var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
        /// Part of `cacheWrite` written with the 1-hour TTL (billed at 2x input, not 1.25x).
        var cacheWrite1h = 0
        /// Server-side web searches run in this response ($10 per 1,000).
        var webSearches = 0
        mutating func add(_ u: Usage) {
            input += u.input; output += u.output; cacheRead += u.cacheRead; cacheWrite += u.cacheWrite
            cacheWrite1h += u.cacheWrite1h; webSearches += u.webSearches
        }
    }

    struct Response {
        var content: [JSON]
        var stopReason: String?
        var stopDetails: JSON?
        var usage: Usage
        var model: String?
        /// The message id (`msg_…`): the next request's `diagnostics.previous_message_id`.
        var id: String? = nil
        /// Cache diagnostics from `message_start` (nil: nothing diverged / not requested).
        var diagnostics: JSON? = nil

        /// `diagnostics.cache_miss_reason.type`, e.g. "messages_changed"; nil when none.
        var cacheMissReason: String? { (diagnostics?["cache_miss_reason"] as? JSON)?.string("type") }
        var cacheMissedTokens: Int? { (diagnostics?["cache_miss_reason"] as? JSON)?.int("cache_missed_input_tokens") }
    }

    struct APIError: Error, CustomStringConvertible {
        let status: Int
        let body: String
        var description: String { "Claude API error \(status): \(body.prefix(400))" }
        var retryable: Bool { status == 429 || status == 529 || status >= 500 }
    }

    /// Streaming callbacks. All are invoked on the client's background task, in order.
    struct Handlers {
        var onText: (String) -> Void = { _ in }
        var onThinking: (String) -> Void = { _ in }
        /// A complete `tool_use` block (input parsed), delivered the moment its JSON closes,
        /// before the response ends: the agent loop starts running it right away.
        var onToolUse: (JSON) -> Void = { _ in }
    }

    /// One client (and one URLSession, so one pool of warm HTTP/2 connections) for the whole app:
    /// the router, the agent loop, pointing and walkthroughs all reuse the same warm connection.
    static let shared = ClaudeClient()

    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let sharedSession: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 120
        c.timeoutIntervalForResource = 600
        c.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: c)
    }()
    private var session: URLSession { Self.sharedSession }

    // MARK: credentials

    enum Credential { case apiKey(String), bearer(String) }

    private var cachedBearer: (token: String, at: Date)?

    /// ANTHROPIC_API_KEY → Keychain → `ant auth login` profile (short-lived access token).
    func credential() throws -> Credential {
        if let k = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !k.isEmpty { return .apiKey(k) }
        if let k = Keychain.apiKey() { return .apiKey(k) }
        if let c = cachedBearer, Date().timeIntervalSince(c.at) < 240 { return .bearer(c.token) }
        if let t = Self.antAccessToken() {
            cachedBearer = (t, Date())
            return .bearer(t)
        }
        throw ToolError("No Anthropic credentials. Choose “Sign in with Claude…” in SpaceLaunch's menu.")
    }

    private static func antAccessToken() -> String? {
        let candidates = ["/opt/homebrew/bin/ant", "/usr/local/bin/ant", NSHomeDirectory() + "/go/bin/ant"]
        guard let ant = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ant)
        p.arguments = ["auth", "print-credentials", "--access-token"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// Makes a free call (list models) to confirm the credential works. Returns nil on success,
    /// else a short reason.
    func verify(apiKey: String? = nil) async -> String? {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!)
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        do {
            let cred: Credential = try apiKey.map { .apiKey($0) } ?? credential()
            switch cred {
            case .apiKey(let k): req.setValue(k, forHTTPHeaderField: "x-api-key")
            case .bearer(let t): req.setValue("Bearer \(t)", forHTTPHeaderField: "authorization")
            }
            let (_, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200: return nil
            case 401, 403: return "That key or sign-in was rejected."
            default: return "Anthropic returned \(status). Try again in a moment."
            }
        } catch let e as ToolError {
            return e.message
        } catch {
            return "Couldn't reach Anthropic: \(error.localizedDescription)"
        }
    }

    // MARK: request

    /// Sends one streaming Messages request. `betas` go in the anthropic-beta header.
    func stream(body: JSON, betas: [String], handlers: Handlers) async throws -> Response {
        var attempt = 0
        while true {
            do {
                return try await streamOnce(body: body, betas: betas, handlers: handlers)
            } catch let e as APIError where e.retryable && attempt < 3 {
                attempt += 1
                LaunchLog.shared.event("api.retry", ["status": e.status, "attempt": attempt])
                try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt)) * 0.5 * 1e9))
            }
        }
    }

    private func streamOnce(body: JSON, betas: [String], handlers: Handlers) async throws -> Response {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if !betas.isEmpty { req.setValue(betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta") }
        switch try credential() {
        case .apiKey(let k): req.setValue(k, forHTTPHeaderField: "x-api-key")
        case .bearer(let t): req.setValue("Bearer \(t)", forHTTPHeaderField: "authorization")
        }
        var b = body
        b["stream"] = true
        req.httpBody = try JSONSerialization.data(withJSONObject: b, options: [.sortedKeys])

        let (bytes, resp) = try await session.bytes(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status != 200 {
            var text = ""
            for try await line in bytes.lines { text += line; if text.count > 4000 { break } }
            throw APIError(status: status, body: text)
        }

        var blocks: [Int: JSON] = [:]
        var partialJSON: [Int: String] = [:]
        var result = Response(content: [], stopReason: nil, stopDetails: nil, usage: Usage(), model: nil)

        func readUsage(_ u: JSON?) -> Usage { Self.readUsage(u) }

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let ev = (try? JSONSerialization.jsonObject(with: data)) as? JSON,
                  let type = ev.string("type") else { continue }

            switch type {
            case "message_start":
                let msg = ev["message"] as? JSON
                result.model = msg?.string("model")
                result.id = msg?.string("id")
                result.diagnostics = msg?["diagnostics"] as? JSON
                result.usage = readUsage(msg?["usage"] as? JSON)

            case "content_block_start":
                guard let i = ev.int("index"), var block = ev["content_block"] as? JSON else { break }
                if block.string("type") == "tool_use" { block["input"] = [:] as JSON; partialJSON[i] = "" }
                if block.string("type") == "server_tool_use" { partialJSON[i] = "" }
                blocks[i] = block

            case "content_block_delta":
                guard let i = ev.int("index"), let delta = ev["delta"] as? JSON, var block = blocks[i] else { break }
                switch delta.string("type") {
                case "text_delta":
                    let t = delta.string("text") ?? ""
                    block["text"] = (block.string("text") ?? "") + t
                    handlers.onText(t)
                case "thinking_delta":
                    let t = delta.string("thinking") ?? ""
                    block["thinking"] = (block.string("thinking") ?? "") + t
                    handlers.onThinking(t)
                case "signature_delta":
                    block["signature"] = (block.string("signature") ?? "") + (delta.string("signature") ?? "")
                case "input_json_delta":
                    partialJSON[i, default: ""] += delta.string("partial_json") ?? ""
                case "citations_delta":
                    if let c = delta["citation"] {
                        var arr = block["citations"] as? [Any] ?? []
                        arr.append(c)
                        block["citations"] = arr
                    }
                default:
                    break
                }
                blocks[i] = block

            case "content_block_stop":
                guard let i = ev.int("index"), var block = blocks[i] else { break }
                if block.string("type") == "server_tool_use" {
                    // Server tools (web search) run on Anthropic's side: keep the block exactly
                    // (with its input) so it can be sent back; never dispatch it locally.
                    if let raw = partialJSON[i], !raw.isEmpty, let d = raw.data(using: .utf8),
                       let obj = (try? JSONSerialization.jsonObject(with: d)) as? JSON {
                        block["input"] = obj
                    } else if block["input"] == nil {
                        block["input"] = [:] as JSON
                    }
                    blocks[i] = block
                }
                if block.string("type") == "tool_use" {
                    let raw = partialJSON[i] ?? ""
                    if raw.isEmpty {
                        block["input"] = [:] as JSON
                    } else if let d = raw.data(using: .utf8), let obj = (try? JSONSerialization.jsonObject(with: d)) as? JSON {
                        block["input"] = obj
                    } else {
                        block["input"] = [:] as JSON
                        block["_invalid_json"] = raw
                    }
                    blocks[i] = block
                    var forHandler = block
                    forHandler.removeValue(forKey: "_invalid_json")
                    if block["_invalid_json"] == nil { handlers.onToolUse(forHandler) } else { handlers.onToolUse(block) }
                }

            case "message_delta":
                if let d = ev["delta"] as? JSON {
                    if let s = d.string("stop_reason") { result.stopReason = s }
                    if let sd = d["stop_details"] as? JSON { result.stopDetails = sd }
                }
                if let u = ev["usage"] as? JSON {
                    // message_delta usage is cumulative for output; input fields may repeat.
                    let mu = readUsage(u)
                    result.usage.output = mu.output
                    if mu.input > 0 { result.usage.input = mu.input }
                    if mu.cacheRead > 0 { result.usage.cacheRead = mu.cacheRead }
                    if mu.cacheWrite > 0 { result.usage.cacheWrite = mu.cacheWrite }
                    if mu.cacheWrite1h > 0 { result.usage.cacheWrite1h = mu.cacheWrite1h }
                    if mu.webSearches > 0 { result.usage.webSearches = mu.webSearches }
                }

            case "error":
                let err = ev["error"] as? JSON
                let msg = err?.string("message") ?? "stream error"
                let etype = err?.string("type") ?? ""
                throw APIError(status: etype == "overloaded_error" ? 529 : 500, body: msg)

            default:
                break
            }
        }

        result.content = blocks.keys.sorted().compactMap { i in
            var b = blocks[i]!
            b.removeValue(forKey: "_invalid_json")
            return b
        }
        return result
    }
    static func readUsage(_ u: JSON?) -> Usage {
        guard let u else { return Usage() }
        let creation = u["cache_creation"] as? JSON
        let server = u["server_tool_use"] as? JSON
        return Usage(input: u.int("input_tokens") ?? 0, output: u.int("output_tokens") ?? 0,
                     cacheRead: u.int("cache_read_input_tokens") ?? 0,
                     cacheWrite: u.int("cache_creation_input_tokens") ?? 0,
                     cacheWrite1h: creation?.int("ephemeral_1h_input_tokens") ?? 0,
                     webSearches: server?.int("web_search_requests") ?? 0)
    }

    // MARK: non-streaming

    /// One non-streaming Messages request (router fallback, note distilling, cache pre-warming).
    /// Returns the response JSON. Throws `APIError` on a non-200 status.
    func send(body: JSON, betas: [String], timeout: TimeInterval = 30) async throws -> JSON {
        var req = URLRequest(url: endpoint, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if !betas.isEmpty { req.setValue(betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta") }
        switch try credential() {
        case .apiKey(let k): req.setValue(k, forHTTPHeaderField: "x-api-key")
        case .bearer(let t): req.setValue("Bearer \(t)", forHTTPHeaderField: "authorization")
        }
        var b = body
        b.removeValue(forKey: "stream")
        req.httpBody = try JSONSerialization.data(withJSONObject: b, options: [.sortedKeys])
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw APIError(status: status, body: String(decoding: data.prefix(4000), as: UTF8.self)) }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? JSON else {
            throw APIError(status: 500, body: "Unreadable response")
        }
        return obj
    }

    /// Text of a non-streaming response's text blocks.
    static func text(of message: JSON) -> String {
        ((message["content"] as? [JSON]) ?? []).filter { $0.string("type") == "text" }
            .compactMap { $0.string("text") }.joined(separator: "\n")
    }

    // MARK: keeping the connection warm (S3)

    private let warmLock = NSLock()
    private var warmUntil: Date = .distantPast
    private var warmTask: Task<Void, Never>?
    private var lastPing: Date = .distantPast
    /// Number of keep-warm pings sent (self-test / diagnostics).
    private(set) var pings = 0

    /// Keep the HTTPS connection to the API open for the next `seconds`: one cheap request now
    /// (GET /v1/models) and another every ~60 s until the deadline. Calling it again extends the
    /// deadline. A request that starts on an already-open connection skips DNS + TCP + TLS
    /// (~100–300 ms).
    func keepWarm(for seconds: TimeInterval = 600) {
        let start: Bool = warmLock.withLock {
            warmUntil = max(warmUntil, Date().addingTimeInterval(seconds))
            return warmTask == nil
        }
        if Date().timeIntervalSince(warmLock.withLock({ lastPing })) > 20 { Task.detached { [weak self] in await self?.ping() } }
        guard start else { return }
        let t = Task.detached(priority: .utility) { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard let self else { return }
                let alive = self.warmLock.withLock { Date() < self.warmUntil }
                if !alive { self.warmLock.withLock { self.warmTask = nil }; return }
                await self.ping()
            }
        }
        warmLock.withLock { warmTask = t }
    }

    /// Cheap authenticated request that (re)opens the pooled connection.
    func ping() async {
        warmLock.withLock { lastPing = Date(); pings += 1 }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!, timeoutInterval: 10)
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        guard let cred = try? credential() else { return }
        switch cred {
        case .apiKey(let k): req.setValue(k, forHTTPHeaderField: "x-api-key")
        case .bearer(let t): req.setValue("Bearer \(t)", forHTTPHeaderField: "authorization")
        }
        _ = try? await session.data(for: req)
    }

    /// Writes the prompt cache for a request's tools + system prefix without generating anything
    /// (`max_tokens: 0`, non-streaming). `body` must carry the same tools, system, thinking and
    /// effort as real traffic. Returns the usage (cache write / read) or nil on failure.
    func warmCache(body: JSON, betas: [String]) async -> Usage? {
        var b = body
        b["max_tokens"] = 0
        b.removeValue(forKey: "cache_control")   // top-level auto would key the cache to the placeholder
        b.removeValue(forKey: "diagnostics")
        b["messages"] = [["role": "user", "content": "warmup"]] as [JSON]
        guard let r = try? await send(body: b, betas: betas, timeout: 20) else { return nil }
        return Self.readUsage(r["usage"] as? JSON)
    }
}
