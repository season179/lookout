// Run: swiftc -parse-as-library -warnings-as-errors CleanupTypes.swift CleanupWindow.swift Report.swift ReportWindow.swift tests/CleanupWindowTests.swift -o /tmp/cleanup-window-tests && /tmp/cleanup-window-tests
// Checks what the cleanup window says and does. It opens no window, reads no saved report and posts nothing.
import AppKit
import SwiftUI

private let now = 1_800_000_000
private var passed = 0, failed = 0
private func check(_ name: String, _ ok: Bool) { if ok { passed += 1 } else { failed += 1; print("FAIL: \(name)") } }

private func incident(_ id: String, _ activity: CleanupActivity = .likely, apps: [String] = ["Finder"], pending: Bool = true,
                      seconds: Int = 7200, snoozed: Int = 0, notice: String? = nil, failures: Int = 0) -> CleanupIncident {
    let holders = apps.enumerated().map { CleanupHolder(pid: 100 + $0.offset, app: $0.element, reference: "1 open file") }
    var made = CleanupIncident(id: id, observation: CleanupObservation(
        id: "clone-" + id, repo: "repo", name: "name-" + id, path: "/tmp/" + id, pending: pending, failed: !pending,
        holders: holders, activity: activity, detail: "detail-" + id), firstSeen: now - 9000)
    made.seconds = seconds
    made.snoozedUntil = snoozed
    made.noticeID = notice
    made.failures = failures
    return made
}
private func report(_ incidents: [CleanupIncident], age: Int = 30, complete: Bool = true) -> CleanupReport {
    CleanupReport(now: now - age, complete: complete, incidents: incidents, log: nil)
}
private func page(_ incidents: [CleanupIncident], age: Int = 30, complete: Bool = true) -> CleanupPage {
    CleanupPage(report(incidents, age: age, complete: complete), now: now)
}

private enum Refused: LocalizedError { case busy; var errorDescription: String? { "busy" } }

/// A store in memory.
@MainActor private final class Saved {
    var report: CleanupReport?
    var refuse = false
    var calls: [(String, Int)] = []
    var time = now
    init(_ report: CleanupReport?) { self.report = report }
    func model() -> Cleanup {
        Cleanup(load: { self.report }, save: { id, until in
            self.calls.append((id, until))
            if self.refuse { throw Refused.busy }
            guard let index = self.report?.incidents.firstIndex(where: { $0.id == id }) else { return }
            self.report?.incidents[index].snoozedUntil = until
        }, clock: { self.time })
    }
}

@main enum CleanupWindowChecks {
    @MainActor static func main() {
        // The list: only waiting worktrees, with exact evidence.
        let listed = page([incident("a"), incident("short", seconds: 1799), incident("once", pending: false, failures: 1),
                           incident("twice", pending: false, failures: 2)])
        check("only waiting worktrees are listed", listed.rows.map(\.id) == ["a", "twice"])
        check("evidence is exact", listed.rows[0].path == "/tmp/a" && listed.rows[0].repo == "repo" && listed.rows[0].name == "name-a"
            && listed.rows[0].holders == [CleanupHolder(pid: 100, app: "Finder", reference: "1 open file")]
            && listed.rows[0].detail == "detail-a" && listed.rows[0].duration == "2 hr")
        check("plural headline", listed.headline == "2 worktrees are waiting for cleanup")
        check("singular headline", page([incident("a")]).headline == "1 worktree is waiting for cleanup")

        for (seconds, text) in [(-5, "less than a minute"), (59, "less than a minute"), (60, "1 min"), (3599, "59 min"), (3600, "1 hr"),
                                (5400, "1 hr 30 min"), (86_399, "23 hr 59 min"), (86_400, "1 day"), (180_000, "2 days 2 hr")] {
            check("duration \(seconds): \(cleanupDuration(seconds))", cleanupDuration(seconds) == text)
        }

        // Doubt about the report.
        check("a recent complete check has no warning", page([], age: 660).warning == nil)
        check("an old check warns", page([], age: 661).warning?.contains("out of date") == true)
        check("a future check warns", page([], age: -6).warning?.contains("future") == true)
        check("a future check has no elapsed time", !page([], age: -6).checkedText.contains("ago"))
        check("a partial check warns", page([], complete: false).warning?.contains("could not finish") == true)

        // Advice never tells the user to force, delete or stop anything.
        for activity in [CleanupActivity.active, .likely, .uncertain, .unknown] {
            for apps in [[], ["Finder"], ["Zed", "Zed", "Finder"]] {
                let advice = page([incident("a", activity, apps: apps)]).rows[0].advice.lowercased()
                check("safe advice for \(activity) \(apps): \(advice)", !advice.isEmpty
                    && !["delete", "kill", "force", "quit", "trash"].contains { advice.contains($0) })
            }
        }
        check("work in progress is left alone", page([incident("a", .active)]).rows[0].advice.hasPrefix("Let the work finish."))
        for activity in [CleanupActivity.active, .likely, .uncertain, .unknown] {
            let queued = page([incident("a", activity)]).rows[0].advice
            let broken = page([incident("a", activity, pending: false, failures: 2)]).rows[0].advice
            check("only a queued cleanup is called queued: \(activity)", queued.contains("queued") && !broken.contains("queued")
                && broken.hasSuffix("The last cleanup failed. Clove may try again in a later automatic cleanup."))
        }
        let service = page([incident("a", .likely, apps: ["OrbStack Helper"])]).rows[0].advice
        check("a shared service can keep running: \(service)", service.hasPrefix("OrbStack Helper probably does not need this worktree.")
            && service.contains("Leave shared background services running until a restart is convenient. Then start them from your home folder."))
        check("no app is named without evidence", page([incident("a", .uncertain, apps: [])]).rows[0].advice.hasPrefix("Check your editors,"))
        check("an unfinished check does not claim that no app was found", page([incident("a", .unknown, apps: [])]).rows[0].unchecked && !listed.rows[0].unchecked)
        var sent = incident("a")
        sent.notified = true
        check("a sent notification leaves nothing to snooze", page([sent]).rows[0].notified && !listed.rows[0].notified)
        check("each app is named once", page([incident("a", apps: ["Zed", "Zed", "Finder"])]).rows[0].advice.hasPrefix("Zed and Finder probably do not need"))

        // Snooze and undo change one worktree and show the result at once.
        let saved = Saved(report([incident("a"), incident("b")])), model = saved.model()
        model.show(notice: nil)
        check("nothing is snoozed at first", model.page?.rows.allSatisfy { $0.snoozedUntil == nil } == true)
        model.snooze("b")
        check("snooze lasts 24 hours", saved.calls.count == 1 && saved.calls[0] == ("b", now + 86_400))
        check("only b shows a snooze", model.page?.rows.map { $0.snoozedUntil != nil } == [false, true])
        saved.time = now + 86_400
        model.reload()
        check("a snooze ends by itself", model.page?.rows.allSatisfy { $0.snoozedUntil == nil } == true)
        saved.time = now
        model.undoSnooze("b")
        check("undo cancels", saved.calls.last.map { $0 == ("b", 0) } == true && model.page?.rows[1].snoozedUntil == nil)
        saved.refuse = true
        model.snooze("a")
        check("a failed snooze says so and shows none", model.problem?.contains("busy") == true && model.page?.rows[0].snoozedUntil == nil)
        saved.refuse = false
        model.snooze("a")
        check("success clears the problem", model.problem == nil)

        // Live refresh publishes only real changes.
        var changes = 0
        let watch = model.objectWillChange.sink { changes += 1 }
        model.reload()
        check("an unchanged report publishes nothing", changes == 0)
        saved.report = report([])
        model.reload()
        check("a cleared report shows at once", changes == 1 && model.page?.rows.isEmpty == true)
        watch.cancel()
        saved.report = nil
        model.reload()
        check("a missing report has no page", model.page == nil)

        // A notification click always shows the current status.
        func notice(_ id: String?, _ incidents: [CleanupIncident], age: Int = 30) -> String? {
            let model = Saved(report(incidents, age: age)).model()
            model.show(notice: id)
            return model.noticeText
        }
        check("no notification, no text", notice(nil, [incident("a")]) == nil)
        check("a notified worktree that still waits", notice("cleanup-x", [incident("a", notice: "cleanup-x")])?.hasPrefix("This is the current status.") == true)
        check("a click before the link was saved", notice("cleanup-a", [incident("a")])?.hasPrefix("This is the current status.") == true)
        check("everything cleared", notice("cleanup-x", []) == "The worktrees from this notification are no longer waiting.")
        check("only others wait", notice("cleanup-x", [incident("a", notice: "cleanup-y")])?.hasSuffix("These others are.") == true)
        check("an old report proves nothing", notice("cleanup-x", [], age: 700)?.contains("no longer") == false)

        print("Cleanup window checks: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
