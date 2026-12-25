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
}

private struct Row: Decodable {
    let provider: String
    let source: String
    let observed: Int
    let checked: Int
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

    func newest(_ rows: [Row]) -> Date? {
        rows.map(\.checked).max().map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
    let answered = rows.filter { $0.source == "drex" }
    let failed = rows.filter { $0.source == "fallback" && $0.provider == "drex" }
    var status = Status(health: .stale, scanned: modified)
    status.lastDrex = [known, newest(answered)].compactMap { $0 }.max()

    // A copied or touched file has a new date but old rows.
    let oldest = rows.map(\.observed).min().map { Date(timeIntervalSince1970: TimeInterval($0)) }
    guard now.timeIntervalSince(modified) <= staleAfter,
          now.timeIntervalSince(oldest ?? now) <= staleAfter + scanTime
    else { return status }

    status.workers = rows.count
    status.fallbacks = failed.count
    status.lastFallback = newest(failed)
    if rows.isEmpty { status.health = .idle }
    else if !failed.isEmpty { status.health = .fallback }
    else if !answered.isEmpty { status.health = .drex }
    else if rows.contains(where: { $0.provider != "drex" }) { status.health = .local }
    else { status.health = .waiting }
    return status
}

private func valid(_ row: Row, latest: Date) -> Bool {
    let times = 1...253_402_300_799
    guard times.contains(row.checked), times.contains(row.observed),
          row.checked <= row.observed, row.observed - row.checked <= longestReuse,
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

    /// The menu's detail lines, top to bottom.
    func details(now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> [String] {
        func time(_ date: Date) -> String { stamp(date, now: now, timeZone: timeZone, locale: locale) }
        var lines = ["Last scan: " + (scanned.map(time) ?? "unknown")]
        lines.append("Last Drex answer: " + (lastDrex.map(time) ?? "none seen since this icon started"))
        if let lastFallback { lines.append("Last Drex failure: " + time(lastFallback)) }
        if let workers { lines.append("Workers watched: \(workers)") }
        if let workers, fallbacks > 0 { lines.append("Using fallback: \(fallbacks) of \(workers)") }
        return lines
    }
}

/// The actual time plus its age, with the date when it was not today.
private func stamp(_ date: Date, now: Date, timeZone: TimeZone, locale: Locale) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = timeZone
    formatter.dateStyle = calendar.isDate(date, inSameDayAs: now) ? .none : .medium
    formatter.timeStyle = .medium
    let age = max(0, Int(now.timeIntervalSince(date)))
    let ago: String
    switch age {
    case ..<60: ago = "\(age) sec ago"
    case ..<3600: ago = "\(age / 60) min ago"
    case ..<86400: ago = "\(age / 3600) hr ago"
    default: ago = age < 172_800 ? "1 day ago" : "\(age / 86400) days ago"
    }
    return "\(formatter.string(from: date)) (\(ago))"
}
