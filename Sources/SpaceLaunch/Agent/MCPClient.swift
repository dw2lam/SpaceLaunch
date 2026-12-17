import AppKit
import Foundation

// MCP client (Model Context Protocol), dual-era:
//  - modern = revision 2026-07-28: stateless, every request carries `_meta`
//    (io.modelcontextprotocol/protocolVersion, clientInfo, clientCapabilities); `server/discover`;
//    Streamable HTTP mirrors metadata into MCP-Protocol-Version / Mcp-Method / Mcp-Name /
//    Mcp-Param-* headers; no sessions.
//  - legacy = 2025-11-25 and earlier: `initialize` handshake + `notifications/initialized`;
//    Streamable HTTP sessions via Mcp-Session-Id.
// Era detection follows the spec: stdio probes with `server/discover` (any non-modern error or a
// timeout → legacy); HTTP tries a modern request and inspects a 4xx body before falling back.
// Transports: stdio (newline-delimited JSON-RPC, no embedded newlines) and Streamable HTTP
// (JSON or request-scoped SSE replies). The deprecated 2024-11-05 HTTP+SSE transport isn't supported.

struct MCPServerConfig: Equatable {
    var name: String
    var command: String?
    var args: [String] = []
    var env: [String: String] = [:]
    var cwd: String?
    var url: String?
    var headers: [String: String] = [:]
    var disabled = false

    var isHTTP: Bool { url != nil }
}

enum MCPConfig {
    nonisolated(unsafe) static var fileURL = AppPaths.support.appendingPathComponent("mcp.json")

    /// Reads mcp.json. Accepts `{"servers": {...}}` or the Claude Desktop shape `{"mcpServers": {...}}`.
    /// Each server: `{"command": "npx", "args": [...], "env": {...}}` (stdio) or
    /// `{"url": "https://…/mcp", "headers": {"Authorization": "Bearer …"}}` (Streamable HTTP).
    static func load(from url: URL? = nil) -> [MCPServerConfig] {
        guard let d = try? Data(contentsOf: url ?? fileURL),
              let obj = (try? JSONSerialization.jsonObject(with: d)) as? JSON else { return [] }
        let servers = (obj["servers"] as? JSON) ?? (obj["mcpServers"] as? JSON) ?? [:]
        return servers.keys.sorted().compactMap { name in
            guard let s = servers[name] as? JSON else { return nil }
            var c = MCPServerConfig(name: name)
            c.command = s.string("command")
            c.args = s.stringArray("args") ?? []
            c.env = (s["env"] as? [String: String]) ?? [:]
            c.cwd = s.string("cwd")
            c.url = s.string("url")
            c.headers = (s["headers"] as? [String: String]) ?? [:]
            c.disabled = s.bool("disabled") ?? false
            guard c.command != nil || c.url != nil else { return nil }
            return c
        }
    }
}

struct MCPError: Error, CustomStringConvertible {
    let message: String
    var code: Int?
    var data: Any?
    init(_ message: String, code: Int? = nil, data: Any? = nil) { self.message = message; self.code = code; self.data = data }
    var description: String { code.map { "MCP error \($0): \(message)" } ?? message }
}

// MARK: - Transports

protocol MCPTransport: AnyObject {
    /// Sends a request and waits for its response message (the whole JSON-RPC object).
    func request(_ message: JSON, headers: [String: String], timeout: Double) async throws -> MCPReply
    /// Sends a notification (no response).
    func notify(_ message: JSON, headers: [String: String]) async throws
    func close()
}

/// A response plus transport details (HTTP status / session id), for era detection.
struct MCPReply {
    var message: JSON?
    var httpStatus: Int?
    var sessionID: String?
}

/// stdio: launches the server, newline-delimited JSON-RPC over stdin/stdout.
final class MCPStdioTransport: MCPTransport, @unchecked Sendable {
    private let process = Process()
    private let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
    private let lock = NSLock()
    private var pending: [String: CheckedContinuation<MCPReply, Error>] = [:]
    private var buffer = Data()
    private var stderrTail = ""
    private var exited = false
    private let writeQueue = DispatchQueue(label: "spacelaunch.mcp.stdio.write")

    var stderrText: String { lock.withLock { stderrTail } }
    var isAlive: Bool { lock.withLock { !exited } && process.isRunning }

    init(config: MCPServerConfig) throws {
        guard let command = config.command else { throw MCPError("No command.") }
        var env = ProcessInfo.processInfo.environment
        // GUI apps get a bare PATH; add the usual tool locations so `npx`, `uvx`, `node` resolve.
        let home = NSHomeDirectory()
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.bun/bin", "\(home)/.cargo/bin",
                     "/Library/Frameworks/Python.framework/Versions/Current/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let path = ((env["PATH"] ?? "").split(separator: ":").map(String.init) + extra)
        var seen = Set<String>()
        env["PATH"] = path.filter { seen.insert($0).inserted }.joined(separator: ":")
        for (k, v) in config.env { env[k] = v }

        if command.contains("/") {
            process.executableURL = URL(fileURLWithPath: (command as NSString).expandingTildeInPath)
            process.arguments = config.args
        } else if let found = Self.which(command, path: env["PATH"] ?? "") {
            process.executableURL = URL(fileURLWithPath: found)
            process.arguments = config.args
        } else {
            // Last resort: the user's login shell resolves it (nvm, asdf…).
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", "exec " + ([command] + config.args).map(Self.shellQuote).joined(separator: " ")]
        }
        process.environment = env
        if let cwd = config.cwd { process.currentDirectoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath) }
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        // Writing to a dead server must not SIGPIPE the whole app.
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.received(d)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            guard let self else { return }
            let s = String(decoding: d, as: UTF8.self)
            self.lock.withLock { self.stderrTail = String((self.stderrTail + s).suffix(2000)) }
        }
        process.terminationHandler = { [weak self] _ in self?.failAll(MCPError("The MCP server exited.")) }
        try process.run()
    }

    static func which(_ cmd: String, path: String) -> String? {
        for dir in path.split(separator: ":") {
            let p = "\(dir)/\(cmd)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private func received(_ d: Data) {
        var lines: [Data] = []
        lock.withLock {
            buffer.append(d)
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
            }
        }
        for line in lines where !line.isEmpty {
            guard let msg = (try? JSONSerialization.jsonObject(with: line)) as? JSON else { continue }
            handle(msg)
        }
    }

    private func handle(_ msg: JSON) {
        if let method = msg.string("method") {
            // A server request (legacy servers may ping, or ask for roots/sampling, which we don't offer).
            if let id = msg["id"] {
                let reply: JSON = method == "ping"
                    ? ["jsonrpc": "2.0", "id": id, "result": [:] as JSON]
                    : ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"] as JSON]
                write(reply)
            }
            return
        }
        guard let id = msg["id"].map(MCPConnection.idKey) else { return }
        let c = lock.withLock { pending.removeValue(forKey: id) }
        c?.resume(returning: MCPReply(message: msg))
    }

    private func failAll(_ e: Error) {
        let all: [CheckedContinuation<MCPReply, Error>] = lock.withLock {
            exited = true
            let v = Array(pending.values); pending = [:]; return v
        }
        for c in all { c.resume(throwing: e) }
    }

    private func write(_ msg: JSON) {
        guard let d = try? JSONSerialization.data(withJSONObject: msg, options: [.withoutEscapingSlashes]) else { return }
        let h = stdinPipe.fileHandleForWriting
        writeQueue.async { try? h.write(contentsOf: d + Data([0x0A])) }
    }

    func request(_ message: JSON, headers: [String: String], timeout: Double) async throws -> MCPReply {
        guard let idv = message["id"] else { throw MCPError("Request without id.") }
        let id = MCPConnection.idKey(idv)
        if lock.withLock({ exited }) { throw MCPError("The MCP server isn't running. \(stderrText.suffix(300))") }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<MCPReply, Error>) in
            lock.withLock { pending[id] = c }
            write(message)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                if let c = self.lock.withLock({ self.pending.removeValue(forKey: id) }) {
                    c.resume(throwing: MCPError("Timed out after \(Int(timeout)) s waiting for \(message.string("method") ?? "reply").", code: nil))
                    // Tell the server to stop working on it.
                    self.write(["jsonrpc": "2.0", "method": "notifications/cancelled",
                                "params": ["requestId": idv, "reason": "timeout"] as JSON])
                }
            }
        }
    }

    func notify(_ message: JSON, headers: [String: String]) async throws { write(message) }

    func close() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()   // graceful: servers exit on EOF
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
            if p.isRunning { p.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        }
        failAll(MCPError("Closed."))
    }
}

/// Streamable HTTP: one POST per message; reply is JSON or a request-scoped SSE stream.
final class MCPHTTPTransport: MCPTransport, @unchecked Sendable {
    let url: URL
    let baseHeaders: [String: String]
    var sessionID: String?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 120
        c.httpCookieAcceptPolicy = .never
        return URLSession(configuration: c)
    }()

    init(config: MCPServerConfig) throws {
        guard let s = config.url, let u = URL(string: s), ["http", "https"].contains(u.scheme ?? "") else {
            throw MCPError("Bad MCP server URL.")
        }
        url = u
        baseHeaders = config.headers
    }

    private func makeRequest(_ body: JSON, headers: [String: String], timeout: Double) throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (k, v) in baseHeaders { req.setValue(v, forHTTPHeaderField: k) }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let sessionID { req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
        return req
    }

    func request(_ message: JSON, headers: [String: String], timeout: Double) async throws -> MCPReply {
        let req = try makeRequest(message, headers: headers, timeout: timeout)
        let (bytes, resp) = try await session.bytes(for: req)
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let sid = http?.value(forHTTPHeaderField: "Mcp-Session-Id")
        let ctype = (http?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let wantID = message["id"].map(MCPConnection.idKey)
        if ctype.contains("text/event-stream") {
            var data = ""
            for try await line in bytes.lines {
                if line.hasPrefix("data:") {
                    data += (data.isEmpty ? "" : "\n") + line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    // URLSession's `lines` drops blank lines, so try each complete JSON as it arrives.
                    if let obj = (try? JSONSerialization.jsonObject(with: Data(data.utf8))) as? JSON {
                        data = ""
                        if obj["method"] == nil, obj["id"].map(MCPConnection.idKey) == wantID {
                            return MCPReply(message: obj, httpStatus: status, sessionID: sid)
                        }
                    }
                } else if line.isEmpty || line.hasPrefix(":") || line.hasPrefix("event:") || line.hasPrefix("id:") || line.hasPrefix("retry:") {
                    continue
                }
            }
            return MCPReply(message: nil, httpStatus: status, sessionID: sid)
        }
        var raw = Data()
        for try await b in bytes { raw.append(b); if raw.count > 16_000_000 { break } }
        let obj = (try? JSONSerialization.jsonObject(with: raw)) as? JSON
        return MCPReply(message: obj, httpStatus: status, sessionID: sid)
    }

    func notify(_ message: JSON, headers: [String: String]) async throws {
        let req = try makeRequest(message, headers: headers, timeout: 30)
        _ = try await session.data(for: req)
    }

    func close() {
        // Legacy sessions are ended with DELETE (best effort).
        if let sid = sessionID {
            var req = URLRequest(url: url)
            req.httpMethod = "DELETE"
            req.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
            for (k, v) in baseHeaders { req.setValue(v, forHTTPHeaderField: k) }
            session.dataTask(with: req).resume()
        }
        session.finishTasksAndInvalidate()
    }
}

// MARK: - Connection

final class MCPConnection: @unchecked Sendable {
    static let modernVersion = "2026-07-28"
    static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    /// Recognized modern error codes (HeaderMismatch, MissingRequiredClientCapability, UnsupportedProtocolVersion).
    static let modernErrorCodes: Set<Int> = [-32020, -32021, -32022]
    static let clientInfo: JSON = ["name": "SpaceLaunch", "version": "1.0"]

    enum Era: Equatable { case modern(String), legacy(String) }

    let config: MCPServerConfig
    private(set) var era: Era?
    private(set) var instructions: String?
    private(set) var serverName: String?
    private var transport: MCPTransport?
    private let lock = NSLock()
    private var nextID = 1
    /// Raw MCP tool definitions (name, description, inputSchema, …), by tool name.
    private(set) var tools: [JSON] = []
    var probeTimeout: Double = 4
    var callTimeout: Double = 120

    init(config: MCPServerConfig) { self.config = config }

    static func idKey(_ v: Any) -> String {
        if let n = v as? NSNumber { return n.stringValue }
        return "\(v)"
    }

    private func newID() -> Int { lock.withLock { defer { nextID += 1 }; return nextID } }

    // MARK: connect

    func connect() async throws {
        let t: MCPTransport = config.isHTTP ? try MCPHTTPTransport(config: config) : try MCPStdioTransport(config: config)
        transport = t
        era = nil
        if config.isHTTP { try await detectHTTP() } else { try await detectStdio() }
        LaunchLog.shared.event("mcp.connected", ["server": config.name, "era": "\(era.map { "\($0)" } ?? "?")"])
    }

    private func detectStdio() async throws {
        do {
            let reply = try await rawRequest("server/discover", params: [:], modern: Self.modernVersion, timeout: probeTimeout)
            if let r = reply.message?["result"] as? JSON {
                try adoptDiscover(r)
                return
            }
            if let e = reply.message?["error"] as? JSON, let code = e.int("code"), Self.modernErrorCodes.contains(code) {
                // Modern server, different version: pick one it supports.
                try await pickFromSupported(e)
                return
            }
        } catch let e as MCPError where e.message.contains("exited") || e.message.contains("isn't running") {
            throw MCPError("The server exited at startup. \((transport as? MCPStdioTransport)?.stderrText.suffix(400) ?? "")")
        } catch {
            // Timeout or anything else → legacy.
        }
        try await legacyInitialize()
    }

    private func detectHTTP() async throws {
        let reply = try await rawRequest("server/discover", params: [:], modern: Self.modernVersion, timeout: 20)
        let status = reply.httpStatus ?? 0
        if status == 200, let r = reply.message?["result"] as? JSON {
            try adoptDiscover(r)
            return
        }
        if let e = reply.message?["error"] as? JSON, let code = e.int("code"), Self.modernErrorCodes.contains(code) {
            try await pickFromSupported(e)
            return
        }
        if status == 401 || status == 403 {
            throw MCPError("The server refused the connection (HTTP \(status)). Add an Authorization header in mcp.json.")
        }
        try await legacyInitialize()
    }

    private func adoptDiscover(_ r: JSON) throws {
        let versions = (r["supportedVersions"] as? [String]) ?? []
        instructions = r.string("instructions")
        serverName = ((r["_meta"] as? JSON)?["io.modelcontextprotocol/serverInfo"] as? JSON)?.string("name")
        if versions.isEmpty || versions.contains(Self.modernVersion) { era = .modern(Self.modernVersion); return }
        if let v = versions.first(where: { $0 > Self.modernVersion }) { era = .modern(v); return }
        throw MCPError("Server only supports versions \(versions.joined(separator: ", ")).")
    }

    private func pickFromSupported(_ error: JSON) async throws {
        let supported = ((error["data"] as? JSON)?["supported"] as? [String]) ?? []
        if let v = supported.filter({ $0 >= Self.modernVersion }).max() { era = .modern(v); return }
        if supported.contains(where: { Self.legacyVersions.contains($0) }) { try await legacyInitialize(); return }
        throw MCPError("No common MCP protocol version (server supports \(supported.joined(separator: ", "))).")
    }

    private func legacyInitialize() async throws {
        let params: JSON = ["protocolVersion": Self.legacyVersions[0], "capabilities": [:] as JSON, "clientInfo": Self.clientInfo]
        let reply = try await rawRequest("initialize", params: params, modern: nil, timeout: 30)
        if let e = reply.message?["error"] as? JSON {
            throw MCPError(e.string("message") ?? "initialize failed", code: e.int("code"), data: e["data"])
        }
        guard let r = reply.message?["result"] as? JSON else {
            throw MCPError("No reply to initialize (HTTP \(reply.httpStatus ?? 0)).")
        }
        let v = r.string("protocolVersion") ?? Self.legacyVersions[0]
        guard Self.legacyVersions.contains(v) else { throw MCPError("Unsupported protocol version \(v).") }
        era = .legacy(v)
        instructions = r.string("instructions")
        serverName = (r["serverInfo"] as? JSON)?.string("name")
        if let http = transport as? MCPHTTPTransport, let sid = reply.sessionID { http.sessionID = sid }
        try await transport?.notify(["jsonrpc": "2.0", "method": "notifications/initialized"], headers: legacyHeaders())
    }

    // MARK: requests

    private func legacyHeaders() -> [String: String] {
        guard config.isHTTP, case .legacy(let v) = era else { return [:] }
        return ["MCP-Protocol-Version": v]
    }

    /// Builds and sends one request. `modern` = protocol version for `_meta` + headers (nil = legacy shape).
    private func rawRequest(_ method: String, params: JSON, modern: String?, timeout: Double,
                            extraHeaders: [String: String] = [:]) async throws -> MCPReply {
        guard let transport else { throw MCPError("Not connected.") }
        var p = params
        var headers = extraHeaders
        if let v = modern {
            var meta = (p["_meta"] as? JSON) ?? [:]
            meta["io.modelcontextprotocol/protocolVersion"] = v
            meta["io.modelcontextprotocol/clientInfo"] = Self.clientInfo
            meta["io.modelcontextprotocol/clientCapabilities"] = [:] as JSON
            p["_meta"] = meta
            if config.isHTTP {
                headers["MCP-Protocol-Version"] = v
                headers["Mcp-Method"] = method
                if let n = p.string("name") ?? p.string("uri") { headers["Mcp-Name"] = Self.headerValue(n) }
            }
        } else {
            headers.merge(legacyHeaders()) { a, _ in a }
        }
        var msg: JSON = ["jsonrpc": "2.0", "id": newID(), "method": method]
        if !p.isEmpty || modern != nil { msg["params"] = p }
        return try await transport.request(msg, headers: headers, timeout: timeout)
    }

    /// Request in the connection's era; returns `result` or throws the JSON-RPC error.
    func request(_ method: String, params: JSON = [:], timeout: Double? = nil, extraHeaders: [String: String] = [:]) async throws -> JSON {
        guard let era else { throw MCPError("Not connected.") }
        var modern: String?
        if case .modern(let v) = era { modern = v }
        let reply = try await rawRequest(method, params: params, modern: modern, timeout: timeout ?? callTimeout, extraHeaders: extraHeaders)
        if let e = reply.message?["error"] as? JSON {
            throw MCPError(e.string("message") ?? "error", code: e.int("code"), data: e["data"])
        }
        guard let r = reply.message?["result"] as? JSON else {
            throw MCPError("No result for \(method)" + (reply.httpStatus.map { " (HTTP \($0))" } ?? "") + ".")
        }
        if let rt = r.string("resultType"), rt != "complete" {
            if rt == "input_required" {
                throw MCPError("The server needs extra input (elicitation/sampling), which SpaceLaunch doesn't support.")
            }
            throw MCPError("Unsupported result type \(rt).")
        }
        return r
    }

    // MARK: tools

    @discardableResult
    func listTools() async throws -> [JSON] {
        var all: [JSON] = []
        var cursor: String?
        repeat {
            var p: JSON = [:]
            if let cursor { p["cursor"] = cursor }
            let r = try await request("tools/list", params: p, timeout: 30)
            all += (r["tools"] as? [JSON]) ?? []
            cursor = r.string("nextCursor")
        } while cursor != nil && all.count < 2000
        if config.isHTTP, case .modern = era {
            all = all.filter { t in
                if let why = Self.invalidHeaderAnnotations(t["inputSchema"] as? JSON) {
                    LaunchLog.shared.event("mcp.tool_rejected", ["server": config.name, "tool": t.string("name") ?? "", "why": why])
                    return false
                }
                return true
            }
        }
        tools = all
        return all
    }

    func callTool(_ name: String, arguments: JSON) async throws -> JSON {
        var headers: [String: String] = [:]
        if config.isHTTP, case .modern = era, let schema = tools.first(where: { $0.string("name") == name })?["inputSchema"] as? JSON {
            headers = Self.paramHeaders(schema: schema, arguments: arguments)
        }
        return try await request("tools/call", params: ["name": name, "arguments": arguments], extraHeaders: headers)
    }

    func close() {
        transport?.close()
        transport = nil
        era = nil
    }

    var isAlive: Bool {
        guard transport != nil, era != nil else { return false }
        if let s = transport as? MCPStdioTransport { return s.isAlive }
        return true
    }

    // MARK: header helpers (Streamable HTTP, modern)

    /// Plain ASCII header value, or the `=?base64?…?=` sentinel form.
    static func headerValue(_ s: String) -> String {
        let safe = s.unicodeScalars.allSatisfy { ($0.value >= 0x20 && $0.value <= 0x7E) || $0 == "\t" }
            && s == s.trimmingCharacters(in: .whitespaces)
            && !(s.hasPrefix("=?base64?") && s.hasSuffix("?="))
        return safe ? s : "=?base64?" + Data(s.utf8).base64EncodedString() + "?="
    }

    private static let tchars = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

    /// x-mcp-header annotations on statically reachable properties: (path, header name).
    static func headerAnnotations(_ schema: JSON?, path: [String] = []) -> [([String], String, String?)] {
        guard let props = schema?["properties"] as? JSON else { return [] }
        var out: [([String], String, String?)] = []
        for k in props.keys.sorted() {
            guard let p = props[k] as? JSON else { continue }
            if let h = p["x-mcp-header"] as? String { out.append((path + [k], h, p.string("type"))) }
            out += headerAnnotations(p, path: path + [k])
        }
        return out
    }

    /// Reason the tool must be rejected (HTTP clients MUST drop invalid annotations), or nil.
    static func invalidHeaderAnnotations(_ schema: JSON?) -> String? {
        var seen = Set<String>()
        for (_, h, type) in headerAnnotations(schema) {
            if h.isEmpty || h.unicodeScalars.contains(where: { !tchars.contains($0) }) { return "bad x-mcp-header “\(h)”" }
            if !seen.insert(h.lowercased()).inserted { return "duplicate x-mcp-header “\(h)”" }
            if !["string", "integer", "boolean"].contains(type ?? "") { return "x-mcp-header on non-primitive “\(h)”" }
        }
        return nil
    }

    static func paramHeaders(schema: JSON, arguments: JSON) -> [String: String] {
        var out: [String: String] = [:]
        for (path, h, _) in headerAnnotations(schema) {
            var cur: Any? = arguments
            for k in path { cur = (cur as? JSON)?[k] }
            guard let v = cur, !(v is NSNull) else { continue }
            let s: String
            if let b = v as? Bool, CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() { s = b ? "true" : "false" }
            else if let n = v as? NSNumber { s = n.stringValue }
            else if let str = v as? String { s = str }
            else { continue }
            out["Mcp-Param-\(h)"] = headerValue(s)
        }
        return out
    }
}

// MARK: - Manager

/// Owns every configured server, exposes their tools as `mcp_<server>_<tool>`.
final class MCPManager: @unchecked Sendable {
    static let shared = MCPManager()

    struct ExposedTool {
        let exposedName: String
        let server: String
        let tool: String
        let definition: JSON
    }

    private let lock = NSLock()
    private var connections: [String: MCPConnection] = [:]
    private var exposed: [ExposedTool] = []
    private var errors: [String: String] = [:]
    private(set) var configs: [MCPServerConfig] = []

    /// Claude tool definitions, sorted by server then tool (deterministic for prompt caching).
    var definitions: [JSON] { lock.withLock { exposed.map(\.definition) } }
    var toolNames: [String] { lock.withLock { exposed.map(\.exposedName) } }
    func hasTool(_ name: String) -> Bool { lock.withLock { exposed.contains { $0.exposedName == name } } }

    /// Loads mcp.json and connects every enabled server in parallel. Safe to call again (reload).
    func start(configURL: URL? = nil, timeout: Double = 25) async {
        shutdown()
        let cfgs = MCPConfig.load(from: configURL).filter { !$0.disabled }
        lock.withLock { configs = cfgs; errors = [:] }
        guard !cfgs.isEmpty else { return }
        await withTaskGroup(of: (String, MCPConnection?, String?).self) { group in
            for c in cfgs {
                group.addTask {
                    let conn = MCPConnection(config: c)
                    do {
                        try await mcpWithTimeout(timeout) {
                            try await conn.connect()
                            try await conn.listTools()
                        }
                        return (c.name, conn, nil)
                    } catch {
                        conn.close()
                        LaunchLog.shared.event("mcp.error", ["server": c.name, "error": "\(error)"])
                        return (c.name, nil, "\(error)")
                    }
                }
            }
            for await (name, conn, err) in group {
                lock.withLock {
                    if let conn { connections[name] = conn }
                    if let err { errors[name] = err }
                }
            }
        }
        rebuild()
    }

    func shutdown() {
        let all: [MCPConnection] = lock.withLock {
            let v = Array(connections.values); connections = [:]; exposed = []; return v
        }
        for c in all { c.close() }
    }

    /// One line per server: tools count or error.
    var statusText: String {
        lock.withLock {
            configs.map { c in
                if let conn = connections[c.name] { return "\(c.name): \(conn.tools.count) tools (\(conn.era.map { "\($0)" } ?? "?"))" }
                return "\(c.name): not connected — \(errors[c.name] ?? "disabled")"
            }.joined(separator: "\n")
        }
    }

    private func rebuild() {
        lock.withLock {
            var out: [ExposedTool] = []
            var used = Set<String>()
            for server in connections.keys.sorted() {
                guard let conn = connections[server] else { continue }
                for t in conn.tools.sorted(by: { ($0.string("name") ?? "") < ($1.string("name") ?? "") }) {
                    guard let tool = t.string("name") else { continue }
                    var name = Self.exposedName(server: server, tool: tool)
                    if used.contains(name) { name = String(name.prefix(55)) + "_" + Self.hash(server + "/" + tool + "#2") }
                    used.insert(name)
                    out.append(ExposedTool(exposedName: name, server: server, tool: tool,
                                           definition: Self.claudeDefinition(name: name, server: server, tool: t)))
                }
            }
            exposed = out
        }
    }

    static func sanitize(_ s: String) -> String {
        String(s.map { c -> Character in (c.isASCII && (c.isLetter || c.isNumber)) || c == "_" || c == "-" ? c : "_" })
    }

    /// `mcp_<server>_<tool>`, Claude-safe ([a-zA-Z0-9_-], ≤ 64 chars; long names get a stable hash).
    static func exposedName(server: String, tool: String) -> String {
        let full = "mcp_" + sanitize(server) + "_" + sanitize(tool)
        if full.count <= 64 { return full }
        return String(full.prefix(55)) + "_" + hash(server + "/" + tool)
    }

    /// FNV-1a, 8 hex chars (stable across launches, unlike Hasher).
    static func hash(_ s: String) -> String {
        var h: UInt32 = 0x811C9DC5
        for b in s.utf8 { h ^= UInt32(b); h = h &* 0x01000193 }
        return String(format: "%08x", h)
    }

    static func claudeDefinition(name: String, server: String, tool: JSON) -> JSON {
        var schema = (tool["inputSchema"] as? JSON) ?? ["type": "object"]
        schema.removeValue(forKey: "$schema")
        if schema["type"] == nil { schema["type"] = "object" }
        if schema["properties"] == nil { schema["properties"] = [:] as JSON }
        let title = tool.string("title").map { "\($0). " } ?? ""
        var desc = "[\(server) via MCP] " + title + (tool.string("description") ?? "")
        if desc.count > 1500 { desc = String(desc.prefix(1497)) + "…" }
        return ["name": name, "description": desc, "input_schema": schema]
    }

    // MARK: calls

    func call(_ exposedName: String, input: JSON) async throws -> ToolOutput {
        guard let t = lock.withLock({ exposed.first { $0.exposedName == exposedName } }) else {
            throw ToolError("Unknown MCP tool \(exposedName).")
        }
        guard var conn = lock.withLock({ connections[t.server] }) else { throw ToolError("MCP server \(t.server) isn't connected.") }
        if !conn.isAlive {
            // Restart a crashed stdio server once.
            let fresh = MCPConnection(config: conn.config)
            do { try await fresh.connect(); try await fresh.listTools() } catch { throw ToolError("MCP server \(t.server) restarted badly: \(error)") }
            lock.withLock { connections[t.server] = fresh }
            conn = fresh
        }
        let started = Date()
        do {
            let r = try await conn.callTool(t.tool, arguments: input)
            LaunchLog.shared.event("mcp.call", ["tool": exposedName, "ms": Int(Date().timeIntervalSince(started) * 1000)])
            return Self.toolOutput(r)
        } catch let e as MCPError {
            throw ToolError("\(t.server) MCP: \(e.description)")
        }
    }

    /// MCP CallToolResult → ToolOutput (text joined; first image as JPEG).
    static func toolOutput(_ r: JSON) -> ToolOutput {
        var texts: [String] = []
        var jpeg: Data?
        for block in (r["content"] as? [JSON]) ?? [] {
            switch block.string("type") {
            case "text": if let t = block.string("text") { texts.append(t) }
            case "image":
                if jpeg == nil, let b64 = block.string("data"), let d = Data(base64Encoded: b64) {
                    jpeg = (block.string("mimeType") == "image/jpeg") ? d : toJPEG(d)
                }
                if jpeg == nil { texts.append("[image]") }
            case "audio": texts.append("[audio omitted]")
            case "resource":
                let res = block["resource"] as? JSON
                if let t = res?.string("text") { texts.append(t) } else { texts.append("[resource \(res?.string("uri") ?? "")]") }
            case "resource_link":
                texts.append("[link \(block.string("name") ?? "") \(block.string("uri") ?? "")]")
            default: break
            }
        }
        if texts.isEmpty, let sc = r["structuredContent"] as? JSON { texts.append(sc.jsonString()) }
        let text = texts.joined(separator: "\n")
        var out = ToolOutput(text: text.isEmpty ? (jpeg == nil ? "(no output)" : nil) : text, imageJPEG: jpeg)
        if r.bool("isError") == true { out.isError = true }
        return out
    }

    static func toJPEG(_ d: Data) -> Data? {
        guard let rep = NSBitmapImageRep(data: d) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
}

/// Runs `body`, throwing if it takes longer than `seconds`.
func mcpWithTimeout<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { g in
        g.addTask { try await body() }
        g.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            throw MCPError("Timed out after \(Int(seconds)) s.")
        }
        let first = try await g.next()!
        g.cancelAll()
        return first
    }
}
