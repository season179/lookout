// Run: swiftc -parse-as-library -warnings-as-errors OrbstackPolicy.swift OrbstackRun.swift tests/OrbstackTests.swift -o /tmp/orbstack-tests && /tmp/orbstack-tests
// Drives the real daily check against an engine in memory. The rules here come from the requirements, not from the policy.
// Arguments select parts, such as `ages orders`. `ORBSTACK_SEED=N` replays the generated cases.
import Foundation

private let day = 86400.0, hour = 3600.0
private let origin = 1_800_000_000.0
private let mark = "local.lookout.container", scratch = "local.lookout.volume", runLabel = "local.lookout.run"
private let runA = "0B1E6A52-5C1B-4A39-9A53-0F3C5C1D7A01", runB = "0b1e6a52-5c1b-4a39-9a53-0f3c5c1d7a02"
private let runC = "0B1E6A52-5C1B-4A39-9A53-0F3C5C1D7A03"
private let engineID = "7d5f3c1e-0000-4000-8000-000000000001"

private func id(_ n: Int) -> String { String(format: "%064x", n) }
private func digest(_ n: Int) -> String { "sha256:" + String(format: "%064x", n) }

private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private struct Box {
    var id: String, name: String
    var labels = [mark: "disposable-test", runLabel: runA]
    var image = digest(1)
    var state = "exited"
    var started = origin - 40 * hour, finished = origin - 30 * hour
    var restart = "no", autoRemove = false, network = "bridge"
    var volumes: [String] = [], binds: [String] = []
}

private struct Store {
    var name: String
    var labels: [String: String]?
    var created = origin - 60 * hour
    var driver = "local", scope = "local", options: [String: String]?
    var size = 5_000_000
    var path: String { "/var/lib/docker/volumes/\(name)/_data" }
}

/// Docker's time format, with nanoseconds and an offset.
private func stamp(_ time: Double, _ offset: Int = 8) -> String {
    let whole = time.rounded(.down), nanos = Int(((time - whole) * 1e9).rounded())
    var seconds = time_t(Int(whole) + offset * 3600), parts = tm()
    gmtime_r(&seconds, &parts)
    let zone = offset == 0 ? "Z" : String(format: "%@%02d:00", offset < 0 ? "-" : "+", abs(offset))
    return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%09d", parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday,
                  parts.tm_hour, parts.tm_min, parts.tm_sec, nanos) + zone
}

private enum Event: CaseIterable, Equatable {
    case start, finishAgain, keepContainer, keepRun, keepVolume, disable, attach, recreate, sibling, dropImage, replaceEngine, clock, sleep, vanish
}

private final class Engine {
    var boxes: [Box] = [], stores: [Store] = []
    var images: [String: [String: String]] = [digest(1): [:]]
    var identity = engineID, engineName = "orbstack", system = "OrbStack", swarm = "inactive"
    var wall = origin, steady = 1000.0, skew = 0.0
    var settings: OrbstackSettings? = OrbstackSettings(enabled: true, engine: engineID)
    var saved: OrbstackState?
    var disk = 0

    var count = 0
    var events: [(at: Int, event: Event)] = []
    /// Changes one answer: nil keeps it. The engine does the work first.
    var trouble: (_ engine: Engine, _ method: String, _ path: String) -> OrbstackReply? = { _, _, _ in nil }
    var diesAt: Int?, diesAfterWork = false, dead = false
    var saveFails = false
    var log: [String] = [], deleted: [String] = [], violations: [String] = []
    var exposed = 0
    private var history: [(own: Set<String>, all: Set<String>)] = []
    private var locked = false, late: [Event] = []

    // MARK: The rules, from the requirements

    func held(_ kind: OrbstackHold.Kind, _ id: String, _ run: String?) -> Bool {
        (settings?.keep ?? []).contains { hold in
            (hold.kind == kind && hold.id == id) || (run != nil && [hold.run, hold.kind == .run ? hold.id : nil].contains { $0?.lowercased() == run!.lowercased() })
        }
    }
    /// The labels of an image never change, so a later removal of the image changes nothing that Lookout already knows.
    private lazy var known = images
    private func alone(_ box: Box) -> Bool {
        guard box.state == "exited", wall - box.finished >= day, box.labels[mark] == "disposable-test" else { return false }
        guard let run = box.labels[runLabel], UUID(uuidString: run) != nil, let image = (events.isEmpty ? images : known)[box.image] else { return false }
        return image[mark] == nil && image[runLabel] == nil && box.labels["local.lookout.keep"] == nil && box.labels["local.lookout.debug"] == nil
            && box.labels["local.lookout.typo"] == nil && box.restart == "no" && !box.autoRemove && !held(.container, box.id, run)
            && !boxes.contains { $0.id != box.id && $0.network == "container:" + box.id }
    }
    private var allowed: Bool { settings?.enabled == true }
    func mayGo(_ box: Box) -> Bool {
        let run = box.labels[runLabel]?.lowercased()
        return allowed && settings?.engine == identity && boxes.filter { $0.id == box.id || (run != nil && $0.labels[runLabel]?.lowercased() == run) }.allSatisfy(alone)
    }
    func mayGo(_ store: Store, _ seen: [OrbstackSeen]) -> Bool {
        guard settings?.enabled == true, settings?.engine == identity, store.labels?.count == 2, store.labels?[scratch] == "single-use-scratch" else { return false }
        guard let run = store.labels?[runLabel], UUID(uuidString: run) != nil, store.name.contains(run) else { return false }
        guard store.driver == "local", (store.options ?? [:]).isEmpty, wall - store.created >= day, !held(.volume, store.name, run) else { return false }
        guard !boxes.contains(where: { $0.volumes.contains(store.name) || $0.labels[runLabel]?.lowercased() == run.lowercased() || $0.binds.contains { store.path.hasPrefix($0) } })
        else { return false }
        return seen.contains { $0.name == store.name && $0.created == stamp(store.created, 0) && !$0.shared && ($0.unusedSince.map { wall - Double($0) >= day } ?? false) }
    }

    // MARK: Events

    func apply(_ event: Event) {
        let settingsEvents: [Event] = [.keepContainer, .keepRun, .keepVolume, .disable]
        if locked, settingsEvents.contains(event) { late.append(event); return }  // The command waits for the lock.
        func hold(_ kind: OrbstackHold.Kind, _ id: String, _ run: String?) { settings!.keep.append(OrbstackHold(kind: kind, id: id, name: "x", run: run, since: 1)) }
        let first = boxes.firstIndex { $0.id == id(1) }
        switch event {
        case .start: if let first { boxes[first].state = "running"; boxes[first].started = wall }
        case .finishAgain: if let first { boxes[first].started = wall; boxes[first].finished = wall }
        case .keepContainer: hold(.container, id(1), runA)
        case .keepRun: hold(.run, runA.lowercased(), nil)
        case .keepVolume: hold(.volume, "scratch-" + runB, runB)
        case .disable: settings!.enabled = false
        case .attach: boxes.append(Box(id: id(90), name: "late", labels: [:], state: "created", volumes: ["scratch-" + runB]))
        case .recreate:
            if let at = stores.firstIndex(where: { $0.name == "scratch-" + runB }) { stores[at].created = wall.rounded(.down) }
        case .sibling: boxes.append(Box(id: id(91), name: "sibling", state: "running"))
        case .dropImage: images = [:]
        case .replaceEngine: identity = "7d5f3c1e-0000-4000-8000-000000000002"
        case .clock: wall += 40 * day
        case .sleep: wall += 9 * hour; steady += 9 * hour
        case .vanish: boxes.removeAll { $0.id == id(1) }
        }
    }

    // MARK: Docker

    private func json(_ value: Any) -> OrbstackReply { .answer(200, try! JSONSerialization.data(withJSONObject: value)) }
    private func describe(_ store: Store, usage: Bool) -> [String: Any] {
        var value: [String: Any] = ["Name": store.name, "Driver": store.driver, "Scope": store.scope, "Mountpoint": store.path, "CreatedAt": stamp(store.created, 0),
                                    "Labels": store.labels as Any? ?? NSNull(), "Options": store.options as Any? ?? NSNull()]
        if usage { value["UsageData"] = ["Size": store.size, "RefCount": boxes.filter { $0.volumes.contains(store.name) }.count] }
        return value
    }

    func request(_ method: String, _ path: String) -> OrbstackReply {
        if dead { return .lost("dead") }
        count += 1
        steady += 0.01; wall += 0.01
        log.append(method + " " + path)
        // What was right just before an event at this very moment.
        // The last four requests are: list, engine, the item itself, removal. So the item and the settings must be right until
        // the removal, and the rest of its run until the list.
        history.append((own: Set(boxes.filter { allowed && alone($0) }.map(\.id) + stores.filter { store in
                            allowed && !held(.volume, store.name, store.labels?[runLabel]) && !boxes.contains { $0.volumes.contains(store.name) }
                                && (saved?.volumes ?? []).contains { $0.name == store.name && $0.created == stamp(store.created, 0) }
                        }.map(\.name)),
                        all: Set(boxes.filter(mayGo).map(\.id) + stores.filter { mayGo($0, saved?.volumes ?? []) }.map(\.name))))
        for item in events where item.at == count { apply(item.event) }
        if diesAt == count, !diesAfterWork { dead = true; return .lost("dead") }
        var reply = answer(method, path)
        if diesAt == count { dead = true; return .lost("dead") }
        if let changed = trouble(self, method, path) { reply = changed }
        return reply
    }

    private func answer(_ method: String, _ path: String) -> OrbstackReply {
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init), names = parts[0].split(separator: "/").map(String.init)
        let query = parts.count > 1 ? parts[1] : ""
        if method == "DELETE" {
            let target = names.count == 2 ? names[1] : ""
            let right = history.count > 2 && history.last!.own.contains(target) && history[history.count - 3].all.contains(target)
            if !locked { violations.append("a removal without the settings lock") }
            if !(saved?.results.last?.actions.contains { $0.id == target && $0.status == .requested } ?? false) { violations.append("a removal that was not saved first") }
            if log.filter({ $0 == "DELETE " + path }).count > 1 { violations.append("a repeated removal") }
            if names[0] == "containers", query == "v=false&force=false&link=false" {
                guard let at = boxes.firstIndex(where: { $0.id == target }) else { return .answer(404, Data()) }
                if !right { violations.append("container \(boxes[at].name) must stay") }
                if boxes[at].state != "exited" { return .answer(409, Data()) }
                if !mayGo(boxes[at]) { exposed += 1 }
                boxes.remove(at: at)
            } else if names[0] == "volumes", query == "force=false" {
                guard let at = stores.firstIndex(where: { $0.name == target }) else { return .answer(404, Data()) }
                if !right { violations.append("volume \(target) must stay") }
                if boxes.contains(where: { $0.volumes.contains(target) }) { return .answer(409, Data()) }
                if !mayGo(stores[at], saved?.volumes ?? []) { exposed += 1 }
                stores.remove(at: at)
            } else { violations.append("an unexpected removal: \(path)") }
            deleted.append(target)
            return .answer(204, Data())
        }
        switch (names.first, names.count, query) {
        case ("info", 1, ""):
            return json(["ID": identity, "Name": engineName, "OperatingSystem": system, "SystemTime": stamp(wall + skew), "ServerVersion": "29.0",
                         "Containers": boxes.count, "Swarm": ["LocalNodeState": swarm]])
        case ("containers", 2, "all=1"):
            return json(boxes.map { box in
                ["Id": box.id, "Names": ["/" + box.name], "ImageID": box.image, "State": box.state, "Created": 5, "Labels": box.labels,
                 "HostConfig": ["NetworkMode": box.network], "Mounts": box.volumes.map { ["Type": "volume", "Name": $0, "Source": "/var/lib/docker/volumes/\($0)/_data"] }
                     + box.binds.map { ["Type": "bind", "Source": $0] }] as [String: Any]
            })
        case ("containers", 3, ""), ("containers", 3, "size=1"):
            guard let box = boxes.first(where: { $0.id == names[1] }) else { return .answer(404, Data()) }
            return json(["Id": box.id, "Created": "x", "Image": box.image, "Config": ["Labels": box.labels], "SizeRw": 7,
                         "HostConfig": ["AutoRemove": box.autoRemove, "RestartPolicy": ["Name": box.restart]],
                         "State": ["Status": box.state, "Running": box.state == "running", "Paused": false, "Restarting": false, "Dead": false,
                                   "Pid": box.state == "running" ? 9 : 0, "StartedAt": stamp(box.started, 0), "FinishedAt": stamp(box.finished, 0)]])
        case ("images", 3, ""):
            guard let labels = images[names[1]] else { return .answer(404, Data()) }
            return json(["Id": names[1], "Config": ["Labels": labels]])
        case ("system", 2, "type=volume&verbose=1"):
            return json(["VolumeUsage": stores.isEmpty ? [:] : ["TotalCount": stores.count, "Items": stores.map { describe($0, usage: true) }]])
        case ("volumes", 1, _):
            let used = Set(boxes.flatMap(\.volumes))
            guard let filters = query.removingPercentEncoding, filters.contains("dangling") else { return .answer(500, Data()) }
            return json(["Volumes": stores.filter { !used.contains($0.name) && filters.contains($0.name) }.map { describe($0, usage: false) }, "Warnings": NSNull()])
        case ("volumes", 2, ""):
            guard let store = stores.first(where: { $0.name == names[1] }) else { return .answer(404, Data()) }
            return json(describe(store, usage: false))
        default:
            violations.append("an unexpected request: \(method) \(path)")
            return .answer(500, Data())
        }
    }

    var host: OrbstackHost {
        OrbstackHost(get: { [self] path, _ in request("GET", path) }, delete: { [self] path, _ in request("DELETE", path) },
                     wall: { [self] in wall }, steady: { [self] in steady }, freeSpace: { [self] in disk += 1; return 1000 + disk }, settings: { [self] in settings },
                     exclusive: { [self] body in
                         locked = true
                         defer { locked = false; let waiting = late; late = []; waiting.forEach(apply) }
                         try body()
                     },
                     save: { [self] state in
                         if dead || saveFails { throw OrbstackProblem.stop("Cannot save.") }
                         // The same bytes that the next check would read.
                         saved = try JSONDecoder().decode(OrbstackState.self, from: JSONEncoder().encode(state))
                         if !saved!.isValid { violations.append("a report that Lookout cannot read again") }
                     })
    }

    /// One daily check, from the saved state.
    @discardableResult
    func check() -> OrbstackResult? {
        log = []; deleted = []; count = 0; history = []
        var state = saved ?? OrbstackState(due: 0, clock: .init(boot: "b", wall: 0, steady: 0))
        try? OrbstackRunner(host, engine: settings?.engine).check(&state)
        return saved?.results.last
    }
    func pass(_ seconds: Double) { wall += seconds; steady += seconds }
    var removals: Int { log.filter { $0.hasPrefix("DELETE") }.count }
}

/// Two stopped containers of one run, a scratch volume that Lookout saw unused for two days, and work that must stay.
private func scene() -> Engine {
    let engine = Engine()
    let name = "scratch-" + runB
    engine.boxes = [
        Box(id: id(1), name: "job"), Box(id: id(2), name: "helper", volumes: ["anonymous"]),
        Box(id: id(3), name: "server", labels: [:], state: "running", volumes: ["database"]), Box(id: id(4), name: "old", labels: [:]),
    ]
    engine.stores = [Store(name: name, labels: [scratch: "single-use-scratch", runLabel: runB]), Store(name: "database"), Store(name: "anonymous"),
                     Store(name: "detached-database")]
    engine.saved = OrbstackState(due: 0, clock: .init(boot: "b", wall: 0, steady: 0),
                                 volumes: [OrbstackSeen(name: name, created: stamp(origin - 60 * hour, 0), run: runB, unusedSince: Int(origin - 2 * day))])
    return engine
}

@main
struct OrbstackTests {
    nonisolated(unsafe) static var failures = 0, runs = 0
    static let seed = ProcessInfo.processInfo.environment["ORBSTACK_SEED"].flatMap { UInt64($0) } ?? UInt64.random(in: 0...UInt64.max)
    static func check(_ label: String, _ ok: Bool, _ detail: Any = "") {
        if !ok { failures += 1; if failures <= 20 { print("FAIL: \(label) \(detail)") } }
    }
    static let clean = ["DELETE /containers/\(id(1))?v=false&force=false&link=false", "DELETE /containers/\(id(2))?v=false&force=false&link=false",
                 "DELETE /volumes/scratch-\(runB)?force=false"]

    /// The number of requests in one check of the plain scene.
    static let requests = { let engine = scene(); engine.check(); return engine.count }()

    static func main() {
        let parts = ["times": times, "plain": plain, "ages": ages, "protections": protections, "refusals": refusals, "answers": answers,
                     "replies": replies, "limits": limits, "volumes": volumes, "orders": orders, "crashes": crashes, "generated": generated]
        let chosen = CommandLine.arguments.dropFirst()
        for name in chosen.isEmpty ? parts.keys.sorted() : Array(chosen) {
            guard let part = parts[name] else { print("Unknown part \(name)"); exit(2) }
            part()
        }
        print(failures == 0 ? "PASS (\(runs) event orders, seed \(seed))" : "\(failures) FAILED, seed \(seed)")
        exit(failures == 0 ? 0 : 1)
    }

    static func times() {
        for (text, seconds, nanos) in [("2027-01-15T08:00:00Z", 1_800_000_000, 0), ("2027-01-15T16:00:00.5+08:00", 1_800_000_000, 500_000_000),
                                       ("2027-01-15T02:30:00.000000001-05:30", 1_800_000_000, 1), ("1970-01-01T00:00:00Z", 0, 0)] {
            check("time: \(text)", OrbstackTime(text) == OrbstackTime(seconds: seconds, nanos: nanos), OrbstackTime(text) as Any)
        }
        for text in ["", "2027-01-15T08:00:00", "2027-02-30T08:00:00Z", "2027-01-15 08:00:00Z", "2027-01-15T24:00:00Z", "2027-01-15T08:00:00+24:00", "٢٠٢٧-01-15T08:00:00Z", "2027-01-15T08:00:00Zx"] {
            check("time: '\(text)' is refused", OrbstackTime(text) == nil)
        }
        check("time: year 1 is before all real times", (OrbstackTime("0001-01-01T00:00:00Z")?.seconds ?? 1) < 0)
    }

    static func plain() {
        do {
            let engine = scene()
            let result = engine.check()
            check("check: exactly the marked items go, with exact requests", engine.log.filter { $0.hasPrefix("DELETE") } == clean, engine.log)
            check("check: the result is complete and confirmed", result?.outcome == .complete && result?.actions.map(\.status) == [.removed, .removed, .removed], result as Any)
            check("check: estimates come from Docker", result?.actions.map(\.bytes) == [7, 7, 5_000_000])
            check("check: free space is a separate reading", result?.freeBefore == 1001 && result?.freeAfter == 1002)
            check("check: the volumes of a removed container stay", engine.stores.map(\.name) == ["database", "anonymous", "detached-database"])
            check("check: other containers stay", engine.boxes.map(\.name) == ["server", "old"])
            check("check: the next check is a day later", engine.saved.map { $0.due >= Int(engine.wall + day) - 1 } == true)
            engine.pass(day)
            let second = engine.check()
            check("check: a second pass removes nothing more", engine.removals == 0 && second?.outcome == .complete && second?.actions.isEmpty == true)
            check("check: no rule was broken", engine.violations.isEmpty, engine.violations)
        }
    }

    static func ages() {
        // The 24-hour limit, to the nanosecond that Docker reports. The first reading of the clock is 10 ms later.
        for (age, gone) in [(day - 0.011, false), (day - 0.0101, false), (day - 0.0099, true), (day, true), (0, false), (-hour, false)] {
            let engine = scene(); engine.stores = []; engine.boxes = [engine.boxes[0]]
            engine.boxes[0].finished = origin - age
            engine.check()
            check("age: stopped \(age) seconds before the check", engine.boxes.isEmpty == gone && engine.violations.isEmpty, engine.violations)
        }
        do {
            let engine = scene(); engine.stores = []; engine.boxes = [engine.boxes[0]]; engine.boxes[0].finished = -62_135_596_800
            engine.check()
            check("age: Docker's empty finish time is not an age", engine.removals == 0)
        }
    }

    static func protections() {
        // Each protection, alone. The unchanged scene removes all three.
        let protections: [(String, Set<String>, (Engine) -> Void)] = [
            ("a running container protects its run", ["job", "helper"], { $0.boxes[0].state = "running" }),
            ("a created container protects its run", ["job", "helper"], { $0.boxes[1].state = "created" }),
            ("a paused container", ["job", "helper"], { $0.boxes[0].state = "paused" }),
            ("a dead container", ["job", "helper"], { $0.boxes[0].state = "dead" }),
            ("a keep label", ["job", "helper"], { $0.boxes[0].labels["local.lookout.keep"] = "" }),
            ("a debug label, also when false", ["job", "helper"], { $0.boxes[0].labels["local.lookout.debug"] = "false" }),
            ("an unknown Lookout label", ["job", "helper"], { $0.boxes[0].labels["local.lookout.typo"] = "1" }),
            ("another mark", ["job", "helper"], { $0.boxes[0].labels[mark] = "true" }),
            ("a run that is not a UUID", ["job"], { $0.boxes[0].labels[runLabel] = "tests" }),
            ("no run", ["job"], { $0.boxes[0].labels[runLabel] = nil }),
            ("a mark inherited from the image", ["job", "helper"], { $0.images[digest(1)] = [mark: "disposable-test", runLabel: runA] }),
            ("a missing image", ["job", "helper"], { $0.images = [:] }),
            ("a restart policy", ["job", "helper"], { $0.boxes[0].restart = "unless-stopped" }),
            ("automatic removal by Docker", ["job", "helper"], { $0.boxes[0].autoRemove = true }),
            ("a shared network", ["job", "helper"], { $0.boxes[2].network = "container:" + id(1) }),
            ("a recent sibling", ["job", "helper"], { $0.boxes[1].finished = origin - hour }),
            ("a held container", ["job", "helper"], { $0.apply(.keepContainer) }),
            ("a held run", ["job", "helper"], { $0.apply(.keepRun) }),
            ("a held volume", ["volume"], { $0.apply(.keepVolume) }),
            ("a volume that a stopped container mounts", ["volume"], { $0.boxes[3].volumes = ["scratch-" + runB] }),
            ("a volume that a new container reserves", ["volume"], { $0.apply(.attach) }),
            ("a volume below a bind mount", ["volume"], { $0.boxes[3].binds = ["/var/lib/docker"] }),
            ("a volume of a run that still exists", ["volume", "job"], { $0.boxes[0].labels[runLabel] = runB; $0.boxes[0].finished = origin - hour }),
            ("a volume that is a bind mount", ["volume"], { $0.stores[0].options = ["type": "none", "o": "bind", "device": "/data"] }),
            ("a volume of another driver", ["volume"], { $0.stores[0].driver = "nfs" }),
            ("a volume with labels of another tool", ["volume"], { $0.stores[0].labels!["com.docker.compose.project"] = "x" }),
            ("a volume without its run in the name", ["volume"], { $0.stores[0].labels![runLabel] = runC }),
            ("a volume that is not marked as single use", ["volume"], { $0.stores[0].labels![scratch] = "disposable-test" }),
            ("a new volume", ["volume"], { $0.stores[0].created = origin - hour }),
            ("a volume created again since the last check", ["volume"], { $0.stores[0].created = origin - 25 * hour }),
            ("a volume without an earlier observation", ["volume"], { $0.saved!.volumes = [] }),
            ("a volume that was shared once", ["volume"], { $0.saved!.volumes[0].shared = true }),
            ("a volume with a future observation", ["volume"], { $0.saved!.volumes[0].unusedSince = Int(origin + day) }),
        ]
        for (label, stay, change) in protections {
            let engine = scene()
            change(engine)
            engine.check()
            let left = Set(engine.boxes.map(\.name) + (engine.stores.contains { $0.name == "scratch-" + runB } ? ["volume"] : []))
            let expected = stay.union(["server", "old"]).union(engine.boxes.contains { $0.name == "late" } ? ["late"] : [])
            check("protect: \(label)", left == expected && engine.violations.isEmpty, "\(left) \(engine.violations)")
        }
    }

    static func refusals() {
        // Whole checks that must not remove anything.
        let refusals: [(String, OrbstackResult.Outcome, (Engine) -> Void)] = [
            ("another engine name", .unavailable, { $0.engineName = "docker-desktop" }), ("another system", .unavailable, { $0.system = "Ubuntu" }),
            ("an engine without an ID", .unavailable, { $0.identity = "x" }), ("an engine that the user did not choose", .unavailable, { $0.apply(.replaceEngine) }),
            ("a swarm", .unavailable, { $0.swarm = "active" }), ("an engine clock that is behind", .unavailable, { $0.skew = -90 }),
            ("an engine clock that is ahead", .unavailable, { $0.skew = 90 }), ("a setting that is off", .partial, { $0.settings!.enabled = false }),
            ("no connection", .unavailable, { $0.trouble = { _, _, _ in .unsent("x") } }),
        ]
        for (label, outcome, change) in refusals {
            let engine = scene()
            change(engine)
            let result = engine.check()
            check("refuse: \(label)", engine.removals == 0 && result?.outcome == outcome && result?.problems.isEmpty == false, result as Any)
            let wait = Double(engine.saved!.due) - engine.wall
            check("refuse: \(label) does not cause a retry storm", outcome == .unavailable ? wait > 3000 : wait > day - 60, wait)
        }
        do {
            let engine = scene(); engine.saveFails = true
            engine.check()
            check("refuse: a report that cannot be saved stops the check before it contacts the engine", engine.log.isEmpty)
        }
    }

    static func answers() {
        // Damaged, partial, late and refused answers.
        let bad: [OrbstackReply] = [.answer(500, Data()), .answer(200, Data()), .answer(200, Data("[]".utf8)), .answer(200, Data("{".utf8)), .answer(200, Data("null".utf8)),
                                    .answer(200, Data(#"[{"Id":"x"}]"#.utf8)), .lost("late"), .answer(301, Data())]
        for (place, needed) in [("/info", 0), ("/containers/json", 0), ("/containers/\(id(1))/json", 1), ("/images/", 1), ("/system/df", 2), ("/volumes?", 2)] {
            for reply in bad {
                let engine = scene()
                engine.trouble = { _, method, path in method == "GET" && path.hasPrefix(place) && !path.hasSuffix("size=1") ? reply : nil }
                let result = engine.check()
                // An empty list is a valid list of images only for another request, never here.
                check("answer: \(place) \(reply) removes nothing that needs it", engine.deleted.count == (needed == 0 ? 0 : needed == 1 ? 1 : 2) && engine.violations.isEmpty, engine.deleted)
                check("answer: \(place) \(reply) is reported", result?.outcome != .complete && result?.problems.isEmpty == false, result as Any)
            }
        }
        for (label, change) in [("a missing row", { (list: inout [[String: Any]]) in _ = list.removeLast() }), ("a row without mounts", { $0[3]["Mounts"] = NSNull() }),
                                ("a row twice", { $0[3] = $0[2] }), ("a row with a short ID", { $0[3]["Id"] = "abc" })] as [(String, (inout [[String: Any]]) -> Void)] {
            let engine = scene()
            let boxes = engine.boxes
            engine.trouble = { _, _, path in
                guard path == "/containers/json?all=1" else { return nil }
                let other = scene(); other.boxes = boxes
                guard case .answer(_, let data) = other.request("GET", path), var list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
                change(&list)
                return .answer(200, try! JSONSerialization.data(withJSONObject: list))
            }
            let result = engine.check()
            check("answer: \(label) makes the list incomplete", engine.removals == 0 && result?.outcome == .partial, result as Any)
        }
    }

    static func replies() {
        // Replies to a removal. Never a second request for the same item, and never a false claim.
        for (label, reply, works, status, more) in [
            ("a conflict", OrbstackReply.answer(409, Data()), false, OrbstackAction.Status.kept, true), ("an item that is gone", .answer(404, Data()), true, .gone, true),
            ("an error that did nothing", .answer(500, Data()), false, .failed, false), ("an error after the work", .answer(500, Data()), true, .gone, false),
            ("a lost reply after the work", .lost("late"), true, .gone, false), ("a lost reply without the work", .lost("late"), false, .failed, false),
            ("no connection", .unsent("x"), false, .failed, false),
        ] {
            let engine = scene()
            let before = engine.boxes[0]
            engine.trouble = { engine, method, path in
                guard method == "DELETE", path.contains(id(1)) else { return nil }
                if !works { engine.boxes.insert(before, at: 0) }
                return reply
            }
            let result = engine.check()
            check("reply: \(label)", result?.actions.first?.status == status && engine.violations.isEmpty, "\(result as Any) \(engine.violations)")
            check("reply: \(label) \(more ? "lets the check go on" : "stops the check")", engine.removals == (more ? 3 : 1) && (result?.outcome == .complete) == more, engine.log)
        }
        do {
            let engine = scene()
            engine.trouble = { engine, method, path in engine.removals > 0 ? .lost("late") : nil }
            let result = engine.check()
            check("reply: an engine that stays silent gives an unknown result", result?.actions.map(\.status) == [.unknown] && result?.outcome == .partial, result as Any)
            engine.trouble = { _, _, _ in nil }
            engine.pass(day + 60)
            engine.check()
            check("reply: the next check finds out", engine.saved!.results.dropLast().last?.actions.map(\.status) == [.gone] && engine.saved!.results.last?.actions.count == 2)
        }
    }

    static func limits() {
        do {
            let engine = scene(); engine.stores = []
            engine.boxes = (1...60).map { Box(id: id($0), name: "job\($0)", labels: [mark: "disposable-test", runLabel: UUID().uuidString]) }
            let result = engine.check()
            check("limit: one check removes 50 items", engine.removals == 50 && engine.boxes.count == 10 && result?.outcome == .partial, engine.removals)
            engine.pass(day + 60); engine.check()
            check("limit: the next check removes the rest", engine.boxes.isEmpty && engine.violations.isEmpty, engine.violations)
        }
        do {
            let engine = scene()
            engine.trouble = { engine, _, _ in engine.steady += 4; engine.wall += 4; return nil }
            engine.check()
            check("limit: a slow engine ends the check in time", engine.steady - 1000 < 60, engine.steady)
        }
    }

    static func volumes() {
        // Two days in the life of a scratch volume.
        do {
            let engine = scene(); engine.saved!.volumes = []; engine.boxes = [Box(id: id(1), name: "job", labels: [mark: "disposable-test", runLabel: runB], volumes: ["scratch-" + runB])]
            var gone: [Int] = []
            for number in 0..<4 {
                engine.check()
                if engine.deleted.contains("scratch-" + runB) { gone.append(number) }
                engine.pass(day + 60)
        }
        check("volume: it goes on the second check that sees it unused", gone == [2] && engine.violations.isEmpty, "\(gone) \(engine.violations)")
        }
        do {
            let engine = scene(); engine.saved!.volumes = []
            engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], volumes: ["scratch-" + runB])]
            engine.check()
            engine.boxes = []
            for _ in 0..<5 { engine.pass(day + 60); engine.check() }
            check("volume: use by another run protects it for good", engine.stores.contains { $0.name == "scratch-" + runB } && engine.saved!.volumes.first?.shared == true)
        }
    }

    static func orders() {
        // Every event before every request, then pairs of events. Docker cannot delete on a condition, so an event between
        // the last read and the removal is the one gap that stays. `exposed` counts it.
        var exposed: Set<String> = []
        for event in Event.allCases {
            for at in 1...requests {
                let engine = scene(); engine.events = [(at, event)]
                engine.check(); runs += 1
                check("order: \(event) before request \(at)", engine.violations.isEmpty, engine.violations)
                if engine.exposed > 0 { exposed.insert("\(event)") }
                let gone = !engine.boxes.contains { $0.id == id(1) }
                if event == .start, engine.boxes.first(where: { $0.id == id(1) })?.state != "running", !engine.deleted.contains(id(1)) { check("order: a started container stays", gone) }
                if event == .attach, engine.boxes.contains(where: { $0.name == "late" }), !engine.stores.contains(where: { $0.name == "scratch-" + runB }) {
                    check("order: a volume goes only before something uses it", engine.log.firstIndex { $0.hasPrefix("DELETE /volumes") }! + 1 < at)
                }
            }
        }
        check("order: only these events can fall into the last gap", exposed.isSubset(of: ["finishAgain", "recreate", "sibling", "dropImage", "replaceEngine", "clock", "sleep"]), exposed)
        check("order: the gap was reached, so the cases are real", exposed.contains("finishAgain") && exposed.contains("recreate"), exposed)
        var random = Random(state: seed)
        for _ in 0..<3000 {
            let pair = (0..<2).map { _ in (Int.random(in: 1...requests, using: &random), Event.allCases.randomElement(using: &random)!) }
            let engine = scene(); engine.events = pair.map { (at: $0.0, event: $0.1) }
            engine.check(); runs += 1
            check("order: \(pair) seed \(seed)", engine.violations.isEmpty, engine.violations)
        }
    }

    static func crashes() {
        // A check that dies at any request, before or after the engine did the work.
        for at in 1...requests {
            for after in [false, true] {
                let engine = scene(); (engine.diesAt, engine.diesAfterWork) = (at, after)
                engine.check(); runs += 1
                let state = engine.saved!, first = engine.deleted
                check("crash \(at) \(after): the next check waits a day", state.due >= Int(origin + day), state.due)
                let claimed = Set(state.results.last!.actions.filter { [.removed, .gone].contains($0.status) }.map(\.id))
                check("crash \(at) \(after): nothing is claimed that did not happen", claimed.isSubset(of: first))
                check("crash \(at) \(after): each removal is at least on record", Set(first).isSubset(of: state.results.last!.actions.map(\.id)))
                engine.diesAt = nil; engine.dead = false
                engine.pass(day + 60)
                engine.check()
                check("crash \(at) \(after): the next check repeats nothing and finishes the work", Set(first).isDisjoint(with: engine.deleted)
                    && Set(first + engine.deleted) == [id(1), id(2), "scratch-" + runB] && engine.violations.isEmpty, "\(first) \(engine.deleted) \(engine.violations)")
                check("crash \(at) \(after): the record is settled", engine.saved!.results.dropLast().last.map { old in
                    old.outcome != .running && !old.actions.contains { [.requested, .unknown].contains($0.status) }
                } == true, engine.saved!.results)
            }
        }
    }

    static func generated() {
        // Generated engines. What goes must be exactly what the requirements allow.
        var removed = 0, random = Random(state: seed)
        for number in 0..<4000 {
            let engine = Engine()
            engine.images = [digest(1): [:], digest(2): [mark: "disposable-test"], digest(3): ["local.lookout.image": "disposable-test"]]
            func pick<T>(_ usual: T, _ others: [T]) -> T { Int.random(in: 0..<8, using: &random) > 0 ? usual : others.randomElement(using: &random)! }
            let runs = [runA, runB, runC]
            engine.stores = (0..<Int.random(in: 0...4, using: &random)).map { n in
                let run = runs.randomElement(using: &random)!
                var store = Store(name: "s\(n)-" + pick(run, runs), labels: pick([scratch: "single-use-scratch", runLabel: run], [nil, [scratch: "x", runLabel: run], [runLabel: run]]))
                store.created = origin - pick(60, [1, 23.9, 24.1]) * hour
                store.options = pick(nil, [["device": "/x"]])
                return store
            }
            engine.boxes = (0..<Int.random(in: 0...6, using: &random)).map { n in
                var box = Box(id: id(n + 1), name: "c\(n)")
                box.labels = pick([mark: "disposable-test", runLabel: runs.randomElement(using: &random)!], [[:], [mark: "disposable-test"], [mark: "x", runLabel: runA]])
                if pick(false, [true]) { box.labels[["local.lookout.keep", "local.lookout.debug", "local.lookout.typo"].randomElement(using: &random)!] = "0" }
                box.image = pick(digest(1), [digest(2), digest(3), digest(4)])
                if box.image == digest(3) { box.labels["local.lookout.image"] = "disposable-test" }
                box.state = pick("exited", ["running", "created", "paused"])
                box.finished = origin - pick(30, [23.99, 24.01, 1]) * hour
                box.restart = pick("no", ["always", "on-failure"])
                box.autoRemove = pick(false, [true])
                box.network = pick("bridge", ["container:" + id(1)])
                box.volumes = pick([], [["s0-" + runA], engine.stores.map(\.name)])
                return box
            }
            if pick(false, [true]) { engine.apply([.keepContainer, .keepRun, .keepVolume].randomElement(using: &random)!) }
            let seen = engine.stores.map { store in
                OrbstackSeen(name: store.name, created: stamp(store.created, 0), run: store.labels?[runLabel] ?? "",
                             unusedSince: pick(Int(origin - 2 * day), [nil, Int(origin - 23 * hour)]), shared: pick(false, [true]))
            }
            engine.saved = OrbstackState(due: 0, clock: .init(boot: "b", wall: 0, steady: 0), volumes: seen)
            let expected = Set(engine.boxes.filter(engine.mayGo).map(\.id) + engine.stores.filter { store in
                engine.mayGo(store, seen) && !engine.boxes.contains { box in !["s0-" + runA].isEmpty && box.volumes.contains(store.name) }
            }.map(\.name))
            engine.check()
            removed += engine.deleted.count
            check("generated \(number) seed \(seed)", Set(engine.deleted) == expected && engine.violations.isEmpty, "\(engine.deleted) \(expected) \(engine.violations)")
        }
        check("generated: the cases remove something", removed > 1000, removed)
    }
}
