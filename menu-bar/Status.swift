import Foundation

/// What one look at the worker monitor's latest.json proves. Pure: no files, clocks or UI.
enum Health: String, CaseIterable {
    /// A fresh scan with at least one Drex answer in force and no fallback.
    case drex
    /// A fresh scan that found no workers.
    case idle
    /// A fresh scan where no worker needed or reached a Drex assessment.
    case waiting
    /// A fresh scan by a monitor that is not set to use Drex.
    case local
    /// A fresh scan where Drex failed for at least one worker.
    case fallback
    /// The last scan is too old to trust.
    case stale
    /// The report is missing, damaged or dated in the future.
    case unavailable
}

/// Drex's view of a task. An unknown label counts as unclear, never as progress.
enum Progress: String, CaseIterable {
    case advancing, waiting, looping, blocked, unclear
}

/// The monitor's signal codes, most urgent first. A new code counts as other, and its text is never shown.
enum Signal: String, CaseIterable {
    case waitingInput = "waiting_input", investigate, handoff, repeated = "repeat", duplicate
    case checkCommand = "check_command", backgroundMissing = "background_missing", backgroundSlow = "background_slow"
    case leadCommand = "lead_command", quiet, other
}

/// When the monitor plans to ask Drex about a task again.
enum DrexCheck: Equatable {
    case at(Date)
    /// Drex failed, and the monitor asks again at this time.
    case retry(Date)
    /// The last scan ran out of time. The task goes first in the next one.
    case nextScan
    /// A fixed rule decides, so Drex is not asked while the rule applies.
    case notPlanned
    /// The monitor is not set to use Drex.
    case off
    /// The report holds an impossible time.
    case unknown
}

/// One T3 thread in a fresh scan.
struct MonitoredTask: Equatable {
    /// Safe to show. Equal titles are numbered.
    var title: String
    /// A subagent of another thread.
    let isWorker: Bool
    let signal: Signal?
    /// Nil unless Drex made the current decision.
    let progress: Progress?
    /// Why Drex has no view. Nil when it has one.
    let withoutDrex: String?
    /// Commands that T3 has not marked as finished. They may no longer be running.
    let openCommands: Int
    let lastActive: Date
    let checked: Date
    let drexCheck: DrexCheck
    /// The wait in seconds that Drex itself chose. Nil for any other decision or a doubtful value.
    let interval: Int?
}

struct Status: Equatable {
    var health: Health
    /// Nil unless the scan is fresh.
    var workers: Int?
    var fallbacks = 0
    /// When the monitor wrote the report.
    var scanned: Date?
    /// When Drex last really answered. Reused answers keep their original time.
    var lastDrex: Date?
    var lastFallback: Date?

    // Everything below is empty unless the scan is fresh.
    var model: String?
    /// The earliest time to ask Drex, retries included. A deferred task is always due.
    var nextDue: Date?
    /// Tasks that need attention come first.
    var tasks: [MonitoredTask] = []
}

private struct Row: Decodable {
    struct Judgment: Decodable {
        let progress: String
        let seconds: Int?
    }
    let name: String?
    let parent: String?
    let run: String?
    let quiet: Int
    let model: String
    let code: String
    let pending: Int
    /// 1 while the task waits for background work. Older reports omit it.
    let background: Int?
    /// 1 while an idle lead has left a command open. Older reports omit it.
    let lead_wait: Int?
    let due: Int
    let judgment: Judgment
    let provider: String
    let source: String
    let observed: Int
    let checked: Int

    var task: MonitoredTask {
        func date(_ seconds: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
        let withoutDrex: String? = switch source {
        case "drex": nil
        case "fallback" where provider == "drex": "Drex did not answer"
        case "deferred" where provider == "drex": "Drex check delayed"
        case "rule" where background == 1 && code.isEmpty: "Waiting for background work"
        case "rule" where lead_wait == 1 && code.isEmpty: "Turn ended"
        default: "Not checked by Drex"
        }
        let drexCheck: DrexCheck = switch source {
        case _ where provider != "drex": .off
        case "drex": dueTime.map { .at(date($0)) } ?? .unknown
        case "fallback": dueTime.map { .retry(date($0)) } ?? .unknown
        case "deferred": .nextScan
        default: .notPlanned
        }
        return MonitoredTask(
            title: clean(name ?? ""), isWorker: !(parent ?? "").isEmpty,
            signal: code.isEmpty ? nil : Signal(rawValue: code) ?? .other,
            progress: source == "drex" ? Progress(rawValue: judgment.progress) ?? .unclear : nil,
            withoutDrex: withoutDrex, openCommands: pending,
            lastActive: date(observed - quiet), checked: date(checked), drexCheck: drexCheck, interval: interval)
    }

    var interval: Int? {
        guard source == "drex", let seconds = judgment.seconds, drexIntervals.contains(seconds),
              checked + seconds == due else { return nil }
        return seconds
    }

    /// Nil when the due time breaks the monitor's own limits.
    var dueTime: Int? {
        if source == "deferred" { return observed }
        return due >= checked && due <= checked + longestReuse ? due : nil
    }
}

/// The monitor scans every 15 seconds. Its report is stale after a minute, as in `lookout`.
let staleAfter: TimeInterval = 60
/// Allowed gap between the start of a scan and its report, for slow assessments.
private let scanTime: TimeInterval = 30
/// Allowed clock error before a time counts as being in the future.
private let clockSlack: TimeInterval = 5
/// The monitor never reuses an answer for longer than this many seconds.
private let longestReuse = 315
/// The only waits that Drex can choose, in seconds.
private let drexIntervals: Set = [15, 30, 45, 75, 120, 195, 315]

/// Pass the previous result's `lastDrex` back in to keep it while no workers are running.
func assess(data: Data?, modified: Date?, now: Date, lastDrex remembered: Date? = nil) -> Status {
    let latest = now.addingTimeInterval(clockSlack)
    let known = remembered.flatMap { $0 <= latest ? $0 : nil }
    guard let data, let modified, modified <= latest,
          let rows = try? JSONDecoder().decode([Row].self, from: data),
          rows.allSatisfy({ valid($0, latest: latest) })
    else { return Status(health: .unavailable, lastDrex: known) }

    func date(_ seconds: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
    func newest(_ rows: [Row]) -> Date? { rows.map(\.checked).max().map(date) }
    let answered = rows.filter { $0.source == "drex" }
    let failed = rows.filter { $0.source == "fallback" && $0.provider == "drex" }
    var status = Status(health: .stale, scanned: modified)
    status.lastDrex = [known, newest(answered)].compactMap { $0 }.max()

    // A copied or touched file has a new date but old rows.
    let oldest = rows.map(\.observed).min().map(date)
    guard now.timeIntervalSince(modified) <= staleAfter,
          now.timeIntervalSince(oldest ?? now) <= staleAfter + scanTime
    else { return status }

    status.workers = rows.count
    status.fallbacks = failed.count
    status.lastFallback = newest(failed)
    status.model = rows.first { $0.provider == "drex" }.map { printable($0.model) }
    status.nextDue = rows.filter { $0.provider == "drex" && $0.source != "rule" }.compactMap(\.dueTime).min().map(date)
    status.tasks = ordered(rows)
    if rows.isEmpty { status.health = .idle }
    else if !failed.isEmpty { status.health = .fallback }
    else if !answered.isEmpty { status.health = .drex }
    else if rows.contains(where: { $0.provider != "drex" }) { status.health = .local }
    else { status.health = .waiting }
    return status
}

/// A fixed order for equal reports, so that rows do not jump while the menu is open.
private func ordered(_ rows: [Row]) -> [MonitoredTask] {
    // Number equal titles by run first, so that a change of urgency does not renumber them.
    var tasks = rows.map { (task: $0.task, run: $0.run ?? "") }
        .sorted { ($0.task.title, $0.run) < ($1.task.title, $1.run) }
        .map(\.task)
    let uses = Dictionary(grouping: tasks, by: \.title).mapValues(\.count)
    var numbers: [String: Int] = [:]
    for index in tasks.indices {
        let title = tasks[index].title
        guard uses[title, default: 1] > 1 else { continue }
        // A real title may already include a number. Reserve those names too.
        var number = numbers[title, default: 0]
        repeat {
            number += 1
            tasks[index].title = "\(title) (\(number))"
        } while uses[tasks[index].title] != nil
        numbers[title] = number
    }
    func rank(_ entry: (offset: Int, element: MonitoredTask)) -> (Int, Int, Int) {
        (entry.element.urgency, entry.element.isWorker ? 1 : 0, entry.offset)
    }
    return tasks.enumerated().sorted { rank($0) < rank($1) }.map(\.element)
}

/// Makes a task name safe for one line of the menu. Names can come from anywhere.
private func clean(_ name: String) -> String {
    let limit = 140
    var kept = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
        // These two join emoji. Every other invisible or direction-changing character goes.
        let joiner = scalar.value == 0x200D || scalar.value == 0xFE0F
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator: kept.append(" ")
        case .format, .privateUse, .surrogate, .unassigned: if joiner { kept.append(scalar) }
        default: if joiner || !scalar.properties.isDefaultIgnorableCodePoint { kept.append(scalar) }
        }
    }
    let words = String(kept).split(separator: " ").joined(separator: " ")
    guard words.unicodeScalars.contains(where: { ![0x20, 0x200D, 0xFE0F, 0x2800].contains($0.value) })
    else { return "Untitled task" }
    guard words.unicodeScalars.count > limit else { return words }
    // Cut between whole characters, so that an emoji never splits.
    var cut = "", size = 0
    for character in words {
        size += character.unicodeScalars.count
        guard size <= limit else { break }
        cut.append(character)
    }
    // One "character" can be longer than the limit when marks pile up on it.
    return (cut.isEmpty ? "Untitled task" : cut) + "…"
}

/// Only a short plain model name passes.
private func printable(_ model: String) -> String {
    let plain = model.utf8.allSatisfy { byte in
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"): return true
        default: return false
        }
    }
    return plain && (1...40).contains(model.utf8.count) ? model : "unrecognized name"
}

private func valid(_ row: Row, latest: Date) -> Bool {
    let times = 1...253_402_300_799
    guard times.contains(row.checked), times.contains(row.observed),
          row.checked <= row.observed, row.observed - row.checked <= longestReuse,
          (0...1_000_000).contains(row.pending), (0...times.upperBound).contains(row.quiet),
          TimeInterval(row.observed) <= latest.timeIntervalSince1970
    else { return false }
    switch row.source {
    case "drex": return row.provider == "drex"
    case "local": return row.provider == "local"
    case "rule", "deferred", "fallback": return ["local", "drex"].contains(row.provider) || row.provider.hasPrefix("/")
    default: return row.source.hasPrefix("/") && row.source == row.provider
    }
}

// MARK: - Worktree cleanup

/// What the menu says about the saved worktree cleanup report.
struct CleanupStatus: Equatable {
    /// Beside the menu item. Nil when there is nothing to say.
    let badge: String?
    /// The tooltip.
    let explanation: String
}

private struct CleanupSummary: Decodable {
    let now: Int
    let complete: Bool
    let visibleCount: Int
}

/// The cleanup check runs every five minutes. Its report is stale after eleven minutes, as in `lookout`.
private let cleanupStaleAfter: TimeInterval = 660

func assessCleanup(data: Data?, now: Date) -> CleanupStatus {
    guard let data else { return CleanupStatus(badge: nil, explanation: "Lookout has no readable worktree cleanup report.") }
    guard let report = try? JSONDecoder().decode(CleanupSummary.self, from: data),
          report.visibleCount >= 0, (1...253_402_300_799).contains(report.now),
          TimeInterval(report.now) <= now.addingTimeInterval(clockSlack).timeIntervalSince1970
    else { return CleanupStatus(badge: "unavailable", explanation: "The worktree cleanup report is not valid.") }
    let waiting = report.visibleCount == 0 ? nil : "\(report.visibleCount) waiting"
    let found = report.visibleCount == 0 ? "No worktrees were waiting for cleanup"
        : count(report.visibleCount, "worktree") + (report.visibleCount == 1 ? " was" : " were") + " waiting for cleanup"
    let age = now.timeIntervalSince1970 - TimeInterval(report.now)
    func doubt(_ mark: String, _ reason: String) -> CleanupStatus {
        CleanupStatus(badge: [waiting, mark].compactMap { $0 }.joined(separator: " · "), explanation: found + ". " + reason)
    }
    if age > cleanupStaleAfter { return doubt("out of date", "The last check was \(distance(age)) ago.") }
    if !report.complete { return doubt("check incomplete", "The last check could not finish, so this can be out of date.") }
    return CleanupStatus(badge: waiting, explanation: found + " at the last check.")
}

// MARK: - Wording

extension Status {
    var headline: String {
        switch health {
        case .drex: return "Using Nace Drex decisions"
        case .idle: return "Watching, no active tasks"
        case .waiting: return "Watching, no Drex answers in use"
        case .local: return "Watching without Drex"
        case .fallback:
            guard let lastDrex, let lastFallback, lastDrex >= lastFallback else {
                return "Drex unavailable at last check"
            }
            return lastDrex > lastFallback
                ? "Drex answered again after a fallback"
                : "Drex answered for some tasks"
        case .stale: return "Worker monitor has not updated recently"
        case .unavailable: return "Worker monitor status unavailable"
        }
    }

    /// One line under the headline. Also the tooltip.
    func summary(_ times: TimeText) -> String {
        let scan = scanned.map(times.stamp) ?? "unknown"
        guard let workers, workers > 0 else { return "Last scan: " + scan }
        return "\(count(workers, "task")), last scan: " + scan
    }

    func decisions(_ times: TimeText) -> [Line] {
        var lines: [Line] = []
        if let model { lines.append(Line("Drex model", model)) }
        else if health == .idle { lines.append(Line("Drex model", "Unknown while idle")) }
        lines.append(Line("Last Drex answer", lastDrex.map(times.stamp) ?? "None since this icon started"))
        if let lastFallback { lines.append(Line("Last Drex failure", times.stamp(lastFallback))) }
        if let nextDue { lines.append(Line("Next Drex check", nextDue <= times.now ? "Due now" : times.stamp(nextDue))) }
        let choices = intervals.sorted { $0.key < $1.key }.map { "\($0.value) at \($0.key)s" }
        for start in stride(from: 0, to: choices.count, by: 4) {
            let part = choices[start..<min(start + 4, choices.count)].joined(separator: " · ")
            lines.append(Line(start == 0 ? "Drex intervals" : "", part))
        }
        return lines
    }

    /// How many tasks have each interval that Drex chose.
    var intervals: [Int: Int] {
        tasks.compactMap(\.interval).reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    /// Bound the number of native views for large reports. The menu scrolls within this limit.
    static let taskLimit = 200
    var visibleTasks: [MonitoredTask] { Array(tasks.prefix(Self.taskLimit)) }
    var hiddenTasks: String? {
        let hidden = tasks.dropFirst(Self.taskLimit)
        let urgent = hidden.count(where: \.needsAttention)
        guard !hidden.isEmpty else { return nil }
        let more = "\(hidden.count) more \(hidden.count == 1 ? "task" : "tasks")"
        return urgent == 0 ? more : more + ", \(urgent) \(urgent == 1 ? "needs" : "need") attention"
    }
}

extension MonitoredTask {
    var role: String { isWorker ? "Worker" : "Main" }
    var needsAttention: Bool { signal != nil || progress == .looping || progress == .blocked }

    /// Signals in their own order, then a doubtful Drex view, then the rest.
    fileprivate var urgency: Int {
        let signals = Signal.allCases
        if let signal { return signals.firstIndex(of: signal) ?? signals.count }
        return needsAttention ? signals.count : signals.count + 1
    }

    private var view: String {
        switch progress {
        case .advancing: return "Making progress"
        case .waiting: return "Waiting"
        case .looping: return "May be repeating itself"
        case .blocked: return "May be blocked"
        case .unclear: return "Not enough evidence"
        case nil: return withoutDrex ?? "Not checked by Drex"
        }
    }

    /// The short second line: the reason for attention, Drex's view, open commands and last activity.
    func state(now: Date) -> String {
        let open = count(openCommands, "open command")
        var parts: [String] = []
        switch signal {
        case .waitingInput: parts = ["Needs your input"]
        case .investigate:
            parts = [progress == .looping ? "Likely repeating itself" : progress == .blocked ? "Likely blocked" : "Likely stuck"]
        case .handoff: parts = ["Finished with \(open)"]
        case .repeated: parts = ["Repeating a command"]
        case .duplicate: parts = ["Duplicate command"]
        case .checkCommand: parts = ["\(open), no update for 2+ min"]
        case .backgroundMissing: parts = ["Check background result"]
        case .backgroundSlow: parts = ["Background wait over an hour"]
        case .leadCommand: parts = ["Turn ended, \(open) quiet for 15+ min"]
        case .quiet: parts = ["Unusually quiet"]
        case .other: parts = ["Flagged by the monitor"]
        case nil: parts = [view]
        }
        // Beside a signal, only a definite Drex view or a failure adds something.
        let settled = signal == nil || signal == .investigate || signal == .waitingInput || signal == .handoff
            || signal == .backgroundMissing || signal == .backgroundSlow || signal == .leadCommand
        if !settled, progress != .unclear { parts.append(view) }
        if openCommands > 0, signal != .handoff, signal != .checkCommand, signal != .leadCommand { parts.append(open) }
        parts.append("active \(distance(max(0, now.timeIntervalSince(lastActive)))) ago")
        return parts.joined(separator: " · ")
    }

    /// The countdown to the next check, in a few words.
    func nextCheck(now: Date) -> String {
        switch drexCheck {
        case .at(let due): return "Drex " + countdown(due, now: now)
        case .retry(let due): return "Drex retry " + countdown(due, now: now)
        case .nextScan: return "Drex next scan"
        case .notPlanned: return "No Drex check"
        case .off: return "Not using Drex"
        case .unknown: return "Drex time unknown"
        }
    }

    /// The text beside the role: the wait that Drex chose, then the countdown.
    func checkSummary(now: Date) -> String {
        guard let interval, case .at(let due) = drexCheck else { return nextCheck(now: now) }
        return "Drex chose \(interval)s · " + countdown(due, now: now)
    }

    private func countdown(_ due: Date, now: Date) -> String {
        let left = Int(due.timeIntervalSince(now).rounded(.up))
        if left <= 0 { return "due now" }
        return left < 60 ? "in \(left)s" : "in \(left / 60)m \(left % 60)s"
    }

    private func nextCheckInFull(_ times: TimeText) -> String {
        func plan(_ name: String, _ due: Date) -> String {
            due <= times.now
                ? "\(name): due since \(times.stamp(due)), waiting for the next scan."
                : "\(name): \(times.stamp(due)), or sooner if the task's signal changes."
        }
        switch drexCheck {
        case .at(let due): return plan("Next Drex check", due)
        case .retry(let due): return plan("Drex retry", due)
        case .nextScan: return "Next Drex check: next scan. The last scan ran out of time."
        case .notPlanned: return "Next Drex check: none planned while a fixed rule applies."
        case .off: return "Next Drex check: none. The monitor is not using Drex."
        case .unknown: return "Next Drex check: unknown. The report has an invalid time."
        }
    }

    /// The full title and state, for the tooltip and VoiceOver.
    func explanation(_ times: TimeText) -> String {
        var lines = [title, (isWorker ? "Worker" : "Main thread") + ": " + state(now: times.now)]
        if progress != nil {
            lines.append("Drex: \(view), checked \(times.stamp(checked))")
        }
        if let interval { lines.append("Interval Drex chose: \(interval) sec.") }
        lines.append(nextCheckInFull(times))
        if progress == .unclear { lines.append("Drex couldn't judge progress. The evidence was limited, outdated or conflicting.") }
        if openCommands > 0 { lines.append("Open means that T3 has not marked a command as finished. It may no longer be running.") }
        return lines.joined(separator: "\n")
    }
}

/// An empty label continues the line above.
struct Line: Equatable {
    let label: String
    let value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }
}

private func count(_ number: Int, _ noun: String) -> String { "\(number) \(noun)\(number == 1 ? "" : "s")" }

private func distance(_ gap: TimeInterval) -> String {
    let size = Int(abs(gap.rounded(.down)))
    switch size {
    case ..<60: return "\(size) sec"
    case ..<3600: return "\(size / 60) min"
    case ..<86400: return "\(size / 3600) hr"
    default: return size < 172_800 ? "1 day" : "\(size / 86400) days"
    }
}

/// Writes the times of one refresh. DateFormatter is slow to make, so all rows share at most two.
/// Make a new one for each refresh: it keeps the clock, time zone and locale settings it started with.
final class TimeText {
    let now: Date
    private let calendar: Calendar
    private let locale: Locale
    private lazy var today = formatter(.none)
    private lazy var otherDay = formatter(.short)

    init(now: Date, timeZone: TimeZone = .current, locale: Locale = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.now = now
        self.calendar = calendar
        self.locale = locale
    }

    /// The actual time plus its distance from now, with the date when it is not today.
    func stamp(_ date: Date) -> String {
        let formatter = calendar.isDate(date, inSameDayAs: now) ? today : otherDay
        let gap = now.timeIntervalSince(date)
        let words = distance(gap)
        return "\(formatter.string(from: date)) (\(gap < 0 ? "in \(words)" : "\(words) ago"))"
    }

    private func formatter(_ dateStyle: DateFormatter.Style) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = dateStyle
        formatter.timeStyle = .medium
        return formatter
    }
}
