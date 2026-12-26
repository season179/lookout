// The worktree cleanup window. It reads the saved report. Its only change is a notification snooze.
import AppKit
import SwiftUI

/// What the window says about one saved report at one moment. Pure: no files, clocks or UI.
struct CleanupPage: Equatable {
    struct Row: Equatable, Identifiable {
        let id: String
        let name: String, repo: String, path: String
        let state: String, duration: String, firstSeen: Date
        let holders: [CleanupHolder]
        /// The check could not finish for this worktree, so an empty list of apps proves nothing.
        let unchecked: Bool
        let detail: String, advice: String
        /// Nil unless notifications for this worktree are snoozed now.
        let snoozedUntil: Date?
        /// Lookout notifies once for each worktree, so a snooze has no effect after that.
        let notified: Bool
        /// The notification that named this worktree.
        let notice: String?
    }

    /// The cleanup check runs with the five-minute disk job. Its report is stale after eleven minutes, as in `lookout`.
    static let staleAfter = 660
    private static let clockSlack = 5

    let checked: Date
    let headline: String
    let checkedText: String
    /// Why the list can be wrong. Nil for a recent, complete check.
    let warning: String?
    let rows: [Row]

    init(_ report: CleanupReport, now: Int) {
        let age = now - report.now
        checked = Date(timeIntervalSince1970: TimeInterval(report.now))
        rows = report.visible.map { Row($0, now: now) }
        headline = switch rows.count {
        case 0: "No worktrees are waiting for cleanup"
        case 1: "1 worktree is waiting for cleanup"
        default: "\(rows.count) worktrees are waiting for cleanup"
        }
        checkedText = if age < -Self.clockSlack { "Check time unavailable" }
            else if age < 60 { "Checked less than a minute ago" }
            else { "Checked \(cleanupDuration(age)) ago" }
        warning = if age < -Self.clockSlack {
            "The last check has a time in the future. This list may be wrong."
        } else if age > Self.staleAfter {
            "Lookout has not checked for \(cleanupDuration(age)). This list may be out of date."
        } else if !report.complete {
            "The last check could not finish. This list is from an earlier check and may be out of date."
        } else { nil }
    }
}

extension CleanupPage.Row {
    init(_ incident: CleanupIncident, now: Int) {
        let seen = incident.observation
        id = incident.id
        name = seen.name
        repo = seen.repo
        path = seen.path
        holders = seen.holders
        unchecked = seen.activity == .unknown
        detail = seen.detail
        duration = cleanupDuration(incident.seconds)
        notified = incident.notified
        notice = incident.noticeID
        firstSeen = Date(timeIntervalSince1970: TimeInterval(incident.firstSeen))
        snoozedUntil = incident.snoozedUntil > now ? Date(timeIntervalSince1970: TimeInterval(incident.snoozedUntil)) : nil
        state = switch seen.activity {
        case .active: "In use"
        case .likely: "Probably not in use"
        case .uncertain: "May be in use"
        case .unknown: "Use unknown"
        }

        var apps: [String] = []
        for app in seen.holders.map(\.app) where !app.isEmpty && !apps.contains(app) { apps.append(app) }
        let named = apps.isEmpty ? "the app that uses it" : apps.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        // Only a queued cleanup is known to run again. After a failure, Clove decides.
        let next = seen.pending ? "Clove has this cleanup queued and can finish it when nothing uses the worktree."
            : "The last cleanup failed. Clove may try again in a later automatic cleanup."
        let nobody = seen.holders.isEmpty
        let first = switch seen.activity {
        case .active: "Let the work finish. "
        case .likely:
            "\(apps.isEmpty ? "An app" : named) \(apps.count > 1 ? "probably do not need" : "probably does not need") this worktree. Leave shared background services running until a restart is convenient. Then start them from your home folder. "
        case .uncertain where nobody, .unknown where nobody: "Check your editors, terminals, containers and agents for work in this folder. "
        case .uncertain: "Check \(named) for work in progress. If there is none, save your work and close what uses this worktree. "
        case .unknown: "Lookout could not tell what \(named) does here. Check for work in progress before you close anything. "
        }
        advice = first + next
    }
}

func cleanupDuration(_ seconds: Int) -> String {
    let minutes = max(0, seconds) / 60, hours = minutes / 60, days = hours / 24
    func join(_ large: String, _ small: Int, _ unit: String) -> String { small == 0 ? large : large + " \(small) \(unit)" }
    if days > 0 { return join(days == 1 ? "1 day" : "\(days) days", hours % 24, "hr") }
    if hours > 0 { return join("\(hours) hr", minutes % 60, "min") }
    return minutes == 0 ? "less than a minute" : "\(minutes) min"
}

@MainActor
final class Cleanup: ObservableObject {
    /// Nil when there is no readable report.
    @Published private(set) var page: CleanupPage?
    @Published private(set) var problem: String?
    /// The notification that opened the window. It can be older than the report, so the window explains the difference.
    @Published private(set) var notice: String?
    @Published var permission = Permission.unknown
    var fixPermission: () -> Void = {}

    private let load: () -> CleanupReport?
    private let save: (String, Int) throws -> Void
    private let clock: () -> Int
    private var timer: Timer?

    init(load: @escaping () -> CleanupReport?, save: @escaping (String, Int) throws -> Void,
         clock: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }) {
        self.load = load
        self.save = save
        self.clock = clock
    }

    func show(notice: String?) {
        self.notice = notice
        problem = nil
        reload()
    }

    /// How the opening notification relates to the list now. Nil without a notification.
    var noticeText: String? {
        guard let notice, let page else { return nil }
        // An old or partial check cannot prove that anything cleared.
        if page.warning != nil { return "The status can differ from the notification." }
        // The scan names a notification after one of its worktrees, and may stop before it saves the link.
        let named = page.rows.contains { $0.notice == notice || "cleanup-" + $0.id == notice }
        if named { return "This is the current status. Worktrees that cleared since the notification are not listed." }
        return page.rows.isEmpty ? "The worktrees from this notification are no longer waiting."
            : "The worktrees from this notification are no longer waiting. These others are."
    }

    /// Publishes only real changes, so that a refresh does not disturb selected text.
    func reload() {
        let fresh = load().map { CleanupPage($0, now: clock()) }
        if page != fresh { page = fresh }
    }

    /// Runs while the window is open.
    func watch(_ on: Bool) {
        timer?.invalidate()
        timer = nil
        guard on else { return }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func snooze(_ id: String) { store(id, until: clock() + 86_400) }
    func undoSnooze(_ id: String) { store(id, until: 0) }

    private func store(_ id: String, until: Int) {
        do {
            try save(id, until)
            problem = nil
        } catch {
            problem = "Lookout could not save the snooze change: \(error.localizedDescription)"
        }
        reload()
    }
}

@MainActor
func makeCleanupWindow(_ cleanup: Cleanup) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 600),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = "Worktree Cleanup"
    window.contentView = NSHostingView(rootView: CleanupView(cleanup: cleanup))
    window.contentMinSize = NSSize(width: 520, height: 360)
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.center()
    return window
}

struct CleanupView: View {
    @ObservedObject var cleanup: Cleanup

    var body: some View {
        VStack(spacing: 0) {
            if cleanup.permission == .denied || cleanup.permission == .undecided {
                bar("Cleanup notifications are off. Waiting worktrees are still listed here.", "bell.slash") {
                    Button(cleanup.permission == .denied ? "Open Settings" : "Allow Notifications", action: cleanup.fixPermission)
                }
            }
            if let problem = cleanup.problem { bar(problem, "exclamationmark.triangle") { EmptyView() } }
            if let warning = cleanup.page?.warning { bar(warning, "clock.badge.exclamationmark") { EmptyView() } }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func bar(_ text: String, _ image: String, @ViewBuilder action: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack {
                Label(text, systemImage: image)
                Spacer()
                action()
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            Divider()
        }
    }

    @ViewBuilder private var content: some View {
        if let page = cleanup.page {
            if page.rows.isEmpty { cleared(page) } else { list(page) }
        } else {
            ContentUnavailableView("No Cleanup Report", systemImage: "questionmark.folder", description:
                Text("Lookout has no readable worktree cleanup report. It checks every five minutes while the disk job runs and Clove is set up."))
        }
    }

    private func cleared(_ page: CleanupPage) -> some View {
        let text = page.warning != nil ? "The last report lists no waiting worktrees."
            : cleanup.noticeText ?? "Clove has no blocked worktree cleanups that need your attention."
        return ContentUnavailableView {
            Label("No Worktrees Waiting", systemImage: page.warning == nil ? "checkmark.circle" : "clock")
        } description: {
            Text(text)
            Text(page.checkedText)
        }
    }

    private func list(_ page: CleanupPage) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(page.headline).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text(page.checkedText).foregroundStyle(.secondary)
                    Text("Clove wants to remove these worktrees, but something still uses them or the removal failed. Lookout does not close apps or delete files.")
                        .padding(.top, 4)
                    if let text = cleanup.noticeText { Text(text).foregroundStyle(.secondary) }
                }
                ForEach(page.rows) { row in
                    Divider()
                    CleanupRowView(row: row, snooze: { cleanup.snooze(row.id) }, undo: { cleanup.undoSnooze(row.id) })
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }
}

struct CleanupRowView: View {
    let row: CleanupPage.Row
    let snooze: () -> Void
    let undo: () -> Void
    /// One process can hold hundreds of files.
    private static let holderLimit = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).font(.headline).accessibilityAddTraits(.isHeader)
                    Text(row.repo).font(.subheadline).foregroundStyle(.secondary)
                }
                .textSelection(.enabled)
                Spacer(minLength: 0)
                snoozeControl
            }
            VStack(alignment: .leading, spacing: 7) {
                fact("Worktree") { Text(row.path).monospaced() }
                fact("Waiting") {
                    Text(row.duration)
                    Text("First seen \(row.firstSeen, format: .dateTime.day().month().hour().minute()). Time asleep is not counted.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                fact("Status") {
                    Text(row.state)
                    if !row.detail.isEmpty { Text(row.detail).font(.subheadline).foregroundStyle(.secondary) }
                }
                fact("Used by") { holders }
                fact("What to do") { Text(row.advice) }
            }
            .textSelection(.enabled)
        }
    }

    @ViewBuilder private var snoozeControl: some View {
        if row.notified {
            Text("Notification sent").font(.subheadline).foregroundStyle(.secondary)
                .help("Lookout notifies once for each worktree. There is nothing left to snooze.")
        } else if let until = row.snoozedUntil {
            HStack(spacing: 8) {
                Text("Snoozed until \(until, format: .dateTime.weekday().hour().minute())")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("Undo", action: undo).accessibilityLabel("Undo snooze for \(row.name)")
            }
        } else {
            Button("Snooze 24 Hours", action: snooze)
                .help("Holds back the notification about this worktree for 24 hours. It stays in this list.")
                .accessibilityLabel("Snooze the notification for \(row.name) for 24 hours")
        }
    }

    @ViewBuilder private var holders: some View {
        if row.holders.isEmpty { Text(row.unchecked ? "Not known" : "No app found").foregroundStyle(.secondary) }
        ForEach(Array(row.holders.prefix(Self.holderLimit).enumerated()), id: \.offset) { _, holder in
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: "\(holder.app.isEmpty ? "Unknown app" : holder.app) (PID \(holder.pid))")
                if !holder.reference.isEmpty {
                    Text(holder.reference).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        if row.holders.count > Self.holderLimit {
            Text("\(row.holders.count - Self.holderLimit) more not shown").foregroundStyle(.secondary)
        }
    }

    private func fact(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 80, alignment: .leading)
            VStack(alignment: .leading, spacing: 2, content: value)
        }
        .accessibilityElement(children: .combine)
    }
}
