// Decides which OrbStack test resources may be removed. Pure: no files, sockets or clocks.
// The preview and the daily check use the same decisions.
import Foundation

/// Each kind has its own mark, so a mark that reaches another kind by inheritance means nothing there.
enum OrbstackLabel {
    static let space = "local.lookout."
    static let container = space + "container"  // disposable-test
    static let volume = space + "volume"        // single-use-scratch
    static let image = space + "image"          // disposable-test
    static let run = space + "run"              // A UUID that belongs to one test run and is never used again.
    static let keep = space + "keep", debug = space + "debug"  // Any value protects.

    static func own(_ labels: [String: String]) -> Set<String> { Set(labels.keys.filter { $0.hasPrefix(space) }) }
}

/// An RFC 3339 time. Docker writes nanoseconds, and a 24-hour limit must not depend on rounding.
struct OrbstackTime: Comparable {
    let seconds: Int, nanos: Int

    init(seconds: Int, nanos: Int = 0) { self.seconds = seconds; self.nanos = nanos }

    /// Nil without a time zone, or for a date that does not exist.
    init?(_ text: String) {
        guard let match = text.wholeMatch(of: #/(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.(\d{1,9}))?(?:Z|([+-])(\d\d):(\d\d))/#.asciiOnlyDigits())
        else { return nil }
        let part = match.output
        guard let year = Int32(part.1), let month = Int32(part.2), let day = Int32(part.3),
              let hour = Int32(part.4), let minute = Int32(part.5), let second = Int32(part.6) else { return nil }
        var date = tm()
        (date.tm_year, date.tm_mon, date.tm_mday) = (year - 1900, month - 1, day)
        (date.tm_hour, date.tm_min, date.tm_sec) = (hour, minute, second)
        var check = date
        let utc = timegm(&check)
        // timegm turns 31 February into a date in March.
        guard (check.tm_year, check.tm_mon, check.tm_mday) == (date.tm_year, date.tm_mon, date.tm_mday),
              (check.tm_hour, check.tm_min, check.tm_sec) == (hour, minute, second) else { return nil }
        var offset = 0
        if let sign = part.8, let hours = part.9.flatMap({ Int($0) }), let minutes = part.10.flatMap({ Int($0) }) {
            guard hours < 24, minutes < 60 else { return nil }
            offset = (hours * 3600 + minutes * 60) * (sign == "-" ? -1 : 1)
        }
        seconds = Int(utc) - offset
        nanos = part.7.flatMap { Int($0.padding(toLength: 9, withPad: "0", startingAt: 0)) } ?? 0
    }

    static func < (a: Self, b: Self) -> Bool { (a.seconds, a.nanos) < (b.seconds, b.nanos) }
    func adding(_ more: Int) -> Self { Self(seconds: seconds + more, nanos: nanos) }
}

// MARK: - What Docker says

/// The names are Docker's. A missing or null required field makes the whole answer unusable.
struct OrbstackInfo: Decodable {
    struct Cluster: Decodable { let LocalNodeState: String? }
    let ID: String, Name: String, OperatingSystem: String, SystemTime: String, ServerVersion: String
    let Containers: Int
    let Swarm: Cluster?
}

struct OrbstackRow: Decodable, Equatable {
    struct Mount: Decodable, Equatable { let `Type`: String, Name: String?, Source: String? }
    struct Host: Decodable, Equatable { let NetworkMode: String? }
    let Id: String, Names: [String]?, ImageID: String, State: String, Created: Int
    let Labels: [String: String]?
    let Mounts: [Mount]
    let HostConfig: Host?

    var labels: [String: String] { Labels ?? [:] }
    var run: String? { labels[OrbstackLabel.run] }
    var name: String { orbstackName(Names?.first.map { String($0.drop { $0 == "/" }) } ?? "") }
}

struct OrbstackContainer: Decodable, Equatable {
    struct Status: Decodable, Equatable {
        let Status: String, Running: Bool, Paused: Bool, Restarting: Bool, Dead: Bool, Pid: Int
        let StartedAt: String, FinishedAt: String
    }
    struct Settings: Decodable, Equatable { let Labels: [String: String]? }
    struct Restart: Decodable, Equatable { let Name: String }
    struct Host: Decodable, Equatable { let AutoRemove: Bool, RestartPolicy: Restart }
    let Id: String, Created: String, Image: String
    let State: Status, Config: Settings, HostConfig: Host
}

struct OrbstackVolume: Decodable, Equatable {
    struct Usage: Decodable, Equatable { let Size: Int, RefCount: Int }
    struct Present: Decodable, Equatable { init(from decoder: Decoder) throws {} }
    let Name: String, Driver: String, Scope: String, Mountpoint: String
    let CreatedAt: String?
    let Labels: [String: String]?, Options: [String: String]?
    let ClusterVolume: Present?
    var UsageData: Usage?

    var labels: [String: String] { Labels ?? [:] }
    var run: String? { labels[OrbstackLabel.run] }

    /// False for a volume that was removed and created again under the same name.
    func isSame(as other: Self) -> Bool {
        var a = self, b = other
        (a.UsageData, b.UsageData) = (nil, nil)
        return a == b
    }
}

/// Docker's own rule for names. Anything else could control a terminal or change a request path.
func orbstackName(_ text: String) -> String {
    func plain(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) }
    let bytes = text.utf8
    let valid = bytes.count <= 255 && bytes.first.map(plain) == true && bytes.allSatisfy { plain($0) || [45, 46, 95].contains($0) }
    return valid ? text : "(name not shown)"
}

// MARK: - What Lookout remembers

/// A hold that the user set. Docker labels cannot change after creation, so this protects a job that already ended.
struct OrbstackHold: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable { case container, volume, run }
    let kind: Kind
    let id: String  // Full container ID, volume name or run UUID.
    let name: String
    let run: String?  // Holds the rest of the run too, also after the container is gone.
    let since: Int

    var isValid: Bool {
        let valid = switch kind {
        case .container: orbstackIsID(id)
        case .volume: orbstackName(id) == id
        case .run: UUID(uuidString: id) != nil
        }
        return valid && orbstackIsTime(since) && (run == nil || UUID(uuidString: run!) != nil)
    }
}

/// Docker has no last-use time for a volume. This is when Lookout first saw this exact volume without any user.
struct OrbstackSeen: Codable, Equatable {
    let name: String, created: String, run: String
    var unusedSince: Int?
    var shared = false  // A container outside its run mounted it, so it is not private. This never clears.
}

func orbstackIsID(_ text: String) -> Bool {
    text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}
func orbstackIsTime(_ seconds: Int) -> Bool { (0..<253_402_300_800).contains(seconds) }

// MARK: - Decisions

struct OrbstackVerdict: Equatable {
    enum Action: String, Codable { case remove, wait, protect, review, skip }
    let action: Action
    let code: String
    let text: String

    static let remove = Self(action: .remove, code: "eligible", text: "Every check passed.")
    static func wait(_ code: String, _ text: String) -> Self { Self(action: .wait, code: code, text: text) }
    static func protect(_ code: String, _ text: String) -> Self { Self(action: .protect, code: code, text: text) }
    static func review(_ text: String) -> Self { Self(action: .review, code: "unmarked", text: text) }
}

/// One complete reading. `now` is the earlier of the Mac and engine clocks at the start of the reading.
struct OrbstackInventory {
    static let day = 86400

    var now: OrbstackTime
    var rows: [OrbstackRow]
    var details: [String: OrbstackContainer] = [:]
    var imageLabels: [String: [String: String]] = [:]  // By image ID. A missing image has no entry.
    var volumes: [OrbstackVolume] = []
    var seen: [OrbstackSeen] = []
    var holds: [OrbstackHold] = []

    // MARK: Containers

    /// A run ends as a whole. One active, held, recent or unclear container protects the others.
    func verdict(container row: OrbstackRow) -> OrbstackVerdict {
        if let reason = reasonToKeep(row) { return reason }
        for other in rows where other.Id != row.Id && sameRun(other.run, row.run) {
            guard let reason = reasonToKeep(other) else { continue }
            let text = "Another container of the same test run must stay: \(other.name). \(reason.text)"
            return reason.action == .wait ? .wait("run-recent", text) : .protect("run-protected", text)
        }
        return .remove
    }

    private func reasonToKeep(_ row: OrbstackRow) -> OrbstackVerdict? {
        let labels = row.labels, own = OrbstackLabel.own(labels)
        switch row.State {
        case "exited": break
        case "running", "paused", "restarting": return .protect("active", "It is \(row.State).")
        case "created": return .protect("reserved", "It was created and never started. Something can still start it.")
        default: return .protect("unclear", "Its state is not a normal stop.")
        }
        if held(.container, row.Id, run: row.run) { return .protect("held", "You told Lookout to keep it.") }
        if own.contains(OrbstackLabel.keep) || own.contains(OrbstackLabel.debug) {
            return .protect("keep-label", "It has a keep or debug label.")
        }
        // An image mark that a container inherits says nothing about the container.
        guard !own.subtracting([OrbstackLabel.image]).isEmpty else {
            return .review("It is stopped and has no Lookout label. Lookout never removes it.")
        }
        guard own.isSubset(of: [OrbstackLabel.container, OrbstackLabel.run, OrbstackLabel.image]),
              labels[OrbstackLabel.container] == "disposable-test" else {
            return .protect("unclear", "Its Lookout labels do not mark it as a disposable test container.")
        }
        guard let run = row.run, UUID(uuidString: run) != nil else {
            return .protect("unclear", "Its \(OrbstackLabel.run) label is not a UUID.")
        }
        guard let detail = details[row.Id], detail.Id == row.Id, detail.Config.Labels ?? [:] == labels else {
            return .protect("unclear", "Docker did not give full details for it.")
        }
        let state = detail.State
        guard state.Status == "exited", !state.Running, !state.Paused, !state.Restarting, !state.Dead, state.Pid == 0 else {
            return .protect("active", "It is no longer simply stopped.")
        }
        guard ["", "no"].contains(detail.HostConfig.RestartPolicy.Name) else {
            return .protect("restarts", "Docker can start it again by its restart policy.")
        }
        guard !detail.HostConfig.AutoRemove else { return .protect("auto-remove", "Docker removes it by itself.") }
        // Docker copies image labels to each container, and a commit copies container labels to an image.
        guard let image = imageLabels[detail.Image] else {
            return .protect("unclear", "Its image is not available, so its labels can come from that image.")
        }
        guard OrbstackLabel.own(image).subtracting([OrbstackLabel.image]).isEmpty else {
            return .protect("inherited", "Its image has Lookout labels too, so nobody marked this container itself.")
        }
        if rows.contains(where: { usesNetwork(of: row, $0) }) {
            return .protect("referenced", "Another container uses its network.")
        }
        // Docker writes year 1 for a container that never ran or never finished.
        guard let started = OrbstackTime(state.StartedAt), let finished = OrbstackTime(state.FinishedAt),
              started.seconds > 0, finished >= started, finished <= now else {
            return .protect("unclear", "Its start and stop times do not make sense.")
        }
        guard finished.adding(Self.day) <= now else { return .wait("recent", "It stopped less than 24 hours ago.") }
        return nil
    }

    private func usesNetwork(of row: OrbstackRow, _ other: OrbstackRow) -> Bool {
        guard other.Id != row.Id, let mode = other.HostConfig?.NetworkMode, mode.hasPrefix("container:") else { return false }
        let target = String(mode.dropFirst("container:".count))
        return target.isEmpty || row.Id.hasPrefix(target) || (row.Names ?? []).contains("/" + target)
    }

    // MARK: Volumes

    func verdict(volume: OrbstackVolume) -> OrbstackVerdict {
        let labels = volume.labels, own = OrbstackLabel.own(labels)
        if held(.volume, volume.Name, run: volume.run) { return .protect("held", "You told Lookout to keep it.") }
        if own.contains(OrbstackLabel.keep) || own.contains(OrbstackLabel.debug) {
            return .protect("keep-label", "It has a keep or debug label.")
        }
        let users = users(of: volume)
        guard users.isEmpty else {
            return .protect("referenced", "\(users.count == 1 ? "1 container uses" : "\(users.count) containers use") it. Stopped containers count.")
        }
        guard let references = volume.UsageData?.RefCount, references >= 0 else {
            return .protect("unclear", "Docker did not say whether something uses it.")
        }
        guard references == 0 else { return .protect("referenced", "Docker says that something uses it.") }
        guard !own.isEmpty else {
            return .review("No container uses it and it has no Lookout label. It can hold a database. Lookout never removes it.")
        }
        guard Set(labels.keys) == [OrbstackLabel.volume, OrbstackLabel.run], labels[OrbstackLabel.volume] == "single-use-scratch" else {
            return .protect("unclear", "Its labels do not mark it only as single-use scratch storage.")
        }
        guard let run = volume.run, UUID(uuidString: run) != nil, orbstackName(volume.Name) == volume.Name, volume.Name.contains(run) else {
            return .protect("unclear", "Its name must contain the UUID from its \(OrbstackLabel.run) label.")
        }
        guard volume.Driver == "local", volume.Scope == "local", (volume.Options ?? [:]).isEmpty, volume.ClusterVolume == nil,
              volume.Mountpoint.hasSuffix("/volumes/\(volume.Name)/_data") else {
            return .protect("not-plain", "It is not plain local storage. It can point to other data.")
        }
        guard !rows.contains(where: { sameRun($0.run, run) }) else {
            return .wait("run-exists", "Containers of its test run still exist.")
        }
        guard let text = volume.CreatedAt, let created = OrbstackTime(text), created.seconds > 0, created <= now else {
            return .protect("unclear", "Its creation time does not make sense.")
        }
        guard created.adding(Self.day) <= now else { return .wait("recent", "It is less than 24 hours old.") }
        let record = seen.first { $0.name == volume.Name && $0.created == text && $0.run == run }
        guard record?.shared != true else { return .protect("shared", "A container outside its test run used it.") }
        guard let since = record?.unusedSince, OrbstackTime(seconds: since).adding(Self.day) <= now else {
            return .wait("watching", "The daily check must see it unused for 24 hours first.")
        }
        return .remove
    }

    /// Reads mounts of stopped containers too. A bind mount can reach the same files by path.
    private func users(of volume: OrbstackVolume) -> [OrbstackRow] {
        let path = volume.Mountpoint.split(separator: "/")
        return rows.filter { row in
            row.Mounts.contains { mount in
                if mount.Type == "volume" { return mount.Name == volume.Name }
                guard let source = mount.Source?.split(separator: "/") else { return false }
                return mount.Type == "bind" && (path.starts(with: source) || source.starts(with: path))
            }
        }
    }

    /// The next record of each marked volume. A reading that shows a user starts the 24 hours again.
    func observed(at time: Int) -> [OrbstackSeen] {
        volumes.filter { $0.labels[OrbstackLabel.volume] != nil }.prefix(500).compactMap { volume in
            guard let run = volume.run, let created = volume.CreatedAt else { return nil }
            let old = seen.first { $0.name == volume.Name && $0.created == created && $0.run == run }
            var next = old ?? OrbstackSeen(name: volume.Name, created: created, run: run)
            let users = users(of: volume)
            if users.contains(where: { !sameRun($0.run, run) }) { next.shared = true }
            let unused = users.isEmpty && volume.UsageData?.RefCount == 0 && !rows.contains { sameRun($0.run, run) }
            next.unusedSince = !unused ? nil : old?.unusedSince.flatMap { $0 <= time ? $0 : nil } ?? time
            return next
        }
    }

    private func held(_ kind: OrbstackHold.Kind, _ id: String, run: String?) -> Bool {
        holds.contains { hold in
            (hold.kind == kind && hold.id == id) || sameRun(hold.run, run) || (hold.kind == .run && sameRun(hold.id, run))
        }
    }

    /// UUIDs ignore case.
    private func sameRun(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return a.lowercased() == b.lowercased()
    }
}
