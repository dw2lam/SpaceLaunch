import Foundation

/// Model configuration per speed tier.
/// Fast = Haiku 5.5 (default), Balanced = Sonnet 5.5, Smart = Opus 5.5 in fast mode.
struct TierConfig {
    let tier: Tier
    let model: String
    let effort: String
    /// `speed: "fast"` (Opus 5.5 only).
    let fastMode: Bool
    /// Thinking `display: "updates"`: progress notes between tool calls (Sonnet/Opus 5.5).
    let progressUpdates: Bool
    /// Server-side refusal fallback (`fallbacks: "default"`); Haiku has none.
    let refusalFallback: Bool
    /// Turns before we consider the tier stuck and escalate.
    let maxTurns: Int
    /// USD per million tokens.
    let priceIn: Double, priceOut: Double, priceCacheRead: Double, priceCacheWrite: Double

    static func config(for tier: Tier) -> TierConfig {
        switch tier {
        case .fast:
            return TierConfig(tier: .fast, model: "claude-haiku-5-5", effort: "low", fastMode: false,
                              progressUpdates: false, refusalFallback: false, maxTurns: 30,
                              priceIn: 0.10, priceOut: 0.50, priceCacheRead: 0.01, priceCacheWrite: 0.125)
        case .balanced:
            return TierConfig(tier: .balanced, model: "claude-sonnet-5-5", effort: "low", fastMode: false,
                              progressUpdates: true, refusalFallback: true, maxTurns: 40,
                              priceIn: 2.0, priceOut: 10.0, priceCacheRead: 0.10, priceCacheWrite: 2.5)
        case .smart:
            return TierConfig(tier: .smart, model: "claude-opus-5-5", effort: "medium", fastMode: true,
                              progressUpdates: true, refusalFallback: true, maxTurns: 50,
                              priceIn: 8.0, priceOut: 40.0, priceCacheRead: 0.40, priceCacheWrite: 10.0)
        }
    }

    var betas: [String] {
        var b: [String] = []
        if refusalFallback { b.append("server-side-fallback-2026-07-01") }
        if progressUpdates { b.append("thinking-display-updates-2026-08-18") }
        return b
    }

    func cost(_ u: ClaudeClient.Usage) -> Double {
        let a: Double = Double(u.input) * priceIn
        let b: Double = Double(u.output) * priceOut
        let c: Double = Double(u.cacheRead) * priceCacheRead
        // 1-hour cache writes cost 2x input; 5-minute writes 1.25x (priceCacheWrite).
        let w5 = Double(max(0, u.cacheWrite - u.cacheWrite1h)) * priceCacheWrite
        let w1 = Double(u.cacheWrite1h) * priceIn * 2
        let search = Double(u.webSearches) * 10_000   // $10 per 1,000 searches, in $/M units
        return (a + b + c + w5 + w1 + search) / 1_000_000
    }

    // MARK: escalation policy (S8)

    /// Escalate after this many turns in a row where every action failed.
    static let failedTurnsBeforeEscalating = 2
    /// Escalate after this many "the screen didn't change" verifications after clicks/keys.
    static let unchangedChecksBeforeEscalating = 1


    /// Adds the model-specific fields to a request body.
    func apply(to body: inout JSON) {
        body["model"] = model
        body["output_config"] = ["effort": effort] as JSON
        if tier == .fast {
            // Haiku: thinking off (allowed at effort high or below). Most steps are simple, and
            // each turn comes back sooner; a stuck task escalates to a thinking model.
            body["thinking"] = ["type": "disabled"] as JSON
        } else {
            body["thinking"] = (progressUpdates ? ["type": "adaptive", "display": "updates"] : ["type": "adaptive"]) as JSON
        }
        if fastMode { body["speed"] = "fast" }
        if refusalFallback { body["fallbacks"] = "default" }
    }
}

extension Tier {
    /// Order for "at least this tier" comparisons: fast < balanced < smart.
    var rank: Int {
        switch self {
        case .fast: return 0
        case .balanced: return 1
        case .smart: return 2
        }
    }

    /// The higher of two tiers.
    static func atLeast(_ a: Tier, _ b: Tier) -> Tier { a.rank >= b.rank ? a : b }
}
