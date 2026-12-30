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
    struct Cluster: Decodable { let LocalNodeState: String }
    let ID: String, Name: String, OperatingSystem: String, SystemTime: String, ServerVersion: String
    let Containers: Int
    let DockerRootDir: String
    let Swarm: Cluster

    /// All rules about paths start at this folder. With another kind of text, a bind mount of a kept volume would not count.
    var hasClearRoot: Bool { orbstackPath(DockerRootDir).map { !$0.isEmpty && "/" + $0.joined(separator: "/") == DockerRootDir } ?? false }
}

struct OrbstackRow: Decodable, Equatable {
    struct Mount: Decodable, Equatable {
        let `Type`: String, Name: String?, Source: String?
        /// A mount that does not say what it uses can use anything.
        var isClear: Bool {
            switch `Type` {
            case "volume": Name.map(orbstackIsName) ?? false
            case "bind": Source?.hasPrefix("/") ?? false
            default: ["tmpfs", "image", "npipe", "cluster"].contains(`Type`)
            }
        }
    }
    let Id: String, Names: [String]?, ImageID: String, State: String, Created: Int
    let Labels: [String: String]?
    let Mounts: [Mount]

    var labels: [String: String] { Labels ?? [:] }
    var run: String? { labels[OrbstackLabel.run] }
    /// A link adds names with two parts, such as `/web/db`.
    var ownName: String? { (Names ?? []).lazy.map { String($0.drop { $0 == "/" }) }.first(where: orbstackIsName) }
    var name: String { orbstackName(ownName ?? "") }
}

struct OrbstackContainer: Decodable, Equatable {
    struct Status: Decodable, Equatable {
        let Status: String, Running: Bool, Paused: Bool, Restarting: Bool, Dead: Bool, Pid: Int
        let StartedAt: String, FinishedAt: String
    }
    struct Settings: Decodable, Equatable { let Labels: [String: String]? }
    struct Restart: Decodable, Equatable { let Name: String }
    struct Host: Decodable, Equatable {
        let AutoRemove: Bool, RestartPolicy: Restart
        let NetworkMode: String, PidMode: String, IpcMode: String
        let VolumesFrom: [String]?, Links: [String]?
    }
    let Id: String, Created: String, Image: String
    let State: Status, Config: Settings, HostConfig: Host
    let ExecIDs: [String]?

    /// The IDs or names of the containers that this one needs. Docker never changes these after creation.
    var needs: [String] {
        let shared = [HostConfig.NetworkMode, HostConfig.PidMode, HostConfig.IpcMode].filter { $0.hasPrefix("container:") }.map { $0.dropFirst(10) }
        // These are `NAME:ro` and `/NAME:/OTHER/ALIAS`.
        let listed = ((HostConfig.VolumesFrom ?? []) + (HostConfig.Links ?? [])).map { $0.prefix { $0 != ":" } }
        return (shared + listed).map { String($0.drop { $0 == "/" }) }
    }
}

struct OrbstackVolume: Decodable, Equatable {
    struct Present: Decodable, Equatable { init(from decoder: Decoder) throws {} }
    let Name: String, Driver: String, Scope: String, Mountpoint: String
    let CreatedAt: String?
    let Labels: [String: String]?, Options: [String: String]?
    let ClusterVolume: Present?

    var labels: [String: String] { Labels ?? [:] }
    var run: String? { labels[OrbstackLabel.run] }
}

/// Docker's own rule for names. Anything else could control a terminal or change a request path.
func orbstackIsName(_ text: String) -> Bool {
    func plain(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) }
    let bytes = text.utf8
    return bytes.count <= 255 && bytes.first.map(plain) == true && bytes.allSatisfy { plain($0) || [45, 46, 95].contains($0) }
}
/// For display only. The words for a bad name are not a name themselves.
func orbstackName(_ text: String) -> String { orbstackIsName(text) ? text : "(name not shown)" }

/// The parts of an absolute path. Docker can keep `.` and `..` as somebody wrote them.
func orbstackPath(_ text: String) -> [Substring]? {
    guard text.hasPrefix("/") else { return nil }
    var parts: [Substring] = []
    for part in text.split(separator: "/") where part != "." {
        if part == ".." { _ = parts.popLast() } else { parts.append(part) }
    }
    return parts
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
        case .volume: orbstackIsName(id)
        case .run: UUID(uuidString: id) != nil
        }
        return valid && orbstackIsName(name) && orbstackIsTime(since) && (run == nil || UUID(uuidString: run!) != nil)
    }
}

/// Docker has no last-use time for a volume, so Lookout keeps its own record. The name contains the UUID of the run.
struct OrbstackSeen: Codable, Equatable {
    let name: String
    var run = ""      // From the volume's label. Until Docker listed the volume, the run of the first container that used it.
    var created = ""  // Empty until Docker listed the volume.
    var unusedSince: Int?
    /// A container of another run used it, so it is not private. This stays for as long as a volume has this name.
    var shared = false
    /// The name comes from a Mac path, which ignores case. The record then counts for each volume with the same letters.
    var anyCase: Bool?

    var isValid: Bool {
        orbstackIsName(name) && (created.isEmpty || OrbstackTime(created) != nil) && (unusedSince.map(orbstackIsTime) ?? true)
            && (run.isEmpty || UUID(uuidString: run) != nil)
    }
}

func orbstackIsID(_ text: String) -> Bool {
    text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}
/// Sizes come from Docker or from a file, so their sum can be too large for a number.
func orbstackSum(_ sizes: [Int]) -> Int { sizes.reduce(0) { sum, size in sum.addingReportingOverflow(max(size, 0)).overflow ? .max : sum + max(size, 0) } }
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

/// One reading. `now` is the earlier of the Mac and engine clocks at the start of the reading.
struct OrbstackInventory {
    static let day = 86400
    static let most = 50  // Removals in one check.

    var now: OrbstackTime
    let root: String  // Docker's data folder.
    let home: String  // The home folder on the Mac.
    var rows: [OrbstackRow]
    /// Nil if Docker gave no complete list. The volumes of a run can protect it, so nothing goes without this list.
    var volumes: [OrbstackVolume]? {
        didSet { devices = Dictionary((volumes ?? []).compactMap { volume in volume.Options?["device"].map { (volume.Name, $0) } }, uniquingKeysWith: { a, _ in a }) }
    }
    private(set) var devices: [String: String] = [:]  // By volume name: where a local volume really keeps its files.
    var unused: Set<String> = []  // Volumes for which Docker counts no user.
    var details: [String: OrbstackContainer] = [:]
    var imageLabels: [String: [String: String]] = [:]  // By image ID. A missing image has no entry.
    var needs: [String: [String]] = [:]  // By container ID. A container that was not checked has no entry.
    var seen: [OrbstackSeen] = []
    var trustedFrom = 0  // The record can miss what happened to volumes from before this time.
    var holds: [OrbstackHold] = []
    /// A reason that applies to all removals, such as consent for another engine.
    var block: OrbstackVerdict?

    /// The decision for each item, in the order of the lists. A check removes containers first, up to its limit.
    func decisions() -> (containers: [OrbstackVerdict], volumes: [OrbstackVerdict]) {
        var left = Self.most
        func limited(_ verdict: OrbstackVerdict) -> OrbstackVerdict {
            guard verdict == .remove else { return verdict }
            left -= 1
            return left >= 0 ? verdict : .wait("next-check", "It is ready, but one check removes at most \(Self.most) items.")
        }
        return (rows.map { limited(verdict(container: $0)) }, (volumes ?? []).map { limited(verdict(volume: $0)) })
    }

    // MARK: Containers

    /// A run ends as a whole. One active, held, recent or unclear member protects the others.
    func verdict(container row: OrbstackRow) -> OrbstackVerdict {
        if let reason = reasonToKeep(row) { return reason }
        let members = rows.filter { $0.Id == row.Id || sameRun($0.run, row.run) }
        for other in members where other.Id != row.Id {
            guard let reason = reasonToKeep(other) else { continue }
            let text = "Another container of the same test run must stay: \(other.name). \(reason.text)"
            return reason.action == .wait ? .wait("run-recent", text) : .protect("run-protected", text)
        }
        if let reason = veto(run: row.run) { return reason }
        for member in members {
            for other in rows where other.Id != member.Id {
                guard let needs = needs[other.Id] else {
                    return .protect("unchecked", "Lookout could not check whether another container needs it.")
                }
                if needs.contains(where: { member.Id.hasPrefix($0) || (member.Names ?? []).contains("/" + $0) }) {
                    return .protect("referenced", "Another container needs \(member.Id == row.Id ? "it" : "a container of its test run"): \(other.name).")
                }
            }
        }
        return block ?? .remove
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
        guard row.ownName != nil else { return .protect("unclear", "Docker did not give its name.") }
        guard let volumes else {
            return .protect("unclear", "Docker gave no complete volume list, so Lookout cannot see whether its test run must stay.")
        }
        guard row.Mounts.allSatisfy({ mount in mount.Type != "volume" || volumes.contains { $0.Name == mount.Name } }) else {
            return .protect("unclear", "Docker did not list one of its volumes.")
        }
        for volume in volumes {
            // Few volumes must stay, so this looks at the paths last.
            if let reason = veto(volume), uses(row, volume.Name) { return .protect(reason.code, "It uses a volume that must stay: \(orbstackName(volume.Name)). \(reason.text)") }
        }
        guard let detail = details[row.Id], detail.Id == row.Id, detail.Image == row.ImageID, detail.Config.Labels ?? [:] == labels else {
            return .protect("unclear", "Docker did not give full and matching details for it.")
        }
        let state = detail.State
        guard state.Status == "exited", !state.Running, !state.Paused, !state.Restarting, !state.Dead, state.Pid == 0,
              (detail.ExecIDs ?? []).isEmpty else {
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
        // Docker writes year 1 for a container that never ran or never finished.
        guard let created = OrbstackTime(detail.Created), created.seconds > 0, created.seconds == row.Created,
              let started = OrbstackTime(state.StartedAt), let finished = OrbstackTime(state.FinishedAt),
              created <= started, started <= finished, finished <= now else {
            return .protect("unclear", "Its creation, start and stop times do not make sense.")
        }
        guard finished.adding(Self.day) <= now else { return .wait("recent", "It stopped less than 24 hours ago.") }
        return nil
    }

    // MARK: Volumes

    func verdict(volume: OrbstackVolume) -> OrbstackVerdict {
        let labels = volume.labels, own = OrbstackLabel.own(labels), name = volume.Name
        if let reason = veto(volume) { return reason }
        let users = rows.filter { uses($0, name) }.count
        guard users == 0 else { return .protect("referenced", "\(users == 1 ? "1 container uses" : "\(users) containers use") it. Stopped containers count.") }
        guard !aliased(name) else { return .protect("referenced", "Another volume points to its files.") }
        guard unused.contains(name) else { return .protect("referenced", "Docker does not list it as unused.") }
        guard !own.isEmpty else {
            return .review("No container uses it and it has no Lookout label. It can hold a database. Lookout never removes it.")
        }
        guard Set(labels.keys) == [OrbstackLabel.volume, OrbstackLabel.run], labels[OrbstackLabel.volume] == "single-use-scratch" else {
            return .protect("unclear", "Its labels do not mark it only as single-use scratch storage.")
        }
        guard let run = volume.run, UUID(uuidString: run) != nil, orbstackIsName(name), name.contains(run) else {
            return .protect("unclear", "Its name must contain the UUID from its \(OrbstackLabel.run) label.")
        }
        guard Self.hasOneID(name) else {
            return .protect("unclear", "Its name contains more than one UUID, so Lookout cannot always tell which test run it belongs to.")
        }
        guard volume.Driver == "local", volume.Scope == "local", (volume.Options ?? [:]).isEmpty, volume.ClusterVolume == nil,
              volume.Mountpoint == path(name) else {
            return .protect("not-plain", "It is not plain local storage. It can point to other data.")
        }
        if let reason = veto(run: run) { return reason }
        guard !rows.contains(where: { sameRun($0.run, run) }) else { return .wait("run-exists", "Containers of its test run still exist.") }
        guard let text = volume.CreatedAt, let created = OrbstackTime(text), created.seconds > 0, created <= now else {
            return .protect("unclear", "Its creation time does not make sense.")
        }
        let record = seen.first { $0.name == name }
        guard record?.shared != true else { return .protect("shared", "A container outside its test run used it.") }
        guard created.seconds > trustedFrom else {
            return .protect("history", "Lookout lost its earlier record, so it cannot know whether another run used it.")
        }
        guard created.adding(Self.day) <= now else { return .wait("recent", "It is less than 24 hours old.") }
        guard let record, record.created == text, let since = record.unusedSince, since >= created.seconds,
              OrbstackTime(seconds: since).adding(Self.day) <= now else {
            return .wait("watching", "The daily check must see it unused for 24 hours first.")
        }
        return block ?? .remove
    }

    /// Without a volume list, only the name tells whose volume a container uses. Two UUIDs, also if they overlap, name no single run.
    private static func hasOneID(_ name: String) -> Bool {
        name.indices.filter { UUID(uuidString: String(name[$0...].prefix(36))) != nil }.count == 1
    }

    func path(_ name: String) -> String { root + "/volumes/" + name + "/_data" }

    /// Mounts of stopped containers count too. A bind mount, or another volume with a `device` option, can reach the same
    /// files by path, and Docker does not count that.
    private func uses(_ row: OrbstackRow, _ name: String) -> Bool {
        row.Mounts.contains { mount in
            guard mount.Type == "volume", let other = mount.Name else { return mount.Type == "bind" && overlaps(mount.Source ?? "", name) }
            return other == name || devices[other].map { overlaps($0, name) } == true || (devices[name] != nil && overlaps(path(other), name))
        }
    }

    /// Where a path leads. All ways to write one path give the same place.
    private struct Place {
        /// The parts below the folder with all volumes, starting with a volume name. Empty: that folder, or one above it.
        var below: [String]?
        var onMac: [String]?  // The parts of any other path.
        var folds = false     // Written as a Mac path, so the case of a volume name can be wrong.

        /// True if one place contains the other.
        func meets(_ other: Self) -> Bool {
            if let below, let theirs = other.below {
                let folds = folds || other.folds
                if zip(below, theirs).allSatisfy({ $0 == $1 || (folds && $0.lowercased() == $1.lowercased()) }) { return true }
            }
            guard let onMac, let theirs = other.onMac else { return false }
            return zip(onMac, theirs).allSatisfy(==)
        }
    }
    private final class Places { var known: [String: Place] = [:] }
    private let places = Places()  // Containers and volumes repeat the same paths many times.

    /// The Mac ignores case. Linux sees its files below `/mnt/mac`, and macOS also shows them below `/System/Volumes/Data`.
    private static func mac(_ parts: [String]) -> [String] {
        var path = parts.map { $0.lowercased() }
        for front in [["mnt", "mac"], ["system", "volumes", "data"]] {
            if path.starts(with: front) { path.removeFirst(front.count) } else if front.starts(with: path) { return [] }
        }
        return path
    }

    /// Docker's own folder must match exactly. OrbStack shows the files of each volume in `~/OrbStack/docker/volumes/NAME`.
    private func place(_ source: String) -> Place? {
        if let known = places.known[source] { return known }
        guard let parts = orbstackPath(source)?.map(String.init), let all = orbstackPath(root + "/volumes")?.map(String.init) else { return nil }
        let mac = Self.mac(parts), folder = orbstackPath(home).map { Self.mac($0.map(String.init)) + ["orbstack", "docker", "volumes"] }
        var place = Place(onMac: mac)
        if parts.starts(with: all) {
            place = Place(below: Array(parts.dropFirst(all.count)))
        } else if let folder, mac.starts(with: folder) {
            let rest = Array(parts.suffix(mac.count - folder.count))
            place = Place(below: rest.isEmpty ? [] : [rest[0], "_data"] + rest.dropFirst(), folds: true)
        } else if all.starts(with: parts) || folder?.starts(with: mac) == true {
            place.below = []
        }
        places.known[source] = place
        return place
    }

    /// True if a path contains files of the volume, or is inside it.
    private func overlaps(_ source: String, _ name: String) -> Bool {
        guard let place = place(source) else { return false }
        return place.meets(Place(below: [name])) || devices[name].flatMap(self.place)?.meets(place) == true
    }

    private func aliased(_ name: String) -> Bool { devices.contains { $0.key != name && overlaps($0.value, name) } }

    /// True if a container can use a volume that this reading cannot name. A bind mount above the volume folder reaches all
    /// volumes, and a volume that Docker did not list can be another name for the files of one that it did not list either.
    var hidesUse: Bool {
        let names = volumes.map { Set($0.map(\.Name)) }
        return rows.contains { row in
            row.Mounts.contains { mount in
                if mount.Type == "volume" { return names?.contains(mount.Name ?? "") != true }
                return names == nil && mount.Type == "bind" && place(mount.Source ?? "")?.below?.isEmpty == true
            }
        }
    }

    /// The next record of each marked volume. Shared use counts in every reading. Only a complete reading can show that a
    /// volume is unused, or that it is gone.
    func observed(_ old: [OrbstackSeen], at time: Int, complete: Bool) -> [OrbstackSeen] {
        var next = old
        var listed: [String: OrbstackVolume] = [:]
        for volume in volumes ?? [] where volume.labels[OrbstackLabel.volume] != nil && orbstackIsName(volume.Name) { listed[volume.Name] = volume }
        let sharedOnMac = Set(old.filter { $0.shared && $0.anyCase == true }.map { $0.name.lowercased() })
        if complete { next.removeAll { listed[$0.name] == nil } }
        let known = Set(next.map(\.name)), names = Set((volumes ?? []).map(\.Name)), macNames = Set(names.map { $0.lowercased() })
        var new = Set(listed.keys), fromMac: Set<String> = []
        // A volume that Docker did not list has no labels here. Its name must have the one UUID that every removal needs.
        for mount in rows.flatMap(\.Mounts) {
            let source = mount.Type == "volume" ? nil : mount.Source.flatMap(place), folds = source?.folds == true
            guard let name = mount.Type == "volume" ? mount.Name : source?.below?.first,
                  folds ? !macNames.contains(name.lowercased()) : !names.contains(name), orbstackIsName(name), Self.hasOneID(name) else { continue }
            new.insert(name)
            if folds { fromMac.insert(name) }
        }
        next += new.subtracting(known).sorted().map { OrbstackSeen(name: $0) }
        for index in next.indices {
            let name = next[index].name, users = rows.filter { uses($0, name) }
            if fromMac.contains(name) { next[index].anyCase = true }
            if let run = listed[name]?.run, UUID(uuidString: run) != nil {
                // The label decides whose volume it is. A new volume with this name can belong to another run.
                if !next[index].run.isEmpty, !sameRun(next[index].run, run) { next[index].shared = true }
                next[index].run = run
            } else if next[index].run.isEmpty {
                next[index].run = users.lazy.compactMap(\.run).first { belongs($0, name) } ?? ""
            }
            let run = next[index].run
            if users.contains(where: { !sameRun($0.run, run) }) || aliased(name) || sharedOnMac.contains(name.lowercased()) { next[index].shared = true }
            let created = listed[name]?.CreatedAt ?? next[index].created
            // A time from the future, or from before the volume existed, starts again.
            let first = OrbstackTime(created)?.seconds
            let since = next[index].created == created ? next[index].unusedSince.flatMap { $0 <= time && $0 >= first ?? 0 ? $0 : nil } : nil
            next[index].created = first == nil ? "" : created
            if next[index].shared || !users.isEmpty || rows.contains(where: { sameRun($0.run, run) }) {
                next[index].unusedSince = nil
            } else if complete {
                next[index].unusedSince = unused.contains(name) ? since ?? time : nil
            }
        }
        return next
    }

    // MARK: Runs

    /// A reason that also protects every container that uses the volume, and the rest of its run.
    private func veto(_ volume: OrbstackVolume) -> OrbstackVerdict? {
        let own = OrbstackLabel.own(volume.labels)
        if held(.volume, volume.Name, run: volume.run) { return .protect("held", "You told Lookout to keep it.") }
        if own.contains(OrbstackLabel.keep) || own.contains(OrbstackLabel.debug) { return .protect("keep-label", "It has a keep or debug label.") }
        guard own.isSubset(of: [OrbstackLabel.volume, OrbstackLabel.run]) else { return .protect("unclear", "It has an unknown Lookout label.") }
        return nil
    }

    private func veto(run: String?) -> OrbstackVerdict? {
        for volume in volumes ?? [] {
            guard let reason = veto(volume), sameRun(volume.run, run) || belongs(run, volume.Name) else { continue }
            return .protect("run-protected", "A volume of the same test run must stay: \(orbstackName(volume.Name)). \(reason.text)")
        }
        return nil
    }

    private func held(_ kind: OrbstackHold.Kind, _ id: String, run: String?) -> Bool {
        holds.contains { hold in
            (hold.kind == kind && hold.id == id) || sameRun(hold.run, run) || (hold.kind == .run && sameRun(hold.id, run))
        }
    }

    /// UUIDs ignore case. Anything else names no run, so two empty labels are not the same run.
    func sameRun(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b, a.lowercased() == b.lowercased() else { return false }
        return UUID(uuidString: a) != nil
    }

    private func belongs(_ run: String?, _ name: String) -> Bool {
        guard let run, UUID(uuidString: run) != nil else { return false }
        return name.lowercased().contains(run.lowercased())
    }
}
