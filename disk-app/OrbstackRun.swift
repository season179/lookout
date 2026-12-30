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
    var settings: () throws -> OrbstackSettings?
    /// Runs the body while no other process can change the settings.
    var exclusive: (() throws -> Void) throws -> Void
    var save: (OrbstackState) throws -> Void
}

struct OrbstackSettings: Codable, Equatable {
    var version = 1
    var enabled = false
    var engine: String?  // Consent covers one engine. A new engine needs a new decision.
    var since = 0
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
}

struct OrbstackResult: Codable {
    enum Outcome: String, Codable { case running, complete, partial, unavailable, skipped, interrupted }
    let started: Int
    var finished: Int?
    var outcome = Outcome.running
    var problems: [String] = []
    var counts: [String: Int] = [:]
    var actions: [OrbstackAction] = []
    var freeBefore: Int?, freeAfter: Int?
}

struct OrbstackState: Codable {
    /// Finds a changed clock between two checks. Only comparable within one boot.
    struct Clock: Codable, Equatable { let boot: String, wall: Int, steady: Int }
    var version = 1
    var attempted = 0
    var due: Int
    var clock: Clock
    var volumes: [OrbstackSeen] = []
    var results: [OrbstackResult] = []  // The newest is last.

    var isValid: Bool {
        version == 1 && orbstackIsTime(attempted) && orbstackIsTime(due) && volumes.count <= 500 && results.count <= 14
            && results.allSatisfy { orbstackIsTime($0.started) && $0.actions.count <= OrbstackRunner.most }
    }

    mutating func add(_ result: OrbstackResult) { results = Array((results + [result]).suffix(14)) }
}

enum OrbstackProblem: Error, Equatable {
    case unavailable(String)  // No usable engine. Nothing is known.
    case incomplete(String)   // One answer is missing or not valid.
    case absent
    case stop(String)         // The check must end now.

    var text: String {
        switch self {
        case .unavailable(let text), .incomplete(let text), .stop(let text): text
        case .absent: "It no longer exists."
        }
    }
}

final class OrbstackRunner {
    static let most = 50  // Removals in one check.
    static let readTime = 45.0  // No request starts after this many seconds, except to settle a lost reply.
    static let removeTime = 10.0

    private let host: OrbstackHost
    private let engine: String?
    private let startWall: Double, startSteady: Double
    private(set) var info: OrbstackInfo?
    private(set) var problems: [String] = []

    /// `engine` is the engine that the user agreed to. A preview accepts any local OrbStack engine.
    init(_ host: OrbstackHost, engine: String?) {
        self.host = host
        self.engine = engine
        startWall = host.wall()
        startSteady = host.steady()
    }

    // MARK: Reading

    private var left: Double { Self.readTime - (host.steady() - startSteady) }

    private func ask<T: Decodable>(_ path: String, _ what: String, seconds: Double = 5) throws -> T {
        guard left > 0 else { throw OrbstackProblem.stop("The time limit was reached.") }
        switch host.get(path, min(seconds, left)) {
        case .answer(200, let data):
            guard let value = try? JSONDecoder().decode(T.self, from: data) else {
                throw OrbstackProblem.incomplete("Docker's answer about \(what) is not valid.")
            }
            return value
        case .answer(404, _): throw OrbstackProblem.absent
        case .answer(let code, _): throw OrbstackProblem.incomplete("Docker refused to answer about \(what) (HTTP \(code)).")
        case .unsent(let why): throw OrbstackProblem.unavailable("Cannot reach OrbStack: \(why)")
        case .lost(let why): throw OrbstackProblem.incomplete("Docker did not answer about \(what): \(why)")
        }
    }

    /// Checks who answers, and that all clocks agree.
    @discardableResult
    func identify() throws -> (count: Int, now: OrbstackTime) {
        let found: OrbstackInfo
        do { found = try ask("/info", "the engine") } catch OrbstackProblem.absent {
            throw OrbstackProblem.unavailable("The engine is not OrbStack.")
        } catch OrbstackProblem.incomplete(let why) {
            throw OrbstackProblem.unavailable(why + " Lookout needs OrbStack with Docker API 1.52 or later.")
        }
        guard found.Name == "orbstack", found.OperatingSystem == "OrbStack", UUID(uuidString: found.ID) != nil else {
            throw OrbstackProblem.unavailable("The engine is not OrbStack.")
        }
        guard ["", "inactive"].contains(found.Swarm?.LocalNodeState ?? "") else {
            throw OrbstackProblem.unavailable("The engine is part of a Docker swarm.")
        }
        guard found.ID == engine ?? found.ID, found.ID == info?.ID ?? found.ID else {
            throw OrbstackProblem.unavailable("This is a different OrbStack engine. Run lookout orbstack enable again.")
        }
        info = found
        let wall = host.wall()
        guard abs((wall - startWall) - (host.steady() - startSteady)) <= 30 else {
            throw OrbstackProblem.stop("The Mac clock changed during the check.")
        }
        guard let time = OrbstackTime(found.SystemTime), abs(Double(time.seconds) - wall) <= 60 else {
            throw OrbstackProblem.unavailable("The OrbStack clock and the Mac clock do not agree.")
        }
        let mac = OrbstackTime(seconds: Int(wall), nanos: Int((wall - wall.rounded(.down)) * 1e9))
        return (found.Containers, min(time, mac))
    }

    /// The full container list, between two checks of the engine. The engine's own count finds a list that is not complete.
    private func list() throws -> (rows: [OrbstackRow], now: OrbstackTime) {
        let before = try identify()
        let rows: [OrbstackRow] = try ask("/containers/json?all=1", "the containers", seconds: 10)
        let after = try identify()
        guard Set(rows.map(\.Id)).count == rows.count, rows.allSatisfy({ orbstackIsID($0.Id) }),
              (min(before.count, after.count)...max(before.count, after.count)).contains(rows.count) else {
            throw OrbstackProblem.incomplete("Docker's container list is not complete.")
        }
        return (rows, before.now)
    }

    /// Reads all containers, and details only of marked containers that are stopped.
    func containers(run: String? = nil) throws -> OrbstackInventory {
        let (rows, now) = try list()
        var found = OrbstackInventory(now: now, rows: rows)
        let marked = rows.filter {
            $0.State == "exited" && $0.labels[OrbstackLabel.container] != nil && (run == nil || $0.run?.lowercased() == run?.lowercased())
        }.sorted { ($0.Created, $0.Id) < ($1.Created, $1.Id) }
        if marked.count > 300 { note("Only the 300 oldest marked containers were checked.") }
        for row in marked.prefix(300) {
            do {
                let detail: OrbstackContainer = try ask("/containers/\(row.Id)/json", "container \(row.name)")
                found.details[row.Id] = detail
                guard found.imageLabels[detail.Image] == nil else { continue }
                found.imageLabels[detail.Image] = try imageLabels(detail.Image)
            } catch OrbstackProblem.absent {
                // It ended or was removed after the list. The policy protects a container without details.
            } catch OrbstackProblem.incomplete(let why) { note(why) }
        }
        return found
    }

    private func imageLabels(_ id: String) throws -> [String: String]? {
        struct Image: Decodable {
            struct Settings: Decodable { let Labels: [String: String]? }
            let Id: String, Config: Settings
        }
        guard id.hasPrefix("sha256:"), orbstackIsID(String(id.dropFirst(7))) else { return nil }
        let image: Image = try ask("/images/\(id)/json", "an image")
        return image.Id == id ? image.Config.Labels ?? [:] : nil
    }

    func volumes() throws -> [OrbstackVolume] {
        struct Answer: Decodable {
            struct Usage: Decodable { let TotalCount: Int?, Items: [OrbstackVolume]? }
            let VolumeUsage: Usage
        }
        // Docker leaves out zero and empty fields.
        let answer: Answer = try ask("/system/df?type=volume&verbose=1", "the volumes", seconds: 15)
        let items = answer.VolumeUsage.Items ?? []
        guard items.count == answer.VolumeUsage.TotalCount ?? 0, Set(items.map(\.Name)).count == items.count else {
            throw OrbstackProblem.incomplete("Docker's volume list is not complete.")
        }
        return items
    }

    struct Image: Codable { let id: String, name: String, bytes: Int, action: OrbstackVerdict.Action, code: String, reason: String }

    /// Images that somebody marked. Docker has no last-use time for them, so all are skipped.
    func images() throws -> [Image] {
        struct Row: Decodable { let Id: String, RepoTags: [String]?, Size: Int, Labels: [String: String]? }
        let rows: [Row] = try ask("/images/json?filters=" + filter(["label": [OrbstackLabel.image]]), "the images")
        return rows.filter { $0.Labels?[OrbstackLabel.image] != nil }.map { row in
            Image(id: orbstackName(row.Id.replacingOccurrences(of: "sha256:", with: "")),
                  name: row.RepoTags?.first.map { $0.wholeMatch(of: #/[A-Za-z0-9_.:\/@\-]{1,255}/#) == nil ? "(name not shown)" : $0 } ?? "(no name)",
                  bytes: max(0, row.Size), action: .skip, code: "no-last-use",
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
        guard items.count == answer.BuildCacheUsage.TotalCount ?? 0, items.allSatisfy({ (0...(1 << 50)).contains($0.Size) }) else {
            throw OrbstackProblem.incomplete("Docker's build cache list is not complete.")
        }
        func sum(_ keep: (Answer.Record) -> Bool) -> Int { items.filter(keep).map(\.Size).reduce(0, +) }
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
            let found: Container = try ask("/containers/\(value)/json", "this container")
            (id, name, labels) = (found.Id, orbstackName(String(found.Name.drop { $0 == "/" })), found.Config.Labels)
        } else {
            let found: Volume = try ask("/volumes/\(value)", "this volume")
            (id, name, labels) = (found.Name, found.Name, found.Labels)
        }
        guard kind == .container ? orbstackIsID(id) : id == value else { throw OrbstackProblem.incomplete("Docker's answer is not valid.") }
        return (id, name, labels?[OrbstackLabel.run].flatMap { UUID(uuidString: $0) == nil ? nil : $0 })
    }

    func note(_ problem: String) { if !problems.contains(problem), problems.count < 20 { problems.append(problem) } }

    private func filter(_ values: [String: [String]]) -> String {
        let text = (try? JSONEncoder().encode(values)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }

    // MARK: Daily check

    /// Saves the attempt before it contacts the engine. An interrupted check therefore cannot start again before tomorrow.
    func check(_ state: inout OrbstackState) throws {
        var result = OrbstackResult(started: Int(startWall))
        state.attempted = result.started
        state.due = result.started + OrbstackInventory.day
        state.add(result)
        try host.save(state)
        let at = state.results.count - 1
        func finish(_ outcome: OrbstackResult.Outcome) {
            result.outcome = outcome
            result.problems = problems
            result.finished = Int(host.wall())
            if result.freeBefore != nil { result.freeAfter = host.freeSpace() }
            state.results[at] = result
            // Count the day from the end, so that the next check sees volumes a full day later.
            state.due = Int(host.wall()) + (outcome == .unavailable ? 3600 : OrbstackInventory.day)
        }
        do {
            var found = try containers()
            // Learn what earlier unconfirmed requests did. Never send one again without all checks.
            for index in 0..<at { settle(&state.results[index]) }
            guard let settings = try host.settings(), settings.enabled else { throw OrbstackProblem.stop("Automatic cleanup is off.") }
            found.holds = settings.keep
            found.seen = state.volumes
            do {
                found.volumes = try volumes()
                state.volumes = found.observed(at: Int(host.wall()))
                found.seen = state.volumes
            } catch let problem as OrbstackProblem { note(problem.text) }

            let rows = found.rows.filter { found.verdict(container: $0) == .remove }
            let scratch = found.volumes.filter { found.verdict(volume: $0) == .remove }
            for verdict in found.rows.map(found.verdict(container:)) { result.counts["container-\(verdict.action.rawValue)", default: 0] += 1 }
            for verdict in found.volumes.map(found.verdict(volume:)) { result.counts["volume-\(verdict.action.rawValue)", default: 0] += 1 }
            state.results[at] = result
            if rows.count + scratch.count > Self.most { note("One check removes at most \(Self.most) items. The rest wait for the next check.") }

            if !rows.isEmpty || !scratch.isEmpty { result.freeBefore = host.freeSpace() }
            for row in rows.prefix(Self.most) {
                try remove(OrbstackAction(kind: .container, id: row.Id, name: row.name, created: found.details[row.Id]?.Created ?? "",
                                          bytes: size(of: row.Id), status: .requested, detail: ""), &result, &state, at) { [self] in
                    try confirm(container: row)
                } last: { [self] fresh in
                    let detail: OrbstackContainer = try ask("/containers/\(row.Id)/json", "container \(row.name)")
                    guard detail == fresh.details[row.Id] else { return .protect("changed", "It changed during the check.") }
                    return fresh.rows.first { $0.Id == row.Id }.map(fresh.verdict(container:)) ?? .protect("changed", "It is gone.")
                }
            }
            let seen = state.volumes
            for volume in scratch.prefix(Self.most - rows.prefix(Self.most).count) {
                try remove(OrbstackAction(kind: .volume, id: volume.Name, name: volume.Name, created: volume.CreatedAt ?? "",
                                          bytes: volume.UsageData.flatMap { $0.Size >= 0 ? $0.Size : nil }, status: .requested, detail: ""),
                           &result, &state, at) { [self] in
                    var fresh = try containers(run: volume.run)
                    fresh.seen = seen
                    return fresh
                } last: { [self] fresh in try confirm(volume: volume, fresh) }
            }
            finish(problems.isEmpty && result.actions.allSatisfy { [.removed, .gone, .kept].contains($0.status) } ? .complete : .partial)
        } catch {
            let problem = error as? OrbstackProblem ?? .stop(error.localizedDescription)
            note(problem.text)
            if case .unavailable = problem, result.actions.isEmpty { finish(.unavailable) } else { finish(.partial) }
        }
        try host.save(state)
    }

    private func confirm(container row: OrbstackRow) throws -> OrbstackInventory { try containers(run: row.run) }

    /// Asks Docker for unused volumes only. That reads its own reference count again without a slow size check.
    private func confirm(volume planned: OrbstackVolume, _ fresh: OrbstackInventory) throws -> OrbstackVerdict {
        struct Answer: Decodable { let Volumes: [OrbstackVolume]?, Warnings: [String]? }
        let answer: Answer = try ask("/volumes?filters=" + filter(["dangling": ["true"], "name": [planned.Name]]), "volume \(planned.Name)")
        guard (answer.Warnings ?? []).isEmpty else { throw OrbstackProblem.incomplete("Docker's volume list is not complete.") }
        guard var volume = (answer.Volumes ?? []).first(where: { $0.Name == planned.Name }) else {
            return .protect("changed", "Something uses it now, or it is gone.")
        }
        guard volume.isSame(as: planned) else { return .protect("changed", "It was created again during the check.") }
        volume.UsageData = .init(Size: 0, RefCount: 0)
        return fresh.verdict(volume: volume)
    }

    /// Checks everything again, saves the intention, then sends one request. The last read is of the item itself.
    private func remove(_ planned: OrbstackAction, _ result: inout OrbstackResult, _ state: inout OrbstackState, _ at: Int,
                        fresh: () throws -> OrbstackInventory, last: (OrbstackInventory) throws -> OrbstackVerdict) throws {
        var action = planned
        var stop: String?
        func keep(_ why: String) {
            action.status = .kept
            action.detail = why
            result.actions.append(action)
            state.results[at] = result
        }
        do {
            var inventory = try fresh()
            // A hold or a disable that has finished always wins. One that starts now waits for this request.
            try host.exclusive { [self] in
                guard let settings = try host.settings(), settings.enabled, settings.engine == engine else {
                    throw OrbstackProblem.stop("Automatic cleanup is off.")
                }
                inventory.holds = settings.keep
                // A new container of this run has no details, so the policy protects the run.
                inventory.rows = try list().rows
                let verdict = try last(inventory)
                guard verdict == .remove else { return keep(verdict.text) }
                guard left > 0 else { throw OrbstackProblem.stop("The time limit was reached.") }
                action.detail = "Lookout asked Docker to remove it."
                result.actions.append(action)
                state.results[at] = result
                try host.save(state)
                stop = send(&action)
                result.actions[result.actions.count - 1] = action
                state.results[at] = result
                try host.save(state)
            }
        } catch OrbstackProblem.absent { keep("It was gone before Lookout asked to remove it.") }
        // Do not send more requests to an engine that has trouble.
        if let stop { throw OrbstackProblem.stop(stop) }
    }

    /// Returns a reason to stop the check.
    private func send(_ action: inout OrbstackAction) -> String? {
        // No force, no linked volumes, no cascade. Docker itself refuses a running container or a volume in use.
        let path = action.kind == .container ? "/containers/\(action.id)?v=false&force=false&link=false" : "/volumes/\(action.id)?force=false"
        switch host.delete(path, Self.removeTime) {
        case .answer(204, _): (action.status, action.detail) = (.removed, "Docker confirmed the removal.")
        case .answer(404, _): (action.status, action.detail) = (.gone, "It was already gone.")
        case .answer(409, _): (action.status, action.detail) = (.kept, "Docker refused, because something uses it.")
        case .answer(let code, _):
            look(&action, "Docker reported an error (HTTP \(code)).")
            return "Docker could not remove \(action.name)."
        case .unsent(let why):
            (action.status, action.detail) = (.failed, "The request was not sent: \(why)")
            return "Cannot reach OrbStack: \(why)"
        case .lost(let why):
            look(&action, "Docker's reply was lost: \(why)")
            return "Docker did not confirm the removal of \(action.name)."
        }
        return nil
    }

    /// Finds out what happened to an unconfirmed request. It only reads.
    private func look(_ action: inout OrbstackAction, _ why: String) {
        struct Found: Decodable { let CreatedAt: String? }
        switch host.get(action.kind == .container ? "/containers/\(action.id)/json" : "/volumes/\(action.id)", 3) {
        case .answer(404, _): (action.status, action.detail) = (.gone, why + " A later check shows that it is gone.")
        case .answer(200, let data) where action.kind == .container || (try? JSONDecoder().decode(Found.self, from: data))?.CreatedAt == action.created:
            (action.status, action.detail) = (.failed, why + " It still exists. Lookout did not try again.")
        case .answer(200, _): (action.status, action.detail) = (.gone, why + " A new volume now has this name.")
        default: (action.status, action.detail) = (.unknown, why + " Lookout could not find out whether it still exists.")
        }
    }

    private func settle(_ result: inout OrbstackResult) {
        if result.outcome == .running { result.outcome = .interrupted }
        for index in result.actions.indices where [.requested, .unknown].contains(result.actions[index].status) {
            look(&result.actions[index], "An earlier check ended without a reply.")
        }
    }
}
