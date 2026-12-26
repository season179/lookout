import Foundation
import UserNotifications

/// Invoked only by the disk job. A probe reads the previous cursor without
/// holding the UI lock. Reload snoozes before deciding what to deliver.
func runCleanupScan() async throws {
    let before = try CleanupStore.baseline()
    let now = Int(Date().timeIntervalSince1970)
    let sample = probeCleanup(home: CleanupStore.home, now: now, previousLog: before?.log,
                              recheck: Set(before?.incidents.map { $0.observation.id } ?? []))
    let report = try CleanupStore.locked {
        let current = try CleanupStore.read()
        guard current?.now == before?.now else { throw CleanupStore.Failure.busy }
        let next = CleanupPolicy.advance(previous: current, sample: sample, now: now)
        try CleanupStore.save(next)
        return next
    }
    let retired = Set(before?.incidents.compactMap(\.noticeID) ?? [])
        .subtracting(report.incidents.compactMap(\.noticeID))
        .filter { $0.hasPrefix("cleanup-") }
    guard !retired.isEmpty || !report.due.isEmpty else { return }
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) { fail("macOS did not answer in time.") }
    let center = UNUserNotificationCenter.current()
    if !retired.isEmpty {
        center.removeDeliveredNotifications(withIdentifiers: Array(retired))
        // Removal is asynchronous. Wait for a reply before this short-lived job exits.
        _ = await center.deliveredNotifications()
    }
    guard !report.due.isEmpty else { return }
    let status = await center.notificationSettings().authorizationStatus
    guard status == .authorized || status == .provisional else { return }
    registerCategory()
    try await deliverCleanup { identifier, body in
        let content = UNMutableNotificationContent()
        content.title = "Lookout · Worktree cleanup"
        content.body = body
        content.categoryIdentifier = "disk-report"
        try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }
}
