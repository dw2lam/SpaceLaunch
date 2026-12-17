import AppKit
import Foundation

/// Point mode (F1) and guided walkthroughs (F2).
///  - Point: one vision call answers a "where is / how do I / what's on my screen" question in a
///    sentence and ends with a `[POINT:x,y:label]` tag the overlay flies to. No tools, no loop.
///  - Walkthrough: "show me how to …". Point at step 1, wait for the user to click inside the
///    pointed area, look again, point at the next step — up to 15 steps.
enum PointMode {
    static let tier: Tier = .balanced
    static let maxTokens = 1024

    static let systemPrompt = """
        You are SpaceLaunch, a helper that lives on the user's Mac and can point at things on their screen. \
        You get a screenshot of their screen and a question. This is the user's own Mac and accounts; help with anything on it.
        Answer in ONE short sentence (at most 15 words), plain, no markdown. Then, if a specific thing on screen \
        answers the question (a button, menu, field, icon, link), end your reply with a tag:
        [POINT:x,y:label] where x,y is the CENTER of that thing in the screenshot's pixel coordinates and label \
        is 1–3 words naming it (e.g. [POINT:612,48:Sketch button]). To mark an area instead, use [CIRCLE:x,y,r:label].
        If nothing on screen needs pointing at, end with [POINT:none].
        If the thing they need isn't visible, point at what gets them closer (the menu or button that leads there) \
        and say what to click.
        Exactly one tag, always at the very end.
        """

    static let walkthroughAddendum = """
        This is a guided walkthrough toward the user's goal. Give ONLY the next single step: \
        one short instruction (at most 12 words) and a POINT/CIRCLE tag on what to click. \
        The steps done so far are listed; the screenshot shows the screen now. \
        When the goal is already reached on screen, reply "DONE: <5 words>" with [POINT:none].
        """

    struct Answer {
        var text: String
        var tags: [PointTag]
        var usage: ClaudeClient.Usage
        var cost: Double
        var done: Bool { text.uppercased().hasPrefix("DONE") }
    }

    /// The request body for one point call (no network; also used by the self-test).
    static func body(question: String, screenshot: Data, size: CGSize, history: [String], walkthrough: Bool) -> (JSON, TierConfig) {
        let cfg = TierConfig.config(for: tier)
        var user: [JSON] = [
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": screenshot.base64EncodedString()] as JSON],
        ]
        var text = "Screenshot: \(Int(size.width))x\(Int(size.height)) pixels (screen 1 of 1, the display under the pointer).\n"
        if !history.isEmpty { text += "Steps done so far:\n" + history.map { "- \($0)" }.joined(separator: "\n") + "\n" }
        text += walkthrough ? "Goal: \(question)" : "Question: \(question)"
        user.append(["type": "text", "text": text])
        var body: JSON = [
            "max_tokens": maxTokens,
            "system": [["type": "text", "text": walkthrough ? systemPrompt + "\n" + walkthroughAddendum : systemPrompt,
                        "cache_control": ["type": "ephemeral"] as JSON]] as [JSON],
            "messages": [["role": "user", "content": user]] as [JSON],
        ]
        cfg.apply(to: &body)
        return (body, cfg)
    }

    /// Streams one answer. `onText` gets caption text with tags already stripped.
    static func ask(question: String, screenshot: Data, size: CGSize, history: [String] = [], walkthrough: Bool = false,
                    onText: @escaping (String) -> Void) async throws -> Answer {
        let (body, cfg) = Self.body(question: question, screenshot: screenshot, size: size, history: history, walkthrough: walkthrough)
        let filter = PointTagStream()
        let handlers = ClaudeClient.Handlers(onText: { t in
            let visible = filter.feed(t)
            if !visible.isEmpty { onText(filter.visible.trimmingCharacters(in: .whitespacesAndNewlines)) }
        })
        let r = try await ClaudeClient.shared.stream(body: body, betas: cfg.betas, handlers: handlers)
        filter.finish()
        // Use the final content (authoritative) rather than the streamed copy.
        let full = r.content.filter { $0.string("type") == "text" }.compactMap { $0.string("text") }.joined()
        let (clean, tags) = PointTagStream.strip(full)
        LaunchLog.shared.event("point", ["walkthrough": walkthrough, "tags": tags.count, "text": clean,
                                         "in": r.usage.input, "out": r.usage.output, "cache_read": r.usage.cacheRead])
        return Answer(text: clean, tags: tags, usage: r.usage, cost: cfg.cost(r.usage))
    }
}

/// Waits for the user's real click inside a global rect (Quartz coordinates).
@MainActor
final class ClickWaiter {
    private var monitor: Any?
    private var continuation: CheckedContinuation<Bool, Never>?

    /// True when the user clicked inside `rect`, false on timeout / cancel.
    func wait(inside rect: CGRect, timeout: TimeInterval, cancelled: @escaping () -> Bool) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            continuation = c
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] e in
                // Our own synthetic clicks are tagged; only the user's count.
                if let cg = e.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == Guards.syntheticEventTag { return }
                let p = e.cgEvent?.location ?? Overlay.cocoaToQuartz(NSEvent.mouseLocation,
                                                                      primaryHeight: NSScreen.screens.first?.frame.height ?? 0)
                if rect.contains(p) { MainActor.assumeIsolated { self?.finish(true) } }
            }
            let deadline = Date().addingTimeInterval(timeout)
            Task { @MainActor [weak self] in
                while let self, self.continuation != nil {
                    if Date() > deadline || cancelled() { self.finish(false); return }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }
        }
    }

    private func finish(_ ok: Bool) {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        let c = continuation
        continuation = nil
        c?.resume(returning: ok)
    }
}

enum Walkthrough {
    static let maxSteps = 15
    static let stepTimeout: TimeInterval = 120

    struct Result {
        var reply: String
        var steps: Int
        var cost: Double
        var usage: ClaudeClient.Usage
    }

    /// Runs a walkthrough. `capture` returns a fresh screenshot and its size; `toGlobal` maps
    /// screenshot pixels to global points; `takeUserText` returns text the user said meanwhile
    /// ("stop", "next", "skip"); `onStatus` shows the caption.
    static func run(goal: String,
                    capture: @escaping () async throws -> (Data, CGSize),
                    toGlobal: @escaping (CGPoint) -> CGPoint?,
                    display: CGDirectDisplayID?,
                    takeUserText: @escaping () -> [String],
                    onStatus: @escaping (String) -> Void) async -> Result {
        var history: [String] = []
        var total = ClaudeClient.Usage()
        var cost = 0.0
        var lastText = ""
        for step in 1...maxSteps {
            if Guards.shared.isStopped { return Result(reply: "Stopped.", steps: step - 1, cost: cost, usage: total) }
            let shot: (Data, CGSize)
            do { shot = try await capture() } catch {
                return Result(reply: "I couldn't see the screen: \(error)", steps: step - 1, cost: cost, usage: total)
            }
            let answer: PointMode.Answer
            do {
                answer = try await PointMode.ask(question: goal, screenshot: shot.0, size: shot.1, history: history,
                                                 walkthrough: true, onText: { onStatus($0) })
            } catch {
                return Result(reply: "API error: \(error)", steps: step - 1, cost: cost, usage: total)
            }
            total.add(answer.usage)
            cost += answer.cost
            lastText = answer.text
            if answer.done {
                let msg = answer.text.replacingOccurrences(of: "DONE:", with: "").trimmingCharacters(in: .whitespaces)
                return Result(reply: msg.isEmpty ? "That's it." : msg, steps: step - 1, cost: cost, usage: total)
            }
            guard let tag = answer.tags.first(where: { $0.kind != .none }) else {
                return Result(reply: answer.text, steps: step, cost: cost, usage: total)
            }
            onStatus(answer.text)
            let target = await MainActor.run { Pointing.show(tag, toGlobal: toGlobal, display: display, hold: stepTimeout) }
            guard let rect = target else { return Result(reply: answer.text, steps: step, cost: cost, usage: total) }
            LaunchLog.shared.event("walkthrough.step", ["step": step, "text": answer.text, "label": tag.label])

            final class Flag: @unchecked Sendable { var skipped = false }
            let flag = Flag()
            let waiter = await MainActor.run { ClickWaiter() }
            let clicked = await waiter.wait(inside: rect, timeout: stepTimeout, cancelled: {
                let said = takeUserText().joined(separator: " ").lowercased()
                if said.contains("stop") || said.contains("cancel") || said.contains("never mind") { return true }
                if said.contains("next") || said.contains("skip") || said.contains("done") || said.contains("did it") {
                    flag.skipped = true
                    return true
                }
                return Guards.shared.isStopped
            })
            await MainActor.run { Pointing.clearHandler() }
            if !clicked && !flag.skipped {
                return Result(reply: Guards.shared.isStopped ? "Stopped." : "Walkthrough ended.", steps: step, cost: cost, usage: total)
            }
            history.append("Step \(step): \(answer.text) [\(tag.label)] — the user did it.")
            if Guards.shared.state == .pausedByUser { Guards.shared.resume() }
            try? await Task.sleep(nanoseconds: 700_000_000)   // let the UI react to the click
        }
        return Result(reply: lastText.isEmpty ? "That's as far as I can guide." : lastText, steps: maxSteps, cost: cost, usage: total)
    }
}
