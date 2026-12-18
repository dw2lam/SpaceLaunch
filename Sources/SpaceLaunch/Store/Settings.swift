import Foundation
import Security

enum Tier: String, Codable, CaseIterable {
    case fast, balanced, smart

    var label: String {
        switch self {
        case .fast: return "Fast"
        case .balanced: return "Balanced"
        case .smart: return "Smart"
        }
    }
    var next: Tier? {
        switch self {
        case .fast: return .balanced
        case .balanced: return .smart
        case .smart: return nil
        }
    }
}

/// User settings, persisted as JSON in Application Support. Access from the main thread,
/// except `snapshot()` which is safe anywhere.
final class Settings: Codable {
    static let shared = Settings.load()
    private static let url = AppPaths.support.appendingPathComponent("settings.json")

    var tier: Tier = .fast
    var autoEscalate = true
    /// Wake phrase, lowercase, matched loosely ("hey spacelaunch").
    var wakePhrase = "hey spacelaunch"
    var voiceEnabled = true
    /// Speak replies aloud with Apple's on-device voice (on by default since 0.0.1).
    var speakReplies = true
    /// Panel hotkey, e.g. "ctrl+space", "alt+space".
    var hotkey = "alt+space"
    /// Standing preferences written by the user ("save downloads to ~/Desktop").
    var customInstructions = ""
    /// Facts Claude saved with the `remember` tool.
    var memories: [String] = []
    /// Avatar placement: a snap point name ("notch", "topLeft", …) or nil for a free position.
    var avatarSnap: String? = "notch"
    var avatarX: Double?
    var avatarY: Double?
    /// Onboarding: finished, and whether the welcome screen was seen (to resume after a relaunch).
    var onboarded = false
    /// While on, every utterance goes to the agent (it ignores what isn't meant for it).
    /// Off: needs the wake phrase, then stays awake for a few minutes.
    var alwaysAwake = true
    var welcomeSeen = false
    /// The on/off shortcut (default: hold Space, press \).
    var toggleHotkey: ToggleHotkey = .default
    /// The shortcut step was shown (it's offered once to people who onboarded before it existed).
    var shortcutStepSeen = false

    private let lock = NSLock()

    enum CodingKeys: String, CodingKey {
        case tier, autoEscalate, wakePhrase, voiceEnabled, hotkey, customInstructions, memories
        case speakReplies = "speakAloud"   // new key: the old one was always stored as false
        case avatarSnap, avatarX, avatarY, onboarded, welcomeSeen, alwaysAwake, toggleHotkey, shortcutStepSeen
    }

    init() {}

    required init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tier = (try? c.decode(Tier.self, forKey: .tier)) ?? .fast
        autoEscalate = (try? c.decode(Bool.self, forKey: .autoEscalate)) ?? true
        wakePhrase = (try? c.decode(String.self, forKey: .wakePhrase)) ?? "hey spacelaunch"
        voiceEnabled = (try? c.decode(Bool.self, forKey: .voiceEnabled)) ?? true
        speakReplies = (try? c.decode(Bool.self, forKey: .speakReplies)) ?? true
        hotkey = (try? c.decode(String.self, forKey: .hotkey)) ?? "alt+space"
        customInstructions = (try? c.decode(String.self, forKey: .customInstructions)) ?? ""
        memories = (try? c.decode([String].self, forKey: .memories)) ?? []
        if c.contains(.avatarSnap) {
            avatarSnap = (try? c.decodeNil(forKey: .avatarSnap)) == true ? nil : (try? c.decode(String.self, forKey: .avatarSnap))
        }
        avatarX = try? c.decode(Double.self, forKey: .avatarX)
        avatarY = try? c.decode(Double.self, forKey: .avatarY)
        onboarded = (try? c.decode(Bool.self, forKey: .onboarded)) ?? false
        welcomeSeen = (try? c.decode(Bool.self, forKey: .welcomeSeen)) ?? false
        alwaysAwake = (try? c.decode(Bool.self, forKey: .alwaysAwake)) ?? true
        toggleHotkey = (try? c.decode(ToggleHotkey.self, forKey: .toggleHotkey)) ?? .default
        shortcutStepSeen = (try? c.decode(Bool.self, forKey: .shortcutStepSeen)) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(tier, forKey: .tier)
        try c.encode(autoEscalate, forKey: .autoEscalate)
        try c.encode(wakePhrase, forKey: .wakePhrase)
        try c.encode(voiceEnabled, forKey: .voiceEnabled)
        try c.encode(speakReplies, forKey: .speakReplies)
        try c.encode(hotkey, forKey: .hotkey)
        try c.encode(customInstructions, forKey: .customInstructions)
        try c.encode(memories, forKey: .memories)
        if let avatarSnap { try c.encode(avatarSnap, forKey: .avatarSnap) } else { try c.encodeNil(forKey: .avatarSnap) }
        try c.encodeIfPresent(avatarX, forKey: .avatarX)
        try c.encodeIfPresent(avatarY, forKey: .avatarY)
        try c.encode(onboarded, forKey: .onboarded)
        try c.encode(welcomeSeen, forKey: .welcomeSeen)
        try c.encode(alwaysAwake, forKey: .alwaysAwake)
        try c.encode(toggleHotkey, forKey: .toggleHotkey)
        try c.encode(shortcutStepSeen, forKey: .shortcutStepSeen)
    }

    static func load() -> Settings {
        guard let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Settings.self, from: d) else {
            return Settings()
        }
        return s
    }

    func save() {
        lock.lock(); defer { lock.unlock() }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(self) { try? d.write(to: Settings.url, options: .atomic) }
    }

    /// The wake phrase as shown in the UI ("Hey SpaceLaunch").
    var wakeDisplay: String {
        wakePhrase.split(separator: " ").map { w -> String in
            let s = String(w)
            if s.lowercased() == "spacelaunch" { return "SpaceLaunch" }
            return s.prefix(1).uppercased() + s.dropFirst()
        }.joined(separator: " ")
    }

    func addMemory(_ fact: String) {
        lock.lock()
        let f = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        if !f.isEmpty && !memories.contains(f) { memories.append(f) }
        lock.unlock()
        save()
    }

    /// The standing context sent to Claude: custom instructions + remembered facts.
    func standingContext() -> String {
        lock.lock(); defer { lock.unlock() }
        var parts: [String] = []
        let ci = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ci.isEmpty { parts.append("User's standing instructions:\n\(ci)") }
        if !memories.isEmpty { parts.append("Facts you saved about the user:\n" + memories.map { "- \($0)" }.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n")
    }
}

/// Minimal Keychain wrapper for the Anthropic API key.
enum Keychain {
    private static let service = "online.davidlam.spacelaunch"
    private static let account = "anthropic-api-key"

    static func apiKey() -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        let s = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    static func setAPIKey(_ key: String?) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let key, !key.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(key.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}
