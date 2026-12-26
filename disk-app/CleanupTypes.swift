import Foundation

enum CleanupActivity: String, Codable {
    case active, likely, uncertain, unknown
}

struct CleanupHolder: Codable, Equatable {
    let pid: Int
    let app: String
    let reference: String
}

struct CleanupObservation: Codable {
    let id: String
    let repo: String
    let name: String
    let path: String
    let pending: Bool
    let failed: Bool
    let holders: [CleanupHolder]
    let activity: CleanupActivity
    let detail: String
}

struct CleanupCursor: Codable {
    let inode: UInt64
    let offset: UInt64
}

struct CleanupSample {
    let observations: [CleanupObservation]
    let complete: Bool
    let log: CleanupCursor?
}

struct CleanupIncident: Codable {
    let id: String
    var observation: CleanupObservation
    let firstSeen: Int
    var seconds = 0
    var snoozedUntil = 0
    var notified = false
    var noticeID: String?
    var quietSeconds = 0
    var likelySeconds = 0
    var failures = 0
    var secondsSinceFailure = 0

    var visible: Bool { seconds >= 1800 && (observation.pending || failures >= 2) }
}

struct CleanupReport: Codable {
    let now: Int
    let complete: Bool
    var incidents: [CleanupIncident]
    let log: CleanupCursor?
    var visible: [CleanupIncident] { incidents.filter(\.visible) }
    // The independently built menu needs only these summary fields.
    let visibleCount: Int
    init(now: Int, complete: Bool, incidents: [CleanupIncident], log: CleanupCursor?) {
        self.now = now
        self.complete = complete
        self.incidents = incidents
        self.log = log
        visibleCount = incidents.filter(\.visible).count
    }

    var due: [CleanupIncident] {
        guard complete else { return [] }
        return visible.filter {
            !$0.notified && $0.snoozedUntil <= now && $0.observation.activity != .active &&
                ($0.quietSeconds >= 86400 || $0.likelySeconds >= 21600)
        }
    }
}
