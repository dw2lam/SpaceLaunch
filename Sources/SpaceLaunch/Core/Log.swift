import Foundation

/// Append-only JSONL action log at ~/Library/Application Support/SpaceLaunch/log.jsonl.
/// Screenshots are stored as files next to it and referenced by name.
final class LaunchLog {
    static let shared = LaunchLog()

    let logURL = AppPaths.support.appendingPathComponent("log.jsonl")
    let shotsDir: URL = {
        let d = AppPaths.support.appendingPathComponent("shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private let queue = DispatchQueue(label: "spacelaunch.log")
    private let iso = ISO8601DateFormatter()
    /// When true, also echo every event to stderr (CLI / bench mode).
    var echo = false

    func event(_ kind: String, _ fields: JSON = [:]) {
        var e = fields
        e["t"] = iso.string(from: Date())
        e["kind"] = kind
        let line = e.jsonString() + "\n"
        queue.async { [logURL, echo] in
            if echo { FileHandle.standardError.write(Data(line.utf8)) }
            if let h = try? FileHandle(forWritingTo: logURL) {
                h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
            } else {
                try? Data(line.utf8).write(to: logURL)
            }
        }
    }

    /// Saves a screenshot and returns its file name for the log.
    func saveShot(_ jpeg: Data) -> String {
        let name = "\(Int(Date().timeIntervalSince1970 * 1000)).jpg"
        queue.async { [shotsDir] in try? jpeg.write(to: shotsDir.appendingPathComponent(name)) }
        return name
    }
}
