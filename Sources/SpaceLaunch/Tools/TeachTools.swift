import AppKit

/// Skills the user taught by demonstration: list them, replay one, start/stop a teaching recording.
final class TeachTools: ToolProvider {
    let toolDefinitions: [JSON] = [
        customTool(
            name: "list_skills",
            description: "List the skills the user taught you by showing you (recorded workflows). Each has a name, inputs and a description. Prefer run_skill over doing the steps by hand when one fits the request.",
            properties: [
                "app": ["type": "string", "description": "Optional app name or bundle id to filter by."] as JSON,
            ],
            required: []),
        customTool(
            name: "run_skill",
            description: "Replay a taught skill: finds each recorded element again by its accessibility description (role, label, identifier, window) and clicks/types it, falling back to the recorded position. Much faster and more reliable than redoing the steps from screenshots. Returns a per-step log; if a step fails, finish the rest yourself, then check the result.",
            properties: [
                "name": ["type": "string", "description": "Skill name from list_skills."] as JSON,
                "inputs": ["type": "object", "additionalProperties": ["type": "string"] as JSON,
                           "description": "Values for the skill's inputs, e.g. {\"message\": \"on my way\"}."] as JSON,
            ],
            required: ["name"]),
        customTool(
            name: "teach_mode",
            description: "Start or stop learning a new skill by watching the user. action \"start\" when the user says \"watch me\", \"let me show you how to…\", \"learn this\": then finish your turn right away and tell them to do the task and say \"done teaching\" (or press ⌃⌥⌘T). action \"stop\" saves what was recorded as a skill.",
            properties: [
                "action": ["type": "string", "enum": ["start", "stop"]] as JSON,
                "name": ["type": "string", "description": "What the user is teaching, e.g. \"send the weekly report\"."] as JSON,
            ],
            required: ["action"]),
    ]

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && ["list_skills", "run_skill", "teach_mode"].contains(name)
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        switch name {
        case "list_skills":
            var skills = Skills.list()
            if let q = input.string("app")?.lowercased(), !q.isEmpty {
                skills = skills.filter { ($0.appName ?? "").lowercased().contains(q) || ($0.appBundleID ?? "").lowercased() == q }
            }
            if skills.isEmpty { return .ok("No skills yet. The user can teach one: “watch me” → do the task → “done teaching”.") }
            return .ok(skills.map { s in
                var line = "- " + s.oneLine
                if !s.inputs.isEmpty {
                    line += "\n  inputs: " + s.inputs.map { "\($0.name) (\($0.description)\($0.example.isEmpty ? "" : ", e.g. “\($0.example)”"))" }.joined(separator: "; ")
                }
                return line
            }.joined(separator: "\n"))

        case "run_skill":
            guard let n = input.string("name"), let skill = Skills.load(n) else {
                throw ToolError("No skill named “\(input.string("name") ?? "")”. Call list_skills.")
            }
            var inputs: [String: String] = [:]
            for (k, v) in (input["inputs"] as? JSON) ?? [:] { inputs[k] = (v as? String) ?? "\(v)" }
            LaunchLog.shared.event("skill.run", ["name": skill.name])
            let r = await SkillRunner().run(skill, inputs: inputs)
            LaunchLog.shared.event("skill.done", ["name": skill.name, "ok": r.ok])
            let verify = skill.verify.isEmpty ? "" : "\n\nHow to verify: \(skill.verify)"
            return r.ok ? .ok("Ran “\(skill.title)”.\n\(r.text)\(verify)\nLook at the screen to confirm.")
                        : ToolOutput(text: "Skill “\(skill.title)” stopped early.\n\(r.text)\n\nSteps:\n\(skill.stepsMarkdown)", isError: true)

        case "teach_mode":
            if input.string("action") == "stop" {
                guard TeachSession.shared.isRecording else { return .ok("Not recording.") }
                guard let s = await TeachSession.shared.finish() else { return .ok("Nothing was recorded.") }
                return .ok("Saved skill “\(s.title)” (\(s.name)) with \(s.replay.count) steps" + (s.inputs.isEmpty ? "." : ", inputs: \(s.inputNames.joined(separator: ", "))."))
            }
            let ok = await MainActor.run { TeachSession.shared.start(name: input.string("name")) }
            return ok ? .ok("Recording. Finish your turn now: tell the user to do the task and say “done teaching” (or press ⌃⌥⌘T). Don't act on the screen while recording.")
                      : .error("Couldn't start recording: Accessibility permission is needed for the event tap.")

        default:
            throw ToolError("Unknown tool \(name)")
        }
    }
}
