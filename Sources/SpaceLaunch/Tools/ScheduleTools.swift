import Foundation

/// Scheduled tasks ("every weekday at 9am read me my calendar").
final class ScheduleTools: ToolProvider {
    private let scheduler: Scheduler
    init(scheduler: Scheduler = .shared) { self.scheduler = scheduler }

    let toolDefinitions: [JSON] = [
        customTool(
            name: "schedule_task",
            description: "Schedule a task to run later or repeatedly, as if the user asked for it then. It runs when the Mac is unlocked and the user has been idle 2 minutes (missed runs while asleep run once on wake). Write the task as a complete, self-contained request.",
            properties: [
                "task": ["type": "string", "description": "The request to run, e.g. \"Read me today's calendar\"."] as JSON,
                "when": ["type": "string", "description": "Natural (\"every weekday at 9am\", \"in 10 minutes\", \"tomorrow 8:30\", \"every monday and friday at 6pm\", \"every 30 minutes\", \"at 5pm\"), a 5-field cron line (\"0 9 * * 1-5\"), or an ISO time (\"2026-12-20T09:00\")."] as JSON,
            ],
            required: ["task", "when"]),
        customTool(
            name: "list_schedules",
            description: "List scheduled tasks with their ids and next run times.",
            properties: [:],
            required: []),
        customTool(
            name: "cancel_schedule",
            description: "Cancel a scheduled task by id (from list_schedules) or by words from its task text.",
            properties: ["id": ["type": "string"] as JSON],
            required: ["id"]),
    ]

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && ["schedule_task", "list_schedules", "cancel_schedule"].contains(name)
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        switch name {
        case "schedule_task":
            guard let task = input.string("task"), !task.isEmpty, let when = input.string("when"), !when.isEmpty else {
                throw ToolError("schedule_task needs task and when.")
            }
            do {
                let s = try scheduler.add(task: task, when: when)
                let df = DateFormatter()
                df.dateStyle = .full; df.timeStyle = .short
                return .ok("Scheduled \(s.id): “\(task)” — \(ScheduleParser.describe(s.rule)). Next run: \(s.nextFire.map { df.string(from: $0) } ?? "?").")
            } catch let e as ScheduleParser.ParseError {
                throw ToolError(e.description)
            }
        case "list_schedules":
            return .ok(scheduler.listText())
        case "cancel_schedule":
            guard let id = input.string("id"), let s = scheduler.cancel(id) else {
                throw ToolError("No schedule matches “\(input.string("id") ?? "")”.\n\(scheduler.listText())")
            }
            return .ok("Cancelled \(s.id): “\(s.task)”.")
        default:
            throw ToolError("Unknown tool \(name)")
        }
    }
}
