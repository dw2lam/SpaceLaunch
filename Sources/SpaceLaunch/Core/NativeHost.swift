import Foundation
#if canImport(Darwin)
import Darwin
#endif

// Chrome Native Messaging plumbing for the SpaceLaunch Bridge extension.
//
// Chrome ⇄ (stdio, 4-byte little-endian length + UTF-8 JSON) ⇄ host relay ⇄ (unix socket, same
// framing) ⇄ BridgeServer inside SpaceLaunch.
//
// This file is Foundation-only on purpose: ChromeBridge/install.sh compiles it together with
// ChromeBridge/host/main.swift into the small standalone `spacelaunch-bridge-host` executable,
// and the app links it too (self-tests, and `--native-host` if the app binary is used as host).

enum NativeMessaging {
    /// Chrome caps host → extension messages at 1 MB and extension → host at 64 MiB.
    static let maxFrame = 64 * 1024 * 1024
    static let maxToChrome = 1024 * 1024
    static let hostName = "online.davidlam.spacelaunch.bridge"

    /// `~/Library/Application Support/SpaceLaunch/bridge.sock`, or `$SPACELAUNCH_BRIDGE_SOCK`.
    static var defaultSocketPath: String {
        if let p = ProcessInfo.processInfo.environment["SPACELAUNCH_BRIDGE_SOCK"], !p.isEmpty { return p }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("SpaceLaunch/bridge.sock").path
    }

    static func frame(_ payload: Data) -> Data {
        var n = UInt32(payload.count).littleEndian
        var d = Data(bytes: &n, count: 4)
        d.append(payload)
        return d
    }

    static func frame(json: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(json),
              let d = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) else { return nil }
        return frame(d)
    }

    enum FrameError: Error { case tooLarge(Int) }

    /// Removes every complete frame from the front of `buffer` and returns their payloads.
    static func takeFrames(_ buffer: inout Data) throws -> [Data] {
        var out: [Data] = []
        var offset = buffer.startIndex
        while buffer.endIndex - offset >= 4 {
            let b = buffer[offset..<offset + 4].map { UInt32($0) }
            let len = Int(b[0] | b[1] << 8 | b[2] << 16 | b[3] << 24)
            if len > maxFrame { throw FrameError.tooLarge(len) }
            guard buffer.endIndex - offset - 4 >= len else { break }
            out.append(Data(buffer[offset + 4..<offset + 4 + len]))
            offset += 4 + len
        }
        if offset != buffer.startIndex { buffer = Data(buffer[offset...]) }
        return out
    }

    static func decodeJSON(_ payload: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
    }

    // MARK: blocking fd I/O

    /// Reads exactly `count` bytes; nil on EOF or error.
    static func readExactly(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { raw -> Int in
                read(fd, raw.baseAddress!.advanced(by: got), count - got)
            }
            if n > 0 { got += n; continue }
            if n < 0 && errno == EINTR { continue }
            return nil
        }
        return data
    }

    /// Reads one frame; nil on EOF, error or an oversized frame.
    static func readFrame(fd: Int32) -> Data? {
        guard let h = readExactly(fd: fd, count: 4) else { return nil }
        let b = h.map { UInt32($0) }
        let len = Int(b[0] | b[1] << 8 | b[2] << 16 | b[3] << 24)
        if len > maxFrame { return nil }
        if len == 0 { return Data() }
        return readExactly(fd: fd, count: len)
    }

    @discardableResult
    static func writeAll(fd: Int32, _ data: Data) -> Bool {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { raw -> Int in
                write(fd, raw.baseAddress!.advanced(by: sent), data.count - sent)
            }
            if n > 0 { sent += n; continue }
            if n < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }
}

/// Unix-domain socket helpers (path-based, user-only permissions).
enum BridgeSocket {
    static func makeAddress(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < cap else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    static func noSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Connects to `path`; returns the fd or -1.
    static func connect(path: String) -> Int32 {
        guard var addr = makeAddress(path) else { return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        noSigPipe(fd)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if r != 0 { close(fd); return -1 }
        return fd
    }

    enum ListenError: Error, CustomStringConvertible {
        case pathTooLong, inUse, sys(String)
        var description: String {
            switch self {
            case .pathTooLong: return "socket path too long"
            case .inUse: return "another SpaceLaunch is already serving the bridge socket"
            case .sys(let s): return s
            }
        }
    }

    /// Binds and listens on `path`. A stale socket file is replaced; a live one (another
    /// SpaceLaunch answering) is left alone and throws `.inUse`.
    static func listen(path: String) throws -> Int32 {
        guard var addr = makeAddress(path) else { throw ListenError.pathTooLong }
        if FileManager.default.fileExists(atPath: path) {
            let probe = connect(path: path)
            if probe >= 0 { close(probe); throw ListenError.inUse }
            unlink(path)
        }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ListenError.sys("socket() failed: \(errno)") }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { let e = errno; close(fd); throw ListenError.sys("bind(\(path)) failed: \(String(cString: strerror(e)))") }
        chmod(path, 0o600)
        guard Darwin.listen(fd, 8) == 0 else { let e = errno; close(fd); throw ListenError.sys("listen failed: \(e)") }
        return fd
    }
}

/// The native-messaging host: relays frames between Chrome (stdin/stdout) and SpaceLaunch's
/// bridge socket. Keeps running while Chrome holds the port open, reconnecting to the app when it
/// (re)starts, and tells the extension `{"type":"host_status","app_connected":…}` on changes.
final class NativeHostRelay: @unchecked Sendable {
    let input: Int32
    let output: Int32
    let socketPath: String
    var retryInterval: TimeInterval = 1.0
    private let lock = NSLock()
    private let outLock = NSLock()
    private var sock: Int32 = -1
    private var finished = false
    private var lastStatus: Bool? = nil

    init(input: Int32, output: Int32, socketPath: String) {
        self.input = input
        self.output = output
        self.socketPath = socketPath
    }

    /// Writes one frame to Chrome (stdout).
    private func toChrome(_ payload: Data) {
        var p = payload
        if p.count > NativeMessaging.maxToChrome {
            // Chrome would kill the port; replace with an error the extension can show.
            p = (try? JSONSerialization.data(withJSONObject: ["type": "host_error", "error": "message from app too large (\(payload.count) bytes)"])) ?? Data()
        }
        outLock.withLock { _ = NativeMessaging.writeAll(fd: output, NativeMessaging.frame(p)) }
    }

    private func status(_ connected: Bool) {
        let changed: Bool = lock.withLock {
            defer { lastStatus = connected }
            return lastStatus != connected
        }
        guard changed, let d = try? JSONSerialization.data(withJSONObject: ["type": "host_status", "app_connected": connected]) else { return }
        toChrome(d)
    }

    private var isFinished: Bool { lock.withLock { finished } }

    /// Blocks until Chrome closes stdin.
    func run() {
        let socketThread = Thread { [self] in socketLoop() }
        socketThread.qualityOfService = .userInitiated
        socketThread.start()
        // stdin → socket
        while let payload = NativeMessaging.readFrame(fd: input) {
            let fd = lock.withLock { sock }
            if fd >= 0 { NativeMessaging.writeAll(fd: fd, NativeMessaging.frame(payload)) }
            // App not connected: drop. The extension learns from host_status.
        }
        lock.withLock {
            finished = true
            if sock >= 0 { shutdown(sock, SHUT_RDWR) }
        }
    }

    private func socketLoop() {
        while !isFinished {
            let fd = BridgeSocket.connect(path: socketPath)
            if fd < 0 {
                status(false)
                Thread.sleep(forTimeInterval: retryInterval)
                continue
            }
            lock.withLock { sock = fd }
            status(true)
            while let payload = NativeMessaging.readFrame(fd: fd) {
                toChrome(payload)
            }
            lock.withLock { sock = -1 }
            close(fd)
            if isFinished { break }
            status(false)
            Thread.sleep(forTimeInterval: retryInterval)
        }
    }
}

enum NativeHost {
    /// True when this process was started by Chrome as a native-messaging host: Chrome passes the
    /// calling extension's origin ("chrome-extension://<id>/") as the first argument.
    static func isRequested(_ args: [String]) -> Bool {
        args.contains("--native-host") || args.dropFirst().first?.hasPrefix("chrome-extension://") == true
    }

    /// Entry point for host mode. Never returns.
    static func main() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let relay = NativeHostRelay(input: STDIN_FILENO, output: STDOUT_FILENO, socketPath: NativeMessaging.defaultSocketPath)
        relay.run()
        exit(0)
    }
}
