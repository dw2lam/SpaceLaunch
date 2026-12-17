import Foundation

/// "Sign in with Claude": the browser sign-in from Anthropic's `ant` CLI. It needs no API key.
/// The token it saves (~/.config/anthropic) is what `ClaudeClient.credential()` reads.
/// Usage is billed to the Claude Console organization you pick in the browser.
final class ClaudeSignIn {
    enum Outcome { case success, cancelled, failed(String) }

    static var antPath: String? {
        ["/opt/homebrew/bin/ant", "/usr/local/bin/ant", NSHomeDirectory() + "/go/bin/ant"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private var process: Process?
    private var stdinHold: Pipe?

    /// Opens the browser sign-in and waits (up to 5 minutes) for it to finish.
    func start() async -> Outcome {
        guard let ant = Self.antPath else {
            return .failed("The sign-in helper isn't installed. In Terminal: brew install anthropics/tap/ant")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ant)
        p.arguments = ["auth", "login"]
        // Keep stdin open but silent: the login completes through the browser's localhost
        // callback, and an EOF on stdin would end it early.
        let input = Pipe()
        p.standardInput = input
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        process = p
        stdinHold = input

        let log = OutputBuffer()
        out.fileHandleForReading.readabilityHandler = { h in
            log.append(String(decoding: h.availableData, as: UTF8.self))
        }
        LaunchLog.shared.event("signin.start")

        return await withCheckedContinuation { cont in
            p.terminationHandler = { [weak self] proc in
                out.fileHandleForReading.readabilityHandler = nil
                self?.stdinHold = nil
                let tail = log.text.split(separator: "\n").suffix(3).joined(separator: " ")
                LaunchLog.shared.event("signin.end", ["status": Int(proc.terminationStatus)])
                if proc.terminationReason == .uncaughtSignal {
                    cont.resume(returning: .cancelled)
                } else if proc.terminationStatus == 0 {
                    cont.resume(returning: .success)
                } else if tail.contains("timed out") {
                    cont.resume(returning: .failed("The sign-in timed out. Try again."))
                } else {
                    cont.resume(returning: .failed("Sign-in didn't finish. Try again."))
                }
            }
            do { try p.run() } catch {
                cont.resume(returning: .failed("Couldn't start the sign-in: \(error.localizedDescription)"))
            }
        }
    }

    func cancel() {
        process?.terminate()
    }

    /// Signs out of the browser sign-in on this Mac.
    static func signOut() {
        guard let ant = antPath else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ant)
        p.arguments = ["auth", "logout"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }
}

private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var s = ""
    func append(_ x: String) { lock.lock(); s += x; lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return s }
}
