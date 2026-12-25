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

/// Who made a worker's current decision. The raw value is the menu wording.
enum Decider: String, CaseIterable {
    case drex = "Drex", fallback, rule, local, adapter = "other model", deferred
}

/// Drex's view of a worker. An unknown label counts as unclear, never as progress.
enum Progress: String, CaseIterable {
    case advancing, waiting, looping, blocked, unclear
}

/// The monitor's signal codes, most urgent first. A new code counts as other, and its text is never shown.
enum Signal: String, CaseIterable {
    case waitingInput = "waiting_input", investigate, handoff, repeated = "repeat", duplicate
    case checkCommand = "check_command", quiet, other

    var label: String {
        switch self {
        case .waitingInput: return "waiting for input"
        case .investigate: return "may be stuck"
        case .handoff: return "done, commands still open"
        case .repeated: return "repeating a command"
        case .duplicate: return "same command as another"
        case .checkCommand: return "command silent 2+ min"
        case .quiet: return "quiet 3+ min"
        case .other: return "other"
        }
    }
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
    /// The earliest due time. A deferred worker is always due.
    var nextDue: Date?
    var deciders: [Decider: Int] = [:]
    /// Drex answers only.
    var progress: [Progress: Int] = [:]
    var signals: [Signal: Int] = [:]
    var pending = 0
}

private struct Row: Decodable {
    struct Judgment: Decodable { let progress: String }
    let model: String
    let code: String
    let pending: Int
    let due: Int
    let judgment: Judgment
    let provider: String
    let source: String
    let observed: Int
    let checked: Int

    var decider: Decider {
        switch source {
        case "drex": return .drex
        case "fallback": return .fallback
        case "rule": return .rule
        case "local": return .local
        case "deferred": return .deferred
        default: return .adapter
        }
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
    func count<Key: Hashable>(_ keys: [Key]) -> [Key: Int] { keys.reduce(into: [:]) { $0[$1, default: 0] += 1 } }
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
    status.nextDue = rows.compactMap(\.dueTime).min().map(date)
    status.deciders = count(rows.map(\.decider))
    status.progress = count(answered.map { Progress(rawValue: $0.judgment.progress) ?? .unclear })
    status.signals = count(rows.filter { !$0.code.isEmpty }.map { Signal(rawValue: $0.code) ?? .other })
    status.pending = rows.reduce(0) { $0 + $1.pending }
    if rows.isEmpty { status.health = .idle }
    else if !failed.isEmpty { status.health = .fallback }
    else if !answered.isEmpty { status.health = .drex }
    else if rows.contains(where: { $0.provider != "drex" }) { status.health = .local }
    else { status.health = .waiting }
    return status
}

/// The model name is the only report text in the menu, so only a short plain name passes.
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
          (0...1_000_000).contains(row.pending),
          TimeInterval(row.observed) <= latest.timeIntervalSince1970
    else { return false }
    switch row.source {
    case "drex": return row.provider == "drex"
    case "local": return row.provider == "local"
    case "rule", "deferred", "fallback": return !row.provider.isEmpty
    default: return row.source.hasPrefix("/") && row.source == row.provider
    }
}

// MARK: - Wording

extension Status {
    var headline: String {
        switch health {
        case .drex: return "Using Nace Drex decisions"
        case .idle: return "Watching, no active workers"
        case .waiting: return "Watching, no Drex answers in use"
        case .local: return "Watching without Drex"
        case .fallback:
            guard let lastDrex, let lastFallback, lastDrex >= lastFallback else {
                return "Drex unavailable at last check"
            }
            return lastDrex > lastFallback
                ? "Drex answered again after a fallback"
                : "Drex answered for some workers"
        case .stale: return "Worker monitor has not updated recently"
        case .unavailable: return "Worker monitor status unavailable"
        }
    }

    /// One line under the headline. Also the tooltip.
    func summary(now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        let scan = scanned.map { stamp($0, now: now, timeZone: timeZone, locale: locale) } ?? "unknown"
        guard let workers, workers > 0 else { return "Last scan: " + scan }
        return "\(workers) \(workers == 1 ? "worker" : "workers"), last scan: " + scan
    }

    /// The menu below the summary. The number of lines has a fixed limit, whatever the report holds.
    func sections(now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> [Section] {
        func time(_ date: Date) -> String { stamp(date, now: now, timeZone: timeZone, locale: locale) }
        var decisions: [Line] = []
        if let model { decisions.append(Line("Drex model", model)) }
        else if health == .idle { decisions.append(Line("Drex model", "Unknown while idle")) }
        decisions.append(Line("Last Drex answer", lastDrex.map(time) ?? "None since this icon started"))
        if let lastFallback { decisions.append(Line("Last Drex failure", time(lastFallback))) }
        if let nextDue { decisions.append(Line("Next decision", nextDue <= now ? "Due now" : time(nextDue))) }
        decisions += list("By source", Decider.allCases.map { ($0.rawValue, deciders[$0] ?? 0) }, perLine: 3)
        guard workers != nil else { return [Section(title: "Decisions", lines: decisions)] }

        var activity = list("Drex progress", Progress.allCases.map { ($0.rawValue, progress[$0] ?? 0) }, perLine: 3)
        activity.append(Line("Pending commands", pending == 0 ? "None" : "\(pending)"))
        let raised = list("Signals", Signal.allCases.map { ($0.label, signals[$0] ?? 0) }, perLine: 1)
        activity += raised.isEmpty ? [Line("Signals", "None")] : raised
        return [Section(title: "Decisions", lines: decisions), Section(title: "Worker activity", lines: activity)]
    }
}

struct Section: Equatable {
    let title: String
    let lines: [Line]
}

/// An empty label continues the line above.
struct Line: Equatable {
    let label: String
    let value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }
}

/// "3 advancing, 1 blocked", without zeros, wrapped after `perLine` counts.
private func list(_ label: String, _ counts: [(name: String, count: Int)], perLine: Int) -> [Line] {
    let words = counts.filter { $0.count > 0 }.map { "\($0.count) \($0.name)" }
    return stride(from: 0, to: words.count, by: perLine).map { start in
        Line(start == 0 ? label : "", words[start..<min(start + perLine, words.count)].joined(separator: ", "))
    }
}

/// The actual time plus its distance from now, with the date when it is not today.
private func stamp(_ date: Date, now: Date, timeZone: TimeZone, locale: Locale) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = timeZone
    formatter.dateStyle = calendar.isDate(date, inSameDayAs: now) ? .none : .short
    formatter.timeStyle = .medium
    let gap = Int(now.timeIntervalSince(date).rounded(.down))
    let size = abs(gap)
    let distance: String
    switch size {
    case ..<60: distance = "\(size) sec"
    case ..<3600: distance = "\(size / 60) min"
    case ..<86400: distance = "\(size / 3600) hr"
    default: distance = size < 172_800 ? "1 day" : "\(size / 86400) days"
    }
    return "\(formatter.string(from: date)) (\(gap < 0 ? "in \(distance)" : "\(distance) ago"))"
}
