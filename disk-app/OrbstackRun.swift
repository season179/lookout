// Reads one OrbStack engine, and removes what the policy allows. Everything outside comes through OrbstackHost.
import Foundation

enum OrbstackReply {
    case answer(Int, Data)
    case unsent(String)  // No connection, so the engine did not get the request.
    case lost(String)    // The engine can have done the work.
}

struct OrbstackHost {
    /// Path below the API version, and a time limit in seconds.
    var get: (String, Double) -> OrbstackReply
    var delete: (String, Double) -> OrbstackReply
    var wall: () -> Double
    /// Counts sleep too, and never moves back.
    var steady: () -> Double
    var freeSpace: () -> Int?
    var home: String
    var clock: () -> OrbstackState.Clock
    /// Nil if there is no file. An error means that the file cannot be trusted.
    var settings: () throws -> OrbstackSettings?
    var state: () throws -> OrbstackState?
    /// Keeps a damaged state file under another name.
    var setAside: () throws -> Void
    /// Runs the body while no other process can change the settings.
    var exclusive: (() throws -> Void) throws -> Void
    var save: (OrbstackState) throws -> Void
}

struct OrbstackSettings: Codable, Equatable {
    var version = 1
    var enabled = false
    var engine: String?  // Consent covers one engine. A new engine needs a new decision.
    var since = 0  // The last time that cleanup was turned on. 0: never.
    var keep: [OrbstackHold] = []

    var isValid: Bool {
        version == 1 && orbstackIsTime(since) && keep.count <= 500 && keep.allSatisfy(\.isValid)
            && (engine.map { UUID(uuidString: $0) != nil } ?? !enabled)
    }
}

struct OrbstackAction: Codable, Equatable {
    enum Status: String, Codable {
        case requested  // Saved before the request. If it is still here later, the check was interrupted.
        case removed, gone, kept, failed, unknown
    }
    let kind: OrbstackHold.Kind
    let id: String
    let name: String
    let created: String
    let bytes: Int?  // Docker's estimate before the request.
    var status: Status
    var detail: String

    /// The kind and the ID become a part of a request path.
    var isValid: Bool { orbstackIsName(name) && (kind == .container ? orbstackIsID(id) : kind == .volume && orbstackIsName(id)) }
}

/// Why an item with a Lookout label stayed.
struct OrbstackStay: Codable, Equatable { let kind: OrbstackHold.Kind, name: String, code: String, reason: String }

struct OrbstackResult: Codable {
    enum Outcome: String, Codable { case running, complete, partial, unavailable, skipped, interrupted }
    let started: Int
    var engine: String?
    var finished: Int?
    var outcome = Outcome.running
    var problems: [String] = []
    var counts: [String: Int] = [:]   // All items by kind and code, such as "volume-referenced".
    var stayed: [OrbstackStay] = []   // The first 20 items with a Lookout label.
    var actions: [OrbstackAction] = []
    var freeBefore: Int?, freeAfter: Int?
}

struct OrbstackState: Codable {
    /// Finds a changed clock between two checks. The steady time is only comparable within one boot.
    struct Clock: Codable, Equatable { let boot: String, wall: Int, steady: Int }
    static let most = 500  // Volume records.
    static let skew = 60   // The engine clock can be this many seconds ahead of the Mac clock.
    var version = 1
    var attempted = 0
    var due: Int
    var clock: Clock
    var volumes: [OrbstackSeen] = []
    /// Lookout can have lost its record of shared use for volumes from before this time, by the engine clock. They stay for good.
    var trustedFrom = 0
    var results: [OrbstackResult] = []  // The newest is last.

    /// A new start. It keeps the evidence of shared use and forgets how long volumes were unused.
    /// `lost`: earlier evidence can be missing. `moved`: the clock changed.
    init(after old: Self? = nil, lost: Bool = false, moved: Bool = false, at clock: Clock) {
        (due, self.clock, results) = (clock.wall, clock, old?.results ?? [])
        trustedFrom = old?.trustedFrom ?? 0
        volumes = (old?.volumes ?? []).map { OrbstackSeen(name: $0.name, run: $0.run, created: $0.created, shared: $0.shared, anyCase: $0.anyCase) }
        if lost || (moved && trustedFrom > 0) { distrust(at: clock.wall) }
    }

    /// Protects every volume that can exist at this time. It never ends an earlier protection.
    mutating func distrust(at time: Int) { trustedFrom = max(trustedFrom, time + Self.skew) }

    var isValid: Bool {
        version == 1 && [attempted, due, trustedFrom, clock.wall, clock.steady].allSatisfy(orbstackIsTime) && results.count <= 14
            && volumes.count <= Self.most && volumes.allSatisfy(\.isValid) && Set(volumes.map(\.name)).count == volumes.count
            && results.allSatisfy { result in
                orbstackIsTime(result.started) && result.actions.count <= OrbstackInventory.most && result.actions.allSatisfy(\.isValid)
                    && result.counts.values.allSatisfy { (0...1_000_000).contains($0) }
            }
    }

    func clockChanged(_ now: Clock) -> Bool {
        if max(attempted, clock.wall) > now.wall || due > now.wall + OrbstackInventory.day + 300 { return true }
        return !now.boot.isEmpty && clock.boot == now.boot && abs((now.wall - clock.wall) - (now.steady - clock.steady)) > 600
    }

    mutating func add(_ result: OrbstackResult) { results = Array((results + [result]).suffix(14)) }

    /// Shared volumes come first, so a full record never drops one for an ordinary volume.
    mutating func remember(_ seen: [OrbstackSeen], at time: Int) {
        let shared = seen.filter(\.shared)
        if shared.count > Self.most { distrust(at: time) }
        volumes = Array((shared + seen.filter { !$0.shared }).prefix(Self.most))
    }

    /// Drops the oldest results until the file fits. The last result and all volume records stay.
    func fitting(_ bytes: Int = 900_000) -> Self {
        var next = self
        while next.results.count > 1, (try? JSONEncoder().encode(next).count) ?? 0 > bytes { next.results.removeFirst() }
        return next
    }
}

/// What the saved files allow now. The preview and the daily check both start here.
struct OrbstackTrust {
    let settings: OrbstackSettings
    let state: OrbstackState  // What a check starts with.
    let damaged: Bool
    /// The next check starts over: it removes nothing and waits a day.
    let doubt: String?

    init(_ host: OrbstackHost) throws {
        settings = try host.settings() ?? OrbstackSettings()
        let clock = host.clock()
        var saved: OrbstackState?, damaged = false
        do { saved = try host.state() } catch OrbstackProblem.damaged { damaged = true }
        let moved = saved?.clockChanged(clock) ?? false, missing = saved == nil && (settings.enabled || settings.since > 0)
        self.damaged = damaged
        doubt = damaged ? "The record of earlier checks is damaged." : !settings.enabled ? nil
            : missing ? "The record of earlier checks is missing." : moved ? "The Mac clock changed." : nil
        if let saved, settings.enabled, doubt == nil { state = saved } else {
            state = OrbstackState(after: saved, lost: damaged || missing, moved: moved, at: clock)
        }
    }
}

enum OrbstackProblem: Error, Equatable {
    case unavailable(String)  // No usable engine. Nothing is known.
    case damaged(String)      // A saved file is not valid.
    case incomplete(String)   // One answer is missing or not valid.
    case absent
    case stop(String)         // The check must end now.

    var text: String {
        switch self {
        case .unavailable(let text), .damaged(let text), .incomplete(let text), .stop(let text): text
        case .absent: "It no longer exists."
        }
    }
}

final class OrbstackRunner {
    static let readTime = 45.0  // No request starts after this many seconds, except to settle a lost reply.
    static let removeTime = 10.0
    static let planTime = 10.0  // A removal uses only readings from the last 10 seconds. This also limits the time that it holds the lock.

    private let host: OrbstackHost
    private let engine: String?
    private let startWall: Double, startSteady: Double
    private(set) var info: OrbstackInfo?
    private(set) var problems: [String] = []

    private var state: OrbstackState
    private var checking = false
    private var missing: String?  // A listed container for which the last reading got no details.
    private var needs: [String: [String]] = [:], labels: [String: [String: String]] = [:]  // These never change for an ID.

    /// `engine` is the engine that the user agreed to. A preview accepts any local OrbStack engine.
    init(_ host: OrbstackHost, engine: String?, state: OrbstackState? = nil) {
        self.host = host
        self.engine = engine
        self.state = state ?? OrbstackState(at: host.clock())
        startWall = host.wall()
        startSteady = host.steady()
    }

    // MARK: Reading

    private var lockedSince: Double?
    private var left: Double {
        let now = host.steady(), all = Self.readTime - (now - startSteady)
        return min(all, lockedSince.map { Self.planTime - (now - $0) } ?? all)
    }
    /// One timeline for the whole check. A change of the Mac clock does not move it.
    private var time: Double { startWall + host.steady() - startSteady }
    private var clockMoved: Bool { abs((host.wall() - startWall) - (host.steady() - startSteady)) > 30 }

    /// `absent`: the caller handles an item that is gone. Everywhere else, 404 is a missing answer.
    private func ask<T: Decodable>(_ path: String, _ what: String, seconds: Double = 5, absent: Bool = false) throws -> T {
        guard left > 0 else { throw OrbstackProblem.stop("The time limit was reached.") }
        switch host.get(path, min(seconds, left)) {
        case .answer(200, let data):
            guard let value = try? JSONDecoder().decode(T.self, from: data) else {
                throw OrbstackProblem.incomplete("Docker's answer about \(what) is not valid.")
            }
            return value
        case .answer(404, _) where absent: throw OrbstackProblem.absent
        case .answer(let code, _): throw OrbstackProblem.incomplete("Docker refused to answer about \(what) (HTTP \(code)).")
        case .unsent(let why): throw OrbstackProblem.unavailable("Cannot reach OrbStack: \(why)")
        case .lost(let why): throw OrbstackProblem.incomplete("Docker did not answer about \(what): \(why)")
        }
    }

    /// Checks who answers, and that all clocks agree.
    @discardableResult
    func identify() throws -> (count: Int, now: OrbstackTime) {
        let found: OrbstackInfo
        do { found = try ask("/info", "the engine") } catch OrbstackProblem.incomplete(let why) {
            throw OrbstackProblem.unavailable(why + " Lookout needs OrbStack with Docker API 1.52 or later.")
        }
        guard found.Name == "orbstack", found.OperatingSystem == "OrbStack", UUID(uuidString: found.ID) != nil else {
            throw OrbstackProblem.unavailable("The engine is not OrbStack.")
        }
        guard found.hasClearRoot else { throw OrbstackProblem.unavailable("OrbStack did not give a usable path for its data folder.") }
        guard ["", "inactive"].contains(found.Swarm.LocalNodeState) else {
            throw OrbstackProblem.unavailable("The engine is part of a Docker swarm.")
        }
        guard found.ID == engine ?? found.ID, found.ID == info?.ID ?? found.ID else {
            throw OrbstackProblem.unavailable("This is a different OrbStack engine. Run lookout orbstack enable again.")
        }
        info = found
        guard !clockMoved else { throw OrbstackProblem.stop("The Mac clock changed during the check.") }
        let wall = time
        guard let time = OrbstackTime(found.SystemTime), abs(Double(time.seconds) - wall) <= Double(OrbstackState.skew) else {
            throw OrbstackProblem.unavailable("The OrbStack clock and the Mac clock do not agree.")
        }
        let mac = OrbstackTime(seconds: Int(wall), nanos: Int((wall - wall.rounded(.down)) * 1e9))
        return (found.Containers, min(time, mac))
    }

    /// All volumes and all containers, without details. Docker has no single answer with both, so the parts must agree:
    /// the engine's own container count before and after, and a listed volume for each mount and for each unused volume.
    private func snapshot() throws -> OrbstackInventory {
        for turn in 1...3 {
            let before = try identify()
            // `all` is evidence as soon as Docker gives it. Decisions also need the list of unused volumes.
            var all: [OrbstackVolume]?, volumes: [OrbstackVolume]?, unused: [OrbstackVolume] = []
            // Without this list, all volumes of today can stay for good. So Lookout asks twice, before it reads the containers.
            for last in [false, true] where volumes == nil {
                do {
                    all = try self.volumes()
                    unused = try self.volumes("?filters=" + filter(["dangling": ["true"]]))
                    volumes = all
                } catch OrbstackProblem.incomplete(let why) { if last { note(why) } }
            }
            // The containers come after the volumes, because Docker does not refuse to remove a volume below a bind mount.
            let rows: [OrbstackRow] = try ask("/containers/json?all=1", "the containers", seconds: 10)
            var found = OrbstackInventory(now: before.now, root: info?.DockerRootDir ?? "", home: host.home, rows: rows)
            var evidence = found
            evidence.volumes = all
            // Shared use counts, even if the rest of this reading fails. A volume that is only new is on the next list.
            try learn(evidence, complete: false, hidden: evidence.hidesUse && (volumes == nil || turn == 3))
            let after = try identify()
            let valid = Set(rows.map(\.Id)).count == rows.count && rows.allSatisfy { orbstackIsID($0.Id) && $0.Mounts.allSatisfy(\.isClear) }
            var fits = valid && before.count == rows.count && after.count == rows.count
            if let volumes {
                let names = Set(volumes.map(\.Name))
                fits = fits && unused.allSatisfy(volumes.contains) && rows.allSatisfy { $0.Mounts.allSatisfy { $0.Type != "volume" || names.contains($0.Name ?? "") } }
            }
            guard valid else { throw OrbstackProblem.incomplete("Docker's container list is not valid.") }
            guard (volumes ?? []).allSatisfy({ $0.Driver != "local" || $0.Mountpoint == found.path($0.Name) }) else {
                throw OrbstackProblem.incomplete("Docker's volumes are not in its data folder.")
            }
            guard fits else { continue }
            (found.volumes, found.unused) = (volumes, Set(unused.map(\.Name)))
            if volumes != nil { try learn(found, complete: true) }
            return found
        }
        throw OrbstackProblem.incomplete("Docker's lists of containers and volumes are not complete, or they changed during three readings.")
    }

    /// Saves new evidence of shared use at once, so an interrupted check does not lose it.
    /// `hidden`: a container can use a volume that nobody can name, so all volumes of this moment must stay.
    private func learn(_ found: OrbstackInventory, complete: Bool, hidden: Bool = false) throws {
        func evidence() -> Set<String> { Set(state.volumes.filter(\.shared).map { $0.anyCase == true ? $0.name + " in any case" : $0.name }) }
        let time = Int(self.time), known = evidence(), trusted = state.trustedFrom
        state.remember(found.observed(state.volumes, at: time, complete: complete), at: time)
        if hidden { state.distrust(at: time) }
        if checking, state.trustedFrom != trusted || !evidence().isSubset(of: known) { try save() }
    }

    private func volumes(_ query: String = "") throws -> [OrbstackVolume] {
        struct Answer: Decodable {
            let volumes: [OrbstackVolume]
            enum Key: String, CodingKey { case Volumes, Warnings }
            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: Key.self)
                // Docker always sends the list, and warns when a driver did not answer.
                guard box.contains(.Volumes), try (box.decodeIfPresent([String].self, forKey: .Warnings) ?? []).isEmpty else {
                    throw OrbstackProblem.incomplete("")
                }
                volumes = try box.decodeIfPresent([OrbstackVolume].self, forKey: .Volumes) ?? []
            }
        }
        let found = (try ask("/volumes" + query, "the volumes") as Answer).volumes
        guard Set(found.map(\.Name)).count == found.count else { throw OrbstackProblem.incomplete("Docker's volume list is not valid.") }
        return found
    }

    /// One reading with everything that the decisions need. The preview and the daily check both use it.
    func read(holds: [OrbstackHold]) throws -> OrbstackInventory {
        try steadily(holds) { [self] found in try details(&found) }
    }

    /// A container can end between the list and its details, but a 404 alone does not prove that. Only a new list can, so
    /// this makes the whole reading again. A container that stays listed without details stays unknown, and protects.
    private func steadily(_ holds: [OrbstackHold], _ more: (inout OrbstackInventory) throws -> Void) throws -> OrbstackInventory {
        var turn = 0
        while true {
            (turn, missing) = (turn + 1, nil)
            var found = try snapshot()
            (found.holds, found.seen, found.trustedFrom) = (holds, state.volumes, state.trustedFrom)
            try more(&found)
            guard let name = missing else { return found }
            if turn == 3 { note("Docker listed container \(name) but gave no details about it."); return found }
        }
    }

    private func details(_ found: inout OrbstackInventory) throws {
        let marked = found.rows.filter { $0.State == "exited" && $0.labels[OrbstackLabel.container] != nil }.sorted { ($0.Created, $0.Id) < ($1.Created, $1.Id) }
        if marked.count > 500 { note("Only the 500 oldest marked containers were checked.") }
        if found.volumes != nil { try inspect(marked.prefix(500), &found) }
        // Only a possible removal needs the details of all other containers.
        if found.rows.contains(where: { found.verdict(container: $0).code == "unchecked" }) { try inspectOthers(&found) }
    }

    private func inspect(_ rows: some Sequence<OrbstackRow>, _ found: inout OrbstackInventory) throws {
        for row in rows {
            do {
                let detail: OrbstackContainer = try ask("/containers/\(row.Id)/json", "container \(row.name)", absent: true)
                guard detail.Id == row.Id else { throw OrbstackProblem.incomplete("Docker's answer about container \(row.name) is not valid.") }
                (found.details[row.Id], needs[row.Id]) = (detail, detail.needs)
                if row.labels[OrbstackLabel.container] != nil, labels[detail.Image] == nil { labels[detail.Image] = try imageLabels(detail.Image) }
            } catch OrbstackProblem.absent { missing = row.name } catch OrbstackProblem.incomplete(let why) { note(why) }
        }
        (found.needs, found.imageLabels) = (needs, labels)
    }

    private func inspectOthers(_ found: inout OrbstackInventory) throws {
        guard found.rows.count <= 500 else { return note("There are more than 500 containers, so Lookout did not check which ones need each other.") }
        try inspect(found.rows.filter { needs[$0.Id] == nil }, &found)
    }

    private func imageLabels(_ id: String) throws -> [String: String]? {
        struct Image: Decodable {
            struct Settings: Decodable { let Labels: [String: String]? }
            let Id: String, Config: Settings
        }
        guard id.hasPrefix("sha256:"), orbstackIsID(String(id.dropFirst(7))) else { return nil }
        let image: Image
        do { image = try ask("/images/\(id)/json", "an image", absent: true) } catch OrbstackProblem.absent { return nil }
        return image.Id == id ? image.Config.Labels ?? [:] : nil
    }

    /// Docker's size of each volume, for reports only. This reading is slow, and no decision uses it.
    func sizes() -> [String: Int] {
        struct Answer: Decodable {
            struct Item: Decodable {
                struct Usage: Decodable { let Size: Int }
                let Name: String, UsageData: Usage?
            }
            struct Usage: Decodable { let Items: [Item]? }
            let VolumeUsage: Usage
        }
        do {
            let answer: Answer = try ask("/system/df?type=volume&verbose=1", "volume sizes", seconds: 15)
            let known = (answer.VolumeUsage.Items ?? []).compactMap { item in item.UsageData.flatMap { $0.Size >= 0 ? (item.Name, $0.Size) : nil } }
            return Dictionary(known, uniquingKeysWith: { a, _ in a })
        } catch { note((error as? OrbstackProblem)?.text ?? error.localizedDescription) }
        return [:]
    }

    struct Image: Codable { let id: String, name: String, bytes: Int?, action: OrbstackVerdict.Action, code: String, reason: String }

    /// Images with the exact mark. Docker has no last-use time for them, so all are skipped.
    func images() throws -> [Image] {
        struct Row: Decodable { let Id: String, RepoTags: [String]?, Size: Int?, Labels: [String: String]? }
        let rows: [Row] = try ask("/images/json?filters=" + filter(["label": [OrbstackLabel.image + "=disposable-test"]]), "the images")
        return rows.filter { $0.Labels?[OrbstackLabel.image] == "disposable-test" }.map { row in
            Image(id: orbstackName(row.Id.replacingOccurrences(of: "sha256:", with: "")),
                  name: row.RepoTags?.first { $0.wholeMatch(of: #/[A-Za-z0-9_.:\/@\-]{1,255}/#) != nil } ?? "(no tag)",
                  bytes: row.Size.flatMap { $0 >= 0 ? $0 : nil }, action: .skip, code: "no-last-use",
                  reason: "Docker does not record when an image was last used, so Lookout cannot prove 7 days without use.")
        }
    }

    struct Builder: Codable { let unsharedBytes: Int, sharedBytes: Int, inUseBytes: Int, records: Int, targetBytes: Int, overTarget: Bool }

    /// The builder inside this engine only. Its own cleanup compares unshared bytes with its limits.
    func builder() throws -> Builder {
        struct Answer: Decodable {
            struct Usage: Decodable { let TotalCount: Int?, Items: [Record]? }
            struct Record: Decodable { let Size: Int, Shared: Bool, InUse: Bool }
            let BuildCacheUsage: Usage
        }
        let answer: Answer = try ask("/system/df?type=build-cache&verbose=1", "the build cache", seconds: 10)
        let items = answer.BuildCacheUsage.Items ?? [], target = 15_000_000_000
        // Docker leaves out zero and empty fields.
        guard items.count == answer.BuildCacheUsage.TotalCount ?? 0, items.allSatisfy({ (0...(1 << 50)).contains($0.Size) }) else {
            throw OrbstackProblem.incomplete("Docker's build cache list is not complete.")
        }
        func sum(_ keep: (Answer.Record) -> Bool) -> Int { orbstackSum(items.filter(keep).map(\.Size)) }
        let unshared = sum { !$0.Shared }
        return Builder(unsharedBytes: unshared, sharedBytes: sum(\.Shared), inUseBytes: sum(\.InUse), records: items.count,
                       targetBytes: target, overTarget: unshared > target)
    }

    /// Docker's size of the files that a container wrote. An estimate only, so a failure is not a problem.
    func size(of id: String) -> Int? {
        struct Answer: Decodable { let SizeRw: Int? }
        guard left > 20 else { return nil }
        return (try? ask("/containers/\(id)/json?size=1", "a size") as Answer)?.SizeRw.flatMap { $0 >= 0 ? $0 : nil }
    }

    /// The exact item for a hold: its full ID, name and test run.
    func find(_ kind: OrbstackHold.Kind, _ value: String) throws -> (String, String, String?) {
        struct Container: Decodable { let Id: String, Name: String, Config: OrbstackContainer.Settings }
        struct Volume: Decodable { let Name: String, Labels: [String: String]? }
        let id: String, name: String, labels: [String: String]?
        if kind == .container {
            let found: Container = try ask("/containers/\(value)/json", "this container", absent: true)
            (id, name, labels) = (found.Id, String(found.Name.drop { $0 == "/" }), found.Config.Labels)
        } else {
            let found: Volume = try ask("/volumes/\(value)", "this volume", absent: true)
            (id, name, labels) = (found.Name, found.Name, found.Labels)
        }
        guard orbstackIsName(name), kind == .container ? orbstackIsID(id) : id == value else { throw OrbstackProblem.incomplete("Docker's answer is not valid.") }
        return (id, name, labels?[OrbstackLabel.run].flatMap { UUID(uuidString: $0) == nil ? nil : $0 })
    }

    func note(_ problem: String) { if !problems.contains(problem), problems.count < 20 { problems.append(problem) } }

    private func filter(_ values: [String: [String]]) -> String {
        let text = (try? JSONEncoder().encode(values)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }

    // MARK: Daily check

    /// The daily check, if it is on and due. Nil: there was nothing to do.
    static func daily(_ host: OrbstackHost) throws -> OrbstackResult? {
        let trust = try OrbstackTrust(host), clock = host.clock()
        var state = trust.state
        guard trust.settings.enabled else { return nil }
        if let doubt = trust.doubt {
            if trust.damaged { try host.setAside() }
            (state.attempted, state.due) = (clock.wall, clock.wall + OrbstackInventory.day)
            state.add(OrbstackResult(started: clock.wall, engine: trust.settings.engine, finished: clock.wall, outcome: .skipped,
                                     problems: [doubt + " Lookout removes nothing for a day."]))
            try host.save(state.fitting())
            return state.results.last
        }
        guard clock.wall >= state.due else { return nil }
        state.clock = clock
        return try OrbstackRunner(host, engine: trust.settings.engine, state: state).check()
    }

    private var result: OrbstackResult {
        get { state.results[state.results.count - 1] }
        set { state.results[state.results.count - 1] = newValue }
    }
    private func save() throws {
        state = state.fitting()
        try host.save(state)
    }

    /// Saves the attempt before it contacts the engine. An interrupted check therefore cannot start again before tomorrow.
    private func check() throws -> OrbstackResult {
        state.attempted = Int(startWall)
        state.due = state.attempted + OrbstackInventory.day
        state.add(OrbstackResult(started: state.attempted, engine: engine))
        checking = true
        try save()
        var outcome = OrbstackResult.Outcome.partial
        do {
            let plan = try read(holds: try consent().keep)
            settle()
            let verdicts = plan.decisions(), volumes = plan.volumes ?? []
            report(plan, verdicts)
            let jobs = zip(plan.rows, verdicts.containers).filter { $0.1 == .remove }.map(\.0)
            let scratch = zip(volumes, verdicts.volumes).filter { $0.1 == .remove }.map(\.0)
            if !jobs.isEmpty || !scratch.isEmpty { result.freeBefore = host.freeSpace() }
            for row in jobs {
                try remove(OrbstackAction(kind: .container, id: row.Id, name: row.name, created: plan.details[row.Id]?.Created ?? "",
                                          bytes: size(of: row.Id), status: .requested, detail: "")) { [self] fresh in
                    guard fresh.rows.contains(where: { $0.Id == row.Id }) else { return }
                    try inspectOthers(&fresh)
                    // A member of the run can start and stop again without a visible change in the list. The item itself is last.
                    let members = fresh.rows.filter { $0.Id != row.Id && $0.State == "exited" && fresh.sameRun($0.run, row.run) }
                    try inspect(members + fresh.rows.filter { $0.Id == row.Id }, &fresh)
                } decide: { fresh in
                    fresh.rows.first { $0.Id == row.Id }.map(fresh.verdict(container:)) ?? .protect("changed", "It was gone before Lookout asked to remove it.")
                }
            }
            let sizes = scratch.isEmpty ? [:] : sizes()
            for volume in scratch {
                try remove(OrbstackAction(kind: .volume, id: volume.Name, name: volume.Name, created: volume.CreatedAt ?? "",
                                          bytes: sizes[volume.Name], status: .requested, detail: "")) { _ in } decide: { [self] fresh in
                    let verdict = fresh.verdict(volume: volume)
                    guard verdict == .remove else { return verdict }
                    // The last read is of the volume itself, because another one can take its name.
                    let same: OrbstackVolume?
                    do { same = try ask("/volumes/\(volume.Name)", "volume \(volume.Name)", absent: true) } catch OrbstackProblem.absent { same = nil }
                    guard same == volume, (fresh.volumes ?? []).contains(volume) else {
                        return .protect("changed", "It changed or it is gone since the check began.")
                    }
                    return .remove
                }
            }
            if problems.isEmpty, result.actions.allSatisfy({ [.removed, .gone, .kept].contains($0.status) }) { outcome = .complete }
        } catch {
            let problem = error as? OrbstackProblem ?? .stop(error.localizedDescription)
            note(problem.text)
            if case .unavailable = problem, result.actions.isEmpty { outcome = .unavailable }
        }
        if clockMoved {
            note("The Mac clock changed during the check.")
            outcome = .partial
            for index in state.volumes.indices { state.volumes[index].unusedSince = nil }
        }
        result.outcome = outcome
        result.problems = problems
        result.finished = Int(time)
        if result.freeBefore != nil { result.freeAfter = host.freeSpace() }
        // Count the day from the end, so that the next check sees volumes a full day later.
        state.due = Int(time) + (outcome == .unavailable ? 3600 : OrbstackInventory.day)
        try save()
        return result
    }

    private func consent() throws -> OrbstackSettings {
        guard let settings = try host.settings(), settings.enabled, settings.engine == engine else {
            throw OrbstackProblem.stop("Automatic cleanup is off.")
        }
        return settings
    }

    /// Records what the check decided for each item, and why marked items stay.
    private func report(_ plan: OrbstackInventory, _ verdicts: (containers: [OrbstackVerdict], volumes: [OrbstackVerdict])) {
        let items = zip(plan.rows, verdicts.containers).map { (OrbstackHold.Kind.container, $0.name, $0.labels, $1) }
            + zip(plan.volumes ?? [], verdicts.volumes).map { (.volume, orbstackName($0.Name), $0.labels, $1) }
        result.counts = Dictionary(items.map { ("\($0.0.rawValue)-\($0.3.code)", 1) }, uniquingKeysWith: +)
        result.stayed = items.filter { $0.3 != .remove && !OrbstackLabel.own($0.2).isEmpty }.prefix(20)
            .map { OrbstackStay(kind: $0.0, name: $0.1, code: $0.3.code, reason: $0.3.text) }
    }

    /// Checks everything again, saves the intention, then sends one request. `more` reads what the lists do not say.
    private func remove(_ planned: OrbstackAction, more: (inout OrbstackInventory) throws -> Void,
                        decide: (OrbstackInventory) throws -> OrbstackVerdict) throws {
        var action = planned
        var stop: String?
        // A hold or a disable that has finished always wins. One that starts now waits for this request.
        try host.exclusive { [self] in
            lockedSince = host.steady()
            defer { lockedSince = nil }
            let verdict = try decide(steadily(try consent().keep, more))
            guard verdict == .remove else {
                (action.status, action.detail) = (.kept, verdict.text)
                return result.actions.append(action)
            }
            action.detail = "Lookout asked Docker to remove it."
            result.actions.append(action)
            try save()
            // The Mac can sleep during a save, and old readings allow nothing.
            let late = left <= 0 ? "The last readings took too long." : clockMoved ? "The Mac clock changed during the check." : nil
            if let late { (stop, action.status, action.detail) = (late, .kept, "Lookout sent no request. " + late) } else { stop = send(&action) }
            result.actions[result.actions.count - 1] = action
            try save()
        }
        // Do not send more requests to an engine that has trouble.
        if let stop { throw OrbstackProblem.stop(stop) }
    }

    /// Returns a reason to stop the check.
    private func send(_ action: inout OrbstackAction) -> String? {
        // No force, no linked volumes, no cascade. Docker itself refuses a running container or a mounted volume.
        let path = action.kind == .container ? "/containers/\(action.id)?v=false&force=false&link=false" : "/volumes/\(action.id)?force=false"
        switch host.delete(path, Self.removeTime) {
        case .answer(204, _): (action.status, action.detail) = (.removed, "Docker confirmed the removal.")
        case .answer(404, _): (action.status, action.detail) = (.gone, "It was already gone.")
        case .answer(409, _): (action.status, action.detail) = (.kept, "Docker refused, because it is in use or busy.")
        case .answer(let code, _):
            look(&action, "Docker reported an error (HTTP \(code)).")
            return "Docker could not remove \(action.name)."
        case .unsent(let why):
            (action.status, action.detail) = (.failed, "The request was not sent: \(why)")
            return "Cannot reach OrbStack: \(why)"
        case .lost(let why):
            look(&action, "Docker's reply was lost: \(why)", busy: true)
            return "Docker did not confirm the removal of \(action.name)."
        }
        return nil
    }

    /// Finds out what happened to an unconfirmed request. It only reads, and only a full answer about this item counts.
    /// `busy`: Docker can still work on the request, so an item that is still there proves nothing yet.
    private func look(_ action: inout OrbstackAction, _ why: String, busy: Bool = false) {
        struct Container: Decodable { let Id: String, State: OrbstackContainer.Status }
        struct Volume: Decodable { let Name: String, CreatedAt: String }
        (action.status, action.detail) = (.unknown, why + " Lookout could not find out whether it still exists.")
        switch host.get(action.kind == .container ? "/containers/\(action.id)/json" : "/volumes/\(action.id)", 3) {
        case .answer(404, _): (action.status, action.detail) = (.gone, why + " A later look shows that it is gone.")
        case .answer(200, let data):
            if action.kind == .container {
                guard let found = try? JSONDecoder().decode(Container.self, from: data), found.Id == action.id,
                      !found.State.Dead, !["removing", "dead"].contains(found.State.Status) else { return }
            } else {
                guard let found = try? JSONDecoder().decode(Volume.self, from: data), found.Name == action.id, OrbstackTime(found.CreatedAt) != nil else { return }
                guard found.CreatedAt == action.created else {
                    (action.status, action.detail) = (.gone, why + " A new volume now has this name.")
                    return
                }
            }
            if busy { action.detail = why + " It still existed right after that. A later check looks again." } else {
                (action.status, action.detail) = (.failed, why + " It still exists. Lookout did not try again.")
            }
        default: break
        }
    }

    /// Learns what earlier unconfirmed requests to this engine did. It never sends one again without all checks.
    private func settle() {
        var looks = 5
        for index in state.results.indices.dropLast().reversed() {
            if state.results[index].outcome == .running { state.results[index].outcome = .interrupted }
            for item in state.results[index].actions.indices where [.requested, .unknown].contains(state.results[index].actions[item].status) {
                guard state.results[index].engine == engine, looks > 0, left > 3 else { continue }
                looks -= 1
                look(&state.results[index].actions[item], "An earlier check ended without a reply.")
            }
        }
    }
}
