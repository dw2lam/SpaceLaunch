import Foundation

/// Loosely typed JSON object, used for API payloads so unknown fields pass through untouched.
typealias JSON = [String: Any]

/// What a tool hands back to the agent loop. Becomes one `tool_result` block.
struct ToolOutput {
    var text: String?
    var imageJPEG: Data?
    /// A PDF to send as a document block (read_file).
    var documentPDF: Data? = nil
    var isError: Bool = false

    static func ok(_ text: String = "OK") -> ToolOutput { ToolOutput(text: text) }
    static func image(_ jpeg: Data, note: String? = nil) -> ToolOutput { ToolOutput(text: note, imageJPEG: jpeg) }
    static func error(_ text: String) -> ToolOutput { ToolOutput(text: text, isError: true) }
}

/// Throw from a tool to refuse a call; the message goes back to Claude as an error result.
struct ToolError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// A group of tools the agent loop can declare and dispatch to.
protocol ToolProvider: AnyObject {
    /// Entries for the request's `tools` array. Must be deterministic (prompt caching).
    var toolDefinitions: [JSON] { get }
    /// `toolset` is "computer" for computer-toolset members, nil for ordinary custom tools.
    func handles(name: String, toolset: String?) -> Bool
    /// Runs one call. Throw `ToolError` to refuse it.
    func run(name: String, input: JSON) async throws -> ToolOutput
}

// MARK: - JSON input helpers

extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String? { self[key] as? String }
    // Models sometimes send numbers, booleans and arrays as strings ("16", "[640, 450]", "true"),
    // especially when a tool call arrives without its toolset. Accept those forms too.
    private func numberString(_ key: String) -> Double? {
        guard let s = (self[key] as? String)?.trimmingCharacters(in: .whitespaces) else { return nil }
        return Double(s)
    }
    func int(_ key: String) -> Int? {
        if let i = self[key] as? Int { return i }
        if let d = self[key] as? Double { return Int(d) }
        if let n = self[key] as? NSNumber { return n.intValue }
        if let d = numberString(key), d.isFinite { return Int(d) }
        return nil
    }
    func double(_ key: String) -> Double? {
        if let d = self[key] as? Double { return d }
        if let i = self[key] as? Int { return Double(i) }
        if let n = self[key] as? NSNumber { return n.doubleValue }
        return numberString(key)
    }
    func bool(_ key: String) -> Bool? {
        if let b = self[key] as? Bool { return b }
        switch (self[key] as? String)?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "true", "yes", "1": return true
        case "false", "no", "0": return false
        default: return nil
        }
    }
    /// Reads `[x, y]` (also the string forms "[x, y]" and "x, y").
    func point(_ key: String) -> CGPoint? {
        var arr = self[key] as? [Any]
        if arr == nil, let s = self[key] as? String {
            let parts = s.trimmingCharacters(in: CharacterSet(charactersIn: "[]() ")).split(separator: ",")
            arr = parts.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        }
        guard let arr, arr.count == 2 else { return nil }
        func num(_ v: Any) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap { Double($0) } }
        guard let x = num(arr[0]), let y = num(arr[1]) else { return nil }
        return CGPoint(x: x, y: y)
    }
    func stringArray(_ key: String) -> [String]? {
        if let a = self[key] as? [String] { return a }
        if let s = self[key] as? String, s.hasPrefix("["),
           let d = s.data(using: .utf8), let a = try? JSONSerialization.jsonObject(with: d) as? [String] { return a }
        return nil
    }

    func jsonString(pretty: Bool = false) -> String {
        guard JSONSerialization.isValidJSONObject(self),
              let d = try? JSONSerialization.data(withJSONObject: self, options: pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys])
        else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}

/// Helper for building a custom (non-toolset) tool definition with a strict JSON schema.
func customTool(name: String, description: String, properties: JSON, required: [String]) -> JSON {
    [
        "name": name,
        "description": description,
        "input_schema": [
            "type": "object",
            "properties": properties,
            "required": required,
            "additionalProperties": false,
        ] as JSON,
    ]
}

enum AppPaths {
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("SpaceLaunch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}
