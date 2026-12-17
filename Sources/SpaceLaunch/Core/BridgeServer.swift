import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Listens on `~/Library/Application Support/SpaceLaunch/bridge.sock` for the SpaceLaunch Bridge
/// Chrome extension (through its native-messaging host relay) and sends it requests.
///
/// Wire format on the socket = Chrome's native-messaging framing (4-byte LE length + JSON):
///   app → ext  {"type":"request","id":"…","cmd":"read","args":{…}}
///   ext → app  {"type":"response","id":"…","ok":true,"result":{…}} | {"ok":false,"error":"…"}
///   ext → app  {"type":"hello","ext_version":…,"user_agent":…,"focused":…}
///              {"type":"event","event":"focus","focused":true}
/// Several Chrome profiles can be connected at once; requests go to the one whose window was
/// focused most recently.
final class BridgeServer: @unchecked Sendable {
    static let shared = BridgeServer(path: NativeMessaging.defaultSocketPath, logEvents: true)

    let path: String
    private let logEvents: Bool
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var clients: [Client] = []
    private var pending: [String: (Result<[String: Any], Error>) -> Void] = [:]
    private var pendingOwner: [String: Int] = [:]
    private var nextClientID = 1

    final class Client: @unchecked Sendable {
        let id: Int
        let fd: Int32
        let writeLock = NSLock()
        var hello: [String: Any]? = nil
        var focusedAt = Date.distantPast
        var connectedAt = Date()
        init(id: Int, fd: Int32) { self.id = id; self.fd = fd }
    }

    struct BridgeError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    init(path: String, logEvents: Bool = false) {
        self.path = path
        self.logEvents = logEvents
    }

    private func log(_ kind: String, _ fields: [String: Any] = [:]) {
        guard logEvents else { return }
        LaunchLog.shared.event(kind, fields)
    }

    // MARK: lifecycle

    var isListening: Bool { lock.withLock { listenFD >= 0 } }

    /// Starts listening. Safe to call more than once. Throws if another SpaceLaunch already owns the socket.
    func start() throws {
        if isListening { return }
        let fd = try BridgeSocket.listen(path: path)
        lock.withLock { listenFD = fd }
        let t = Thread { [weak self] in self?.acceptLoop(fd) }
        t.name = "BridgeServer.accept"
        t.qualityOfService = .userInitiated
        t.start()
        log("bridge.listen", ["path": path])
    }

    func stop() {
        let (fd, cs): (Int32, [Client]) = lock.withLock {
            let r = (listenFD, clients)
            listenFD = -1
            clients = []
            return r
        }
        if fd >= 0 { close(fd); unlink(path) }
        for c in cs { shutdown(c.fd, SHUT_RDWR) }
        failAll("Chrome bridge stopped")
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 {
                if errno == EINTR { continue }
                break   // closed by stop()
            }
            BridgeSocket.noSigPipe(c)
            let client: Client = lock.withLock {
                let cl = Client(id: nextClientID, fd: c)
                nextClientID += 1
                clients.append(cl)
                return cl
            }
            let t = Thread { [weak self] in self?.readLoop(client) }
            t.name = "BridgeServer.client\(client.id)"
            t.start()
        }
    }

    private func readLoop(_ client: Client) {
        while let payload = NativeMessaging.readFrame(fd: client.fd) {
            guard let msg = NativeMessaging.decodeJSON(payload) else { continue }
            handle(msg, from: client)
        }
        close(client.fd)
        let (hadHello, orphans): (Bool, [(Result<[String: Any], Error>) -> Void]) = lock.withLock {
            clients.removeAll { $0 === client }
            let ids = pendingOwner.filter { $0.value == client.id }.map(\.key)
            let fs = ids.compactMap { pending.removeValue(forKey: $0) }
            for id in ids { pendingOwner.removeValue(forKey: id) }
            return (client.hello != nil, fs)
        }
        for f in orphans { f(.failure(BridgeError(message: "Chrome bridge disconnected while waiting (Chrome closed or the extension reloaded)"))) }
        if hadHello { log("bridge.disconnect", ["client": client.id]) }
    }

    private func handle(_ msg: [String: Any], from client: Client) {
        switch msg["type"] as? String {
        case "hello":
            let focused = (msg["focused"] as? Bool) ?? false
            lock.withLock {
                client.hello = msg
                if focused { client.focusedAt = Date() }
            }
            log("bridge.hello", ["client": client.id, "ext": msg["ext_version"] ?? "", "focused": focused])
        case "event":
            if (msg["event"] as? String) == "focus", (msg["focused"] as? Bool) == true {
                lock.withLock { client.focusedAt = Date() }
            }
        case "response":
            guard let id = msg["id"] as? String else { return }
            let done = lock.withLock { pendingOwner.removeValue(forKey: id); return pending.removeValue(forKey: id) }
            if (msg["ok"] as? Bool) == true {
                done?(.success((msg["result"] as? [String: Any]) ?? [:]))
            } else {
                done?(.failure(BridgeError(message: (msg["error"] as? String) ?? "the extension reported an error")))
            }
        default:
            break
        }
    }

    private func failAll(_ why: String) {
        let all = lock.withLock { () -> [(Result<[String: Any], Error>) -> Void] in
            let v = Array(pending.values)
            pending = [:]
            pendingOwner = [:]
            return v
        }
        for f in all { f(.failure(BridgeError(message: why))) }
    }

    // MARK: state

    /// True when at least one Chrome extension instance has said hello.
    var isConnected: Bool { lock.withLock { clients.contains { $0.hello != nil } } }

    /// e.g. "connected (1 Chrome profile, extension 1.0.0)" — for the desktop map / menu.
    var summary: String {
        lock.withLock {
            let ready = clients.filter { $0.hello != nil }
            guard let c = ready.first else { return "not connected" }
            let v = (c.hello?["ext_version"] as? String) ?? "?"
            return "connected (\(ready.count) Chrome profile\(ready.count == 1 ? "" : "s"), extension \(v))"
        }
    }

    private func pickClient() -> Client? {
        lock.withLock {
            clients.filter { $0.hello != nil }.max { a, b in
                (a.focusedAt, a.connectedAt) < (b.focusedAt, b.connectedAt)
            }
        }
    }

    // MARK: requests

    /// Sends `cmd` to the extension and waits for its result object.
    func request(_ cmd: String, _ args: [String: Any] = [:], timeout: TimeInterval = 15) async throws -> [String: Any] {
        guard let client = pickClient() else { throw BridgeError(message: "Chrome bridge not connected") }
        let id = UUID().uuidString
        let msg: [String: Any] = ["type": "request", "id": id, "cmd": cmd, "args": args]
        guard let frame = NativeMessaging.frame(json: msg) else { throw BridgeError(message: "request isn't valid JSON") }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
            lock.withLock { pending[id] = { cont.resume(with: $0) }; pendingOwner[id] = client.id }
            let ok = client.writeLock.withLock { NativeMessaging.writeAll(fd: client.fd, frame) }
            if !ok {
                let f = lock.withLock { pendingOwner.removeValue(forKey: id); return pending.removeValue(forKey: id) }
                f?(.failure(BridgeError(message: "Chrome bridge not connected (the connection just closed)")))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                let f = self.lock.withLock { self.pendingOwner.removeValue(forKey: id); return self.pending.removeValue(forKey: id) }
                f?(.failure(BridgeError(message: "Chrome didn't answer \(cmd) within \(Int(timeout)) s (the page may be busy or Chrome is asleep)")))
            }
        }
    }
}
