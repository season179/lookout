import Foundation

enum CleanupPolicy {
    // Exclude sleep and missing scans. Clove can rewrite its request timestamp
    // while the same clone is still blocked.
    static func advance(previous: CleanupReport?, sample: CleanupSample, now: Int) -> CleanupReport {
        let elapsed = now - (previous?.now ?? now)
        let step = previous?.complete == true && (1...660).contains(elapsed) ? elapsed : 0
        let old = previous?.incidents ?? []
        guard sample.complete else {
            // Replay the unread log tail with the next usable inventory.
            return CleanupReport(now: now, complete: false, incidents: old, log: previous?.log)
        }
        var prior = Dictionary(old.map { ($0.observation.id, $0) }, uniquingKeysWith: { a, _ in a })
        var incidents: [CleanupIncident] = []
        for item in sample.observations {
            let existing = prior.removeValue(forKey: item.id)
            let delta = existing == nil ? 0 : step
            var incident = existing ??
                CleanupIncident(id: UUID().uuidString, observation: item, firstSeen: now)
            let before = incident.observation
            // A single failed eject isn't a backlog. Keep it long enough for
            // another auto-prune pass, without replaying old log entries.
            incident.secondsSinceFailure += delta
            if !item.pending && !item.failed &&
                (before.pending || incident.failures == 0 || incident.secondsSinceFailure > 7200) { continue }
            if item.failed {
                incident.failures += 1
                incident.secondsSinceFailure = 0
            }
            incident.seconds += delta
            if item.activity == .active {
                incident.quietSeconds = 0
            } else if before.activity != .active {
                incident.quietSeconds += delta
            }
            // Only a stable set of likely incidental references can take the
            // shorter path. A new holder needs a new observation period.
            if item.activity == .likely && before.activity == .likely && before.holders == item.holders {
                incident.likelySeconds += delta
            } else {
                incident.likelySeconds = 0
            }
            incident.observation = item
            incidents.append(incident)
        }
        incidents.sort { ($0.firstSeen, $0.id) < ($1.firstSeen, $1.id) }
        return CleanupReport(now: now, complete: true, incidents: incidents, log: sample.log)
    }
}
