import AppKit
import CoreGraphics

// MARK: - Rules

/// Standard 5-field cron (minute hour day-of-month month day-of-week, 0 = Sunday), local time.
struct CronSpec: Equatable {
    let expr: String
    let minutes: Set<Int>, hours: Set<Int>, days: Set<Int>, months: Set<Int>, weekdays: Set<Int>
    let domStar: Bool, dowStar: Bool

    private static let monthNames = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12]
    private static let dayNames = ["sun": 0, "mon": 1, "tue": 2, "wed": 3, "thu": 4, "fri": 5, "sat": 6]

    init?(_ expr: String) {
        let f = expr.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard f.count == 5,
              let mi = Self.field(f[0], 0, 59, [:]), let h = Self.field(f[1], 0, 23, [:]),
              let d = Self.field(f[2], 1, 31, [:]), let mo = Self.field(f[3], 1, 12, Self.monthNames),
              var w = Self.field(f[4], 0, 7, Self.dayNames) else { return nil }
        if w.contains(7) { w.remove(7); w.insert(0) }
        self.expr = f.joined(separator: " ")
        minutes = mi; hours = h; days = d; months = mo; weekdays = w
        domStar = f[2] == "*" || f[2] == "?"
        dowStar = f[4] == "*" || f[4] == "?"
    }

    private static func field(_ s: String, _ lo: Int, _ hi: Int, _ names: [String: Int]) -> Set<Int>? {
        var out = Set<Int>()
        for part in s.split(separator: ",") {
            var range = String(part), step = 1
            if let slash = range.firstIndex(of: "/") {
                guard let st = Int(range[range.index(after: slash)...]), st > 0 else { return nil }
                step = st
                range = String(range[..<slash])
            }
            func val(_ t: String) -> Int? { Int(t) ?? names[String(t.prefix(3))] }
            var a = lo, b = hi
            if range == "*" || range == "?" {
            } else if let dash = range.firstIndex(of: "-") {
                guard let x = val(String(range[..<dash])), let y = val(String(range[range.index(after: dash)...])) else { return nil }
                a = x; b = y
            } else {
                guard let x = val(range) else { return nil }
                a = x; b = step > 1 ? hi : x
            }
            guard a >= lo, b <= hi, a <= b else { return nil }
            out.formUnion(stride(from: a, through: b, by: step))
        }
        return out.isEmpty ? nil : out
    }

    /// The first matching minute strictly after `date`.
    func next(after date: Date, calendar cal: Calendar = .current) -> Date? {
        guard var d = cal.date(bySetting: .second, value: 0, of: date) else { return nil }
        if d <= date { d = d.addingTimeInterval(60) }
        // Minute resolution with coarse skipping; bounded to ~5 years.
        let limit = date.addingTimeInterval(5 * 366 * 86400)
        while d < limit {
            let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: d)
            if !months.contains(c.month!) {
                d = cal.date(from: DateComponents(year: c.year, month: c.month! + 1, day: 1, hour: 0, minute: 0))!
                continue
            }
            let dom = days.contains(c.day!), dow = weekdays.contains(c.weekday! - 1)
            let dayOK = domStar && dowStar ? true : domStar ? dow : dowStar ? dom : (dom || dow)
            if !dayOK {
                d = cal.startOfDay(for: cal.date(byAdding: .day, value: 1, to: d)!)
                continue
            }
            if !hours.contains(c.hour!) {
                let base = cal.date(from: DateComponents(year: c.year, month: c.month, day: c.day, hour: c.hour, minute: 0))!
                d = base.addingTimeInterval(3600)
                continue
            }
            if !minutes.contains(c.minute!) { d = d.addingTimeInterval(60); continue }
            return d
        }
        return nil
    }
}

enum ScheduleRule: Codable, Equatable {
    case once(Date)
    case cron(String)
    /// Every `seconds`, counted from `anchor` (for intervals cron can't express, e.g. every 90 min).
    case interval(seconds: Double, anchor: Date)

    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .once(let d): return d > date ? d : nil
        case .cron(let e): return CronSpec(e)?.next(after: date, calendar: calendar)
        case .interval(let s, let anchor):
            guard s >= 60 else { return nil }
            if anchor > date { return anchor }
            let k = floor(date.timeIntervalSince(anchor) / s) + 1
            return anchor.addingTimeInterval(k * s)
        }
    }

    var isRecurring: Bool { if case .once = self { return false } else { return true } }
}

// MARK: - Natural language → rule

enum ScheduleParser {
    struct ParseError: Error, CustomStringConvertible { let description: String }

    /// Parses "every weekday at 9am", "in 10 minutes", "tomorrow 8:30", "0 9 * * 1-5",
    /// "2026-12-20T09:00", "every monday and friday at 6pm", "every 15 minutes", "at 5pm", …
    static func parse(_ raw: String, now: Date = Date(), calendar cal: Calendar = .current) throws -> ScheduleRule {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ParseError(description: "Empty time.") }
        if let d = isoDate(text, calendar: cal) {
            guard d > now else { throw ParseError(description: "That time (\(text)) is in the past.") }
            return .once(d)
        }
        if CronSpec(text) != nil { return .cron(CronSpec(text)!.expr) }

        var s = " " + text.lowercased()
            .replacingOccurrences(of: "a.m.", with: "am").replacingOccurrences(of: "p.m.", with: "pm")
            .replacingOccurrences(of: "[,!?]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression) + " "
        s = s.replacingOccurrences(of: " an hour", with: " 1 hour").replacingOccurrences(of: " a minute", with: " 1 minute")
            .replacingOccurrences(of: " a day", with: " 1 day").replacingOccurrences(of: " a week", with: " 1 week")
            .replacingOccurrences(of: " half 1 hour", with: " 30 minutes").replacingOccurrences(of: " half an hour", with: " 30 minutes")
            .replacingOccurrences(of: " a couple of ", with: " 2 ").replacingOccurrences(of: " a few ", with: " 3 ")

        // "in 10 minutes", "in 2 hours", "10 minutes from now"
        if let m = match(s, "(?: in | after )(\\d+(?:\\.\\d+)?) ?(seconds?|secs?|minutes?|mins?|m|hours?|hrs?|h|days?|weeks?)\\b")
            ?? match(s, " (\\d+(?:\\.\\d+)?) ?(seconds?|secs?|minutes?|mins?|hours?|hrs?|days?|weeks?) from now") {
            let n = Double(m[1])!
            let secs = n * unitSeconds(m[2])
            return .once(now.addingTimeInterval(max(secs, 1)))
        }

        let recurring = s.contains(" every ") || s.contains(" each ") || s.contains(" daily ") || s.contains(" hourly ")
            || s.contains(" weekdays ") || s.contains(" weekends ") || s.contains(" nightly ") || s.contains(" weekly ")
            || s.contains(" monthly ") || match(s, " (mondays|tuesdays|wednesdays|thursdays|fridays|saturdays|sundays) ") != nil
        let time = extractTime(s)

        if recurring {
            // every N minutes / hours
            if let m = match(s, " (?:every|each) (\\d+) ?(minutes?|mins?|hours?|hrs?)\\b") {
                let n = Int(m[1])!
                guard n > 0 else { throw ParseError(description: "Interval must be positive.") }
                if m[2].hasPrefix("m") {
                    if n < 60, 60 % n == 0 { return .cron(n == 1 ? "* * * * *" : "*/\(n) * * * *") }
                    return .interval(seconds: Double(n * 60), anchor: now.addingTimeInterval(Double(n * 60)))
                }
                if n < 24, 24 % n == 0 { return .cron(n == 1 ? "0 * * * *" : "0 */\(n) * * *") }
                return .interval(seconds: Double(n * 3600), anchor: now.addingTimeInterval(Double(n * 3600)))
            }
            if s.contains(" every minute ") { return .cron("* * * * *") }
            if s.contains(" every hour ") || s.contains(" hourly ") || s.contains(" each hour ") {
                return .cron("\(time?.minute ?? 0) * * * *")
            }
            // Day selection.
            var dow = "*", dom = "*"
            let days = weekdayList(s)
            if s.contains("weekday") { dow = "1-5" } else if s.contains("weekend") { dow = "0,6" } else if !days.isEmpty {
                dow = days.sorted().map(String.init).joined(separator: ",")
            } else if s.contains(" month") {
                let day = match(s, " (\\d{1,2})(?:st|nd|rd|th)\\b").flatMap { Int($0[1]) } ?? 1
                guard (1...31).contains(day) else { throw ParseError(description: "Bad day of month.") }
                dom = "\(day)"
            } else if s.contains(" week ") || s.contains(" weekly ") {
                dow = "\(cal.component(.weekday, from: now) - 1)"
            }
            let t = time ?? defaultTime(s) ?? (hour: 9, minute: 0)
            return .cron("\(t.minute) \(t.hour) \(dom) * \(dow)")
        }

        // One-off: a day word plus an optional time.
        var day: Date?
        if s.contains(" tomorrow ") || s.contains(" tmrw ") {
            day = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now))
        } else if s.contains(" today ") || s.contains(" tonight ") || s.contains(" this evening ") || s.contains(" this afternoon ") || s.contains(" this morning ") {
            day = cal.startOfDay(for: now)
        } else if let wd = weekdayList(s).first {
            let today = cal.component(.weekday, from: now) - 1
            var delta = (wd - today + 7) % 7
            if s.contains(" next ") && delta == 0 { delta = 7 }
            day = cal.date(byAdding: .day, value: delta, to: cal.startOfDay(for: now))
            // "friday at 9" when it's Friday 10:00 → next week.
            if delta == 0, let t = time ?? defaultTime(s),
               let at = cal.date(bySettingHour: t.hour, minute: t.minute, second: 0, of: day!), at <= now {
                day = cal.date(byAdding: .day, value: 7, to: day!)
            }
        } else if let md = monthDay(s, now: now, calendar: cal) {
            day = md
        }
        if let day {
            let t = time ?? defaultTime(s) ?? (hour: 9, minute: 0)
            guard let at = cal.date(bySettingHour: t.hour, minute: t.minute, second: 0, of: day) else {
                throw ParseError(description: "Couldn't build that time.")
            }
            guard at > now else { throw ParseError(description: "That time is already past today. Say “tomorrow …” or give a later time.") }
            return .once(at)
        }
        if let t = time {
            // Bare time: next occurrence.
            guard var at = cal.date(bySettingHour: t.hour, minute: t.minute, second: 0, of: now) else { throw ParseError(description: "Bad time.") }
            if at <= now { at = cal.date(byAdding: .day, value: 1, to: at)! }
            return .once(at)
        }
        throw ParseError(description: "Couldn't understand “\(raw)”. Try “every weekday at 9am”, “in 10 minutes”, “tomorrow 8:30”, a cron line like “0 9 * * 1-5”, or an ISO time.")
    }

    // MARK: pieces

    static func match(_ s: String, _ pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }

    static func unitSeconds(_ u: String) -> Double {
        if u.hasPrefix("s") { return 1 }
        if u.hasPrefix("m") { return 60 }
        if u.hasPrefix("h") { return 3600 }
        if u.hasPrefix("d") { return 86400 }
        if u.hasPrefix("w") { return 7 * 86400 }
        return 60
    }

    static let weekdayWords: [(String, Int)] = [
        ("sunday", 0), ("monday", 1), ("tuesday", 2), ("wednesday", 3), ("thursday", 4), ("friday", 5), ("saturday", 6),
        ("sun", 0), ("mon", 1), ("tues", 2), ("tue", 2), ("wed", 3), ("thurs", 4), ("thu", 4), ("fri", 5), ("sat", 6),
    ]

    static func weekdayList(_ s: String) -> [Int] {
        var out: [Int] = []
        for (w, n) in weekdayWords where match(s, "\\b\(w)s?\\b") != nil && !out.contains(n) { out.append(n) }
        return out
    }

    /// Time of day: "9am", "9:30 pm", "21:00", "at 7", "noon", "midnight", "8.30".
    static func extractTime(_ s: String) -> (hour: Int, minute: Int)? {
        if s.contains(" noon ") || s.contains(" midday ") { return (12, 0) }
        if s.contains(" midnight ") { return (0, 0) }
        let pm = s.contains(" tonight ") || s.contains(" evening ") || s.contains(" night ") || s.contains(" afternoon ")
        if let m = match(s, "\\b(\\d{1,2})(?:[:.](\\d{2}))? ?(am|pm)\\b") {
            var h = Int(m[1])!; let mi = Int(m[2]) ?? 0
            guard (1...12).contains(h), mi < 60 else { return nil }
            if m[3] == "pm", h < 12 { h += 12 }
            if m[3] == "am", h == 12 { h = 0 }
            return (h, mi)
        }
        if let m = match(s, "\\b(\\d{1,2})[:.](\\d{2})\\b"), match(s, "\\d{4}-\\d{2}") == nil {
            var h = Int(m[1])!; let mi = Int(m[2])!
            guard h < 24, mi < 60 else { return nil }
            if pm, h < 12 { h += 12 }
            return (h, mi)
        }
        if let m = match(s, " at (\\d{1,2})(?: o'?clock)?(?: |$)") {
            var h = Int(m[1])!
            guard h < 24 else { return nil }
            if pm, h < 12 { h += 12 }
            return (h, 0)
        }
        if let m = match(s, " (\\d{1,2}) o'?clock ") {
            var h = Int(m[1])!
            guard h < 24 else { return nil }
            if pm, h < 12 { h += 12 }
            return (h, 0)
        }
        return nil
    }

    /// Part-of-day defaults: morning 8:00, afternoon 14:00, evening 18:00, night/tonight 21:00.
    static func defaultTime(_ s: String) -> (hour: Int, minute: Int)? {
        if s.contains("morning") { return (8, 0) }
        if s.contains("afternoon") { return (14, 0) }
        if s.contains("evening") { return (18, 0) }
        if s.contains("night") { return (21, 0) }
        return nil
    }

    static let monthWords: [(String, Int)] = [
        ("january", 1), ("february", 2), ("march", 3), ("april", 4), ("may", 5), ("june", 6), ("july", 7),
        ("august", 8), ("september", 9), ("october", 10), ("november", 11), ("december", 12),
        ("jan", 1), ("feb", 2), ("mar", 3), ("apr", 4), ("jun", 6), ("jul", 7), ("aug", 8), ("sept", 9), ("sep", 9),
        ("oct", 10), ("nov", 11), ("dec", 12),
    ]

    /// "dec 25", "december 25th", "25 december" → the next such date.
    static func monthDay(_ s: String, now: Date, calendar cal: Calendar) -> Date? {
        for (w, mo) in monthWords {
            let day = match(s, "\\b\(w)\\.? (\\d{1,2})(?:st|nd|rd|th)?\\b").flatMap { Int($0[1]) }
                ?? match(s, "\\b(\\d{1,2})(?:st|nd|rd|th)? (?:of )?\(w)\\b").flatMap { Int($0[1]) }
            guard let day, (1...31).contains(day) else { continue }
            var year = cal.component(.year, from: now)
            if let y = match(s, "\\b(20\\d{2})\\b").flatMap({ Int($0[1]) }) { year = y }
            guard var d = cal.date(from: DateComponents(year: year, month: mo, day: day)) else { continue }
            if d < cal.startOfDay(for: now), match(s, "\\b20\\d{2}\\b") == nil {
                d = cal.date(from: DateComponents(year: year + 1, month: mo, day: day)) ?? d
            }
            return d
        }
        return nil
    }

    static func isoDate(_ s: String, calendar: Calendar) -> Date? {
        let iso = ISO8601DateFormatter()
        for opts: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            iso.formatOptions = opts
            if let d = iso.date(from: s) { return d }
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = calendar.timeZone
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    /// Human description of a rule ("every weekday at 9:00 AM").
    static func describe(_ rule: ScheduleRule) -> String {
        let tf = DateFormatter()
        tf.dateStyle = .medium; tf.timeStyle = .short
        switch rule {
        case .once(let d): return "once at \(tf.string(from: d))"
        case .interval(let s, _):
            return s.truncatingRemainder(dividingBy: 3600) == 0 ? "every \(Int(s / 3600)) hours" : "every \(Int(s / 60)) minutes"
        case .cron(let e):
            guard let c = CronSpec(e) else { return "cron \(e)" }
            let f = e.split(separator: " ").map(String.init)
            var dayText = "every day"
            if c.dowStar && !c.domStar { dayText = "monthly on day \(f[2])" }
            if !c.dowStar {
                if c.weekdays == [1, 2, 3, 4, 5] { dayText = "every weekday" } else if c.weekdays == [0, 6] { dayText = "every weekend day" } else {
                    let names = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
                    dayText = "every " + c.weekdays.sorted().map { names[$0] }.joined(separator: ", ")
                }
            }
            if c.hours.count == 1, c.minutes.count == 1, let h = c.hours.first, let m = c.minutes.first {
                let ap = h >= 12 ? "PM" : "AM"
                let h12 = h % 12 == 0 ? 12 : h % 12
                return "\(dayText) at \(h12):\(String(format: "%02d", m)) \(ap)"
            }
            if c.hours.count == 24, c.minutes.count == 1 { return "every hour at :\(String(format: "%02d", c.minutes.first!))" + (dayText == "every day" ? "" : " (\(dayText))") }
            return "cron \(e)"
        }
    }
}

// MARK: - Store + runner

struct ScheduledTask: Codable, Equatable {
    var id: String
    var task: String
    var when: String
    var rule: ScheduleRule
    var created: Date
    var nextFire: Date?
    var lastFired: Date?
    var runs: Int = 0
}

/// Runs scheduled tasks through `onFire` (the coordinator submits them to the agent) only when the
/// Mac is unlocked and the user has been idle ≥ `requiredIdleSeconds`; otherwise it retries on the
/// next tick. Runs missed while asleep fire once (not once per missed slot) when allowed again.
final class Scheduler: @unchecked Sendable {
    static let shared = Scheduler()

    /// Wired by the coordinator: submit the task text to the agent.
    var onFire: (String) -> Void = { _ in }
    /// Optional: true while the agent is busy (fires wait until it's free).
    var isBusy: () -> Bool = { false }

    // Injectable for tests.
    var now: () -> Date = { Date() }
    var isLocked: () -> Bool = { Guards.shared.screenIsLocked() }
    var idleSeconds: () -> Double = {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown,
                                    .flagsChanged, .scrollWheel, .leftMouseDragged]
        return types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
    }
    var requiredIdleSeconds: Double = 120
    var calendar: Calendar = .current

    let fileURL: URL
    private let lock = NSLock()
    private var items: [ScheduledTask] = []
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    init(fileURL: URL = AppPaths.support.appendingPathComponent("schedules.json")) {
        self.fileURL = fileURL
        load()
    }

    // MARK: lifecycle

    /// Starts the 20 s tick plus wake/unlock checks. Call once at launch.
    func start() {
        guard timer == nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.tick() }
            self.timer?.tolerance = 5
            let ws = NSWorkspace.shared.notificationCenter
            self.observers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                LaunchLog.shared.event("schedule.wake")
                self?.tick()
            })
            self.observers.append(DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.tick() })
            self.tick()
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o); DistributedNotificationCenter.default().removeObserver(o) }
        observers = []
    }

    // MARK: API

    @discardableResult
    func add(task: String, when: String) throws -> ScheduledTask {
        let rule = try ScheduleParser.parse(when, now: now(), calendar: calendar)
        guard let next = rule.next(after: now(), calendar: calendar) else {
            throw ScheduleParser.ParseError(description: "That schedule never fires.")
        }
        let item = ScheduledTask(id: Self.newID(), task: task, when: when, rule: rule, created: now(), nextFire: next)
        lock.withLock { items.append(item) }
        save()
        LaunchLog.shared.event("schedule.add", ["id": item.id, "rule": ScheduleParser.describe(rule)])
        return item
    }

    var all: [ScheduledTask] { lock.withLock { items } }

    @discardableResult
    func cancel(_ idOrText: String) -> ScheduledTask? {
        let q = idOrText.lowercased().trimmingCharacters(in: .whitespaces)
        let removed: ScheduledTask? = lock.withLock {
            guard let i = items.firstIndex(where: { $0.id.lowercased() == q })
                    ?? items.firstIndex(where: { !q.isEmpty && $0.task.lowercased().contains(q) }) else { return nil }
            return items.remove(at: i)
        }
        if removed != nil { save() }
        return removed
    }

    func removeAll() { lock.withLock { items = [] }; save() }

    /// Checks due tasks. Fires at most one per tick (they'd queue behind each other anyway).
    func tick() {
        let t = now()
        let due: ScheduledTask? = lock.withLock {
            items.filter { ($0.nextFire ?? .distantFuture) <= t }.min { $0.nextFire! < $1.nextFire! }
        }
        guard let item = due else { return }
        if isLocked() { log(item, "deferred", "locked"); return }
        let idle = idleSeconds()
        if idle < requiredIdleSeconds { log(item, "deferred", "user active (\(Int(idle)) s idle)"); return }
        if isBusy() { log(item, "deferred", "agent busy"); return }
        lock.withLock {
            guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[i].lastFired = t
            items[i].runs += 1
            // Missed slots collapse into this one run: next fire is computed from now.
            items[i].nextFire = items[i].rule.next(after: t, calendar: calendar)
            if items[i].nextFire == nil { items.remove(at: i) }
        }
        save()
        LaunchLog.shared.event("schedule.fire", ["id": item.id, "late_s": Int(t.timeIntervalSince(item.nextFire ?? t))])
        let task = item.task
        DispatchQueue.main.async { self.onFire(task) }
    }

    /// Lines for list_schedules.
    func listText() -> String {
        let df = DateFormatter()
        df.dateStyle = .medium; df.timeStyle = .short
        let list = all.sorted { ($0.nextFire ?? .distantFuture) < ($1.nextFire ?? .distantFuture) }
        if list.isEmpty { return "No scheduled tasks." }
        return list.map { s in
            "\(s.id): “\(s.task)” — \(ScheduleParser.describe(s.rule)); next \(s.nextFire.map { df.string(from: $0) } ?? "never")"
                + (s.runs > 0 ? "; ran \(s.runs)×" : "")
        }.joined(separator: "\n")
    }

    // MARK: persistence

    private func log(_ item: ScheduledTask, _ kind: String, _ why: String) {
        LaunchLog.shared.event("schedule.\(kind)", ["id": item.id, "why": why])
    }

    static func newID() -> String { "s" + String(UUID().uuidString.prefix(6)).lowercased() }

    func save() {
        let snapshot = lock.withLock { items }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(snapshot) { try? d.write(to: fileURL, options: .atomic) }
    }

    func load() {
        guard let d = try? Data(contentsOf: fileURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let loaded = (try? dec.decode([ScheduledTask].self, from: d)) ?? []
        lock.withLock { items = loaded }
    }
}
