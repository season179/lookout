// The saved disk alerts and the facts that each one supports. No windows and no notifications.
import Foundation

/// One saved alert. Alerts from older versions have only a time, free space, a level and alert text.
struct DiskEvent: Decodable, Equatable {
    struct Item: Decodable, Equatable {
        let name: String, status: String, bytes: Int64, growth: Int64, comparable: Bool
    }
    struct Group: Decodable, Equatable { let name: String, bytes: Int64 }
    struct Recent: Decodable, Equatable { let groups: [Group], partial: Bool }
    /// Growth inside Docker. It has its own period. Each part can be missing without the others.
    struct Docker: Decodable, Equatable {
        /// Growth of the writable layers of running containers.
        let start: Int64, end: Int64, groups: [Group]
        /// Nil when Lookout could not compare that total.
        let images: Int64?, buildCache: Int64?, volumes: Int64?
        /// Each names a part or container that has no comparison, with the reason.
        let failures: [String]
        let containersAvailable: Bool
        /// False for alerts from versions that measured running containers only.
        let hasTotals: Bool

        private enum Field: String, CodingKey {
            case start, end, groups, images, buildCache, volumes, failures, containersAvailable
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            func growth(_ field: Field) -> Int64? {
                (try? fields.decode(Int64.self, forKey: field)).flatMap { $0 >= 0 ? $0 : nil }
            }
            start = try fields.decode(Int64.self, forKey: .start)
            end = try fields.decode(Int64.self, forKey: .end)
            groups = try fields.decode([Group].self, forKey: .groups)
            images = growth(.images)
            buildCache = growth(.buildCache)
            volumes = growth(.volumes)
            failures = (try? fields.decode([String].self, forKey: .failures)) ?? []
            // Versions without this field saved an event only when the comparison worked.
            containersAvailable = fields.contains(.containersAvailable)
                ? (try? fields.decode(Bool.self, forKey: .containersAvailable)) ?? false : true
            hasTotals = [.images, .buildCache, .volumes, .containersAvailable].contains { fields.contains($0) }
        }
    }
    /// The sample before this alert. `scanned` is the time of its inventory, which can be much earlier.
    struct Previous: Equatable { let now: Date, free: Int64, scanned: Date }

    /// Identifies the row in the window. `id` is nil for older alerts, which no notification can name.
    fileprivate(set) var key: String
    let id: String?
    let now: Date
    let finished: Date?
    let alerts: [String]
    let free: Int64?
    let level: String?
    let spike: Bool
    let previous: Previous?
    let items: [Item]?
    let recent: Recent?
    let docker: Docker?

    private enum Field: String, CodingKey {
        case id, now, finished, alerts, free, level, spike, previousNow, previousFree, previousScanned, items, recent, docker
    }

    /// Needs only a time and alert text. Any other damaged value becomes missing evidence.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        func optional<T: Decodable>(_ field: Field) -> T? { try? fields.decode(T.self, forKey: field) }
        func time(_ field: Field) -> Date? {
            guard let t: Double = optional(field), (0..<253_402_300_800).contains(t) else { return nil }
            return Date(timeIntervalSince1970: t)
        }
        func amount(_ field: Field) -> Int64? { optional(field).flatMap { $0 >= 0 ? $0 : nil } }

        guard let now = time(.now) else {
            throw DecodingError.dataCorruptedError(forKey: .now, in: fields, debugDescription: "invalid time")
        }
        self.now = now
        alerts = try fields.decode([String].self, forKey: .alerts)
        id = canonicalID(optional(.id) ?? "")
        key = id ?? "\(now.timeIntervalSince1970) \(alerts)"
        finished = time(.finished).flatMap { $0 >= now ? $0 : nil }
        free = amount(.free)
        level = optional(.level)
        spike = optional(.spike) ?? false
        if let then = time(.previousNow), let free = amount(.previousFree), let scanned = time(.previousScanned),
           scanned <= then, then <= now {
            previous = Previous(now: then, free: free, scanned: scanned)
        } else {
            previous = nil
        }
        items = optional(.items).flatMap { (items: [Item]) in
            items.allSatisfy { $0.bytes >= 0 && $0.growth >= 0 } ? items : nil
        }
        recent = optional(.recent).flatMap { (recent: Recent) in
            recent.groups.allSatisfy { $0.bytes > 0 } ? recent : nil
        }
        docker = optional(.docker).flatMap { (docker: Docker) in
            guard docker.start >= 0, docker.start <= docker.end, docker.end < 253_402_300_800,
                  docker.groups.allSatisfy({ $0.bytes >= 0 }) else { return nil }
            return docker
        }
    }
}

func canonicalID(_ text: String) -> String? { UUID(uuidString: text)?.uuidString }

enum History: Equatable {
    /// Newest first.
    case events([DiskEvent])
    case absent, unreadable

    var events: [DiskEvent] { if case .events(let events) = self { events } else { [] } }

    /// Finds exactly this alert. The caller must never show another one in its place.
    func event(id: String) -> DiskEvent? {
        guard let id = canonicalID(id) else { return nil }
        return events.first { $0.id == id }
    }

    static var file: String {
        (ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()) + "/.local/state/lookout/latest.json"
    }

    /// Reads one open file, so a replacement during the read cannot mix two reports.
    static func load(_ path: String = file) -> History {
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return errno == ENOENT ? .absent : .unreadable }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        // Checked again after the read, because the file can grow.
        let limit = 8_000_000
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= limit,
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit
        else { return .unreadable }
        return parse(data)
    }

    static func parse(_ data: Data) -> History {
        struct Entry: Decodable {
            let event: DiskEvent?
            init(from decoder: Decoder) { event = try? DiskEvent(from: decoder) }
        }
        struct Report: Decodable { let events: [Entry]? }
        guard let report = try? JSONDecoder().decode(Report.self, from: data) else { return .unreadable }
        var keys: Set<String> = []
        return .events((report.events ?? []).compactMap(\.event).map { event in
            var event = event
            while !keys.insert(event.key).inserted { event.key += "+" }
            return event
        }.reversed())
    }
}

// MARK: - What the window and the notification say

extension DiskEvent {
    /// Free space lost since the previous sample. Negative when space was gained, nil when it was not recorded.
    var drop: Int64? { free.flatMap { free in previous.map { $0.free - free } } }

    private var suddenDrop: Int64? { spike ? drop.flatMap { $0 > 0 ? $0 : nil } : nil }

    var title: String {
        suddenDrop.map { "Free space fell by " + size($0) } ?? alerts.first { !olderAlerts.contains($0) } ?? alerts.first ?? "Disk alert"
    }

    /// The inventory comparison starts before the free-space comparison, so it covers a longer period.
    var inventoryIsOlder: Bool { previous.map { $0.scanned < $0.now } ?? false }

    private static let inventorySuffix = " since the last inventory."

    /// After a sudden drop, alerts about growth that can be older than the drop. They must not look like its cause.
    private var olderAlerts: [String] {
        spike && inventoryIsOlder ? alerts.filter { $0.hasSuffix(Self.inventorySuffix) } : []
    }

    /// Older alerts that no row of the inventory section repeats.
    var unlistedOlderAlerts: [String] {
        olderAlerts.filter { alert in alert != title && !growth.contains { alert.hasPrefix($0.name + " grew by ") } }
    }

    /// Older alerts have no evidence. One message says so, in place of every missing fact.
    var legacyNote: String? {
        id == nil ? "This alert is from an older version of Lookout. It saved only the time, the free space and the alert." : nil
    }

    /// Alert text that adds to the title. The exact drop replaces the general text about its 10 GB limit.
    /// Older growth appears only in the section that shows its period.
    var details: [String] {
        alerts.filter { $0 != title && !olderAlerts.contains($0) && !(suddenDrop != nil && $0.hasPrefix("Free space fell by at least ")) }
    }

    var change: String {
        guard let drop, let previous, let free else { return "Not recorded" }
        let amount = drop == 0 ? "No change" : size(abs(drop)) + (drop > 0 ? " less" : " more")
        return "\(amount) (\(size(previous.free)) to \(size(free)))"
    }

    /// The time between the two free-space samples.
    var window: String { previous.map { period($0.now, now) } ?? "Not recorded" }

    var remaining: String {
        let level = ["ok": "Normal", "warning": "Low", "critical": "Critically low"][level ?? ""]
        return [free.map(size) ?? "Not recorded", level].compactMap { $0 }.joined(separator: " · ")
    }

    /// The drop and free space come first. Older growth comes last, with its own period. Folders and containers
    /// appear only in the report.
    var notificationBody: String {
        let fell = suddenDrop.flatMap { _ in previous.map { title + " in " + length($0.now, now) + "." } }
        let older = olderAlerts.filter { $0 != title }.map { alert in
            previous.map { "Separately, " + alert.dropLast(Self.inventorySuffix.count) + " over " + length($0.scanned, finished ?? now) + "." } ?? alert
        }
        return ([fell ?? title] + details + [free.map { size($0) + " is free." }].compactMap { $0 } + older)
            .joined(separator: " ")
    }

    /// Titles the changes that belong to the free-space comparison. Nil when there was nothing to compare with.
    var matchedTitle: String? {
        previous.map { _ in suddenDrop == nil ? "Since the previous sample" : "Around the time of the drop" }
    }

    // Docker

    /// Docker is read within seconds of each free-space sample. If either end is further away than this allows,
    /// the two periods differ and the report shows them apart.
    var dockerIsNearSample: Bool {
        guard let docker, let previous else { return true }
        // Without a comparison, the times cover one reading, and the section only says what is missing.
        guard dockerPeriod != nil else { return true }
        return abs(Double(docker.start) - previous.now.timeIntervalSince1970) <= 30
            && abs(Double(docker.end) - now.timeIntervalSince1970) <= 30
    }

    /// Ranked growth. Lookout measures it inside the Docker VM, so it is not the same as Mac disk space.
    var dockerGrowth: [Group] {
        guard let docker, docker.containersAvailable else { return [] }
        return docker.groups.filter { $0.bytes > 0 }.sorted { ($1.bytes, $0.name) < ($0.bytes, $1.name) }
    }

    /// Growth is nil for a total that could not be compared. Empty for alerts that never had totals.
    var dockerTotals: [(name: String, growth: Int64?)] {
        guard let docker, docker.hasTotals else { return [] }
        return [("Images", docker.images), ("Build cache", docker.buildCache), ("Volumes", docker.volumes)]
    }

    /// The largest single Docker amount, used only to order the sections.
    var dockerLargest: Int64 { (dockerTotals.compactMap(\.growth) + dockerGrowth.map(\.bytes)).max() ?? 0 }

    /// Nil when nothing was compared, because the saved times then cover one reading only.
    var dockerPeriod: String? {
        guard let docker, docker.containersAvailable || dockerTotals.contains(where: { $0.growth != nil }) else { return nil }
        return period(Date(timeIntervalSince1970: Double(docker.start)), Date(timeIntervalSince1970: Double(docker.end)))
    }

    /// Says why no containers are listed, or nil when some are.
    var dockerGap: String? {
        guard let docker else { return "Not available. Lookout could not compare Docker sizes for this alert." }
        guard docker.containersAvailable else { return "Not available. Lookout could not compare running containers." }
        guard dockerGrowth.isEmpty else { return nil }
        let partial = docker.failures.contains { $0.hasPrefix("Container ") || $0.hasPrefix("Running containers:") }
        return partial ? "No growth found in the running containers that Lookout could compare."
            : "No growth found in running containers."
    }

    /// Parts and containers without a comparison, each with its reason.
    var dockerFailures: [String] {
        guard let docker else { return [] }
        return docker.hasTotals ? docker.failures : ["Images, build cache and volumes: not measured by the Lookout version that saved this alert"]
    }

    var dockerNote: String? {
        guard dockerLargest > 0 else { return nil }
        return (dockerGrowth.isEmpty ? "" : "Lookout lists up to 10 running containers. ")
            + "These sizes are from inside Docker. The space used on this Mac can differ. "
            + "Images, build cache and containers can share storage. Do not add these amounts together."
    }

    // New files

    /// Says why no folders are listed, or nil when some are.
    var recentGap: String? {
        if let recent {
            guard recent.groups.isEmpty else { return nil }
            return recent.partial ? "No new files found, but the search was incomplete." : "No new files found in the folders Lookout checked."
        }
        return spike ? "Not available. Lookout could not list new files for this alert."
            : "Not checked. Lookout looks for new files only after a sudden drop."
    }

    /// The limits of the search apply even when it found nothing.
    var recentNote: String? {
        guard let recent else { return nil }
        return (recent.partial && !recent.groups.isEmpty ? "This list is incomplete. " : "")
            + (recent.groups.isEmpty ? "Lookout" : "Lookout lists up to 10 folders. It")
            + " skips protected folders such as Desktop, Documents and Downloads. It excludes deleted files, files changed "
            + "after the sample, growth of older files, swap and snapshots. Shared storage can affect these sizes."
    }

    // Inventory

    /// Ranked growth between two inventories. This is a different period from `window`.
    var growth: [Item] {
        (items ?? []).filter { $0.status == "ok" && $0.comparable && $0.growth > 0 }
            .sorted { ($1.growth, $0.name) < ($0.growth, $1.name) }
    }

    /// Sizes are measured after the sample, until `finished`.
    var growthPeriod: String? {
        guard items != nil else { return nil }
        return previous.map { period($0.scanned, finished ?? now) } ?? "Period not recorded"
    }

    var growthGap: String? {
        guard let items else { return "Not available for this alert." }
        guard growth.isEmpty else { return nil }
        return items.contains { $0.status == "ok" && $0.comparable }
            ? "No location with two measurements grew." : "There is no earlier measurement to compare with."
    }

    var growthNote: String? {
        guard !growth.isEmpty else { return nil }
        let start = suddenDrop == nil ? "the previous sample" : "the drop"
        return (inventoryIsOlder ? "This period starts before \(start), so growth here may be older. " : "")
            + "Locations can share storage. Do not add these amounts together."
    }

    /// Locations without a usable comparison, with the reason first.
    var unmeasured: [String] {
        func names(_ reason: String, _ match: (Item) -> Bool) -> String? {
            let names = (items ?? []).filter(match).map(\.name)
            return names.isEmpty ? nil : reason + ": " + names.joined(separator: ", ")
        }
        return [
            names("Could not be measured") { $0.status != "ok" && $0.status != "missing" },
            names("Not found") { $0.status == "missing" },
            // Without any comparison, the section already says so.
            growthGap == nil || (items ?? []).contains { $0.comparable }
                ? names("No earlier measurement") { $0.status == "ok" && !$0.comparable } : nil,
        ].compactMap { $0 }
    }
}

/// Decimal units, rounded down so that an amount below a limit never appears to reach it.
func size(_ bytes: Int64) -> String {
    let (unit, name, digits): (Decimal, String, Int) = switch bytes {
    case 1_000_000_000...: (1_000_000_000, "GB", 2)
    case 1_000_000...: (1_000_000, "MB", 1)
    case 1_000...: (1_000, "KB", 0)
    default: (1, bytes == 1 ? "byte" : "bytes", 0)
    }
    return (Decimal(bytes) / unit).formatted(.number.precision(.fractionLength(digits)).rounded(rule: .down)) + " " + name
}

func length(_ start: Date, _ end: Date) -> String {
    Duration.seconds(end.timeIntervalSince(start).rounded())
        .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
}

func period(_ start: Date, _ end: Date) -> String {
    let format = DateIntervalFormatter()
    format.dateStyle = .medium
    format.timeStyle = .short
    return format.string(from: start, to: end) + " (" + length(start, end) + ")"
}
