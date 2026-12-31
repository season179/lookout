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
    var created = origin - 50 * hour, started = origin - 40 * hour, finished = origin - 30 * hour
    var restart = "no", autoRemove = false, network = "bridge", pid = "", ipc = "private"
    var from: [String] = [], links: [String] = [], execs: [String] = []
    var volumes: [String] = [], binds: [String] = []

    var run: String? { labels[runLabel]?.lowercased() }
    func needs(_ other: Box) -> Bool {
        [network, pid, ipc].contains { ["container:" + other.id, "container:" + other.name].contains($0) }
            || from.contains { [other.id, other.name].contains($0.components(separatedBy: ":")[0]) } || links.contains { $0.hasPrefix("/\(other.name):") }
    }
}

private struct Store {
    var name: String
    var labels: [String: String]?
    var created = origin - 60 * hour
    var driver = "local", scope = "local", options: [String: String]?
    var size = 5_000_000
    var path: String { "/var/lib/docker/volumes/\(name)/_data" }
    var run: String? { labels?[runLabel]?.lowercased() }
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
    case start, finishAgain, keepContainer, keepRun, keepVolume, disable, attach, bind, recreate, sibling, siblingAgain, siblingPolicy, keepBeside, join
    case dropImage, replaceEngine, clock, sleep, vanish
}

/// Everything that a removal depends on, at one moment, and the rules from the requirements.
private struct World {
    var boxes: [Box] = [], stores: [Store] = []
    var images: [String: [String: String]] = [digest(1): [:]]
    var identity = engineID
    var wall = origin
    var home = "/Users/x"
    var settings: OrbstackSettings? = OrbstackSettings(enabled: true, engine: engineID, since: 1)

    var allowed: Bool { settings?.enabled == true && settings?.engine == identity }
    func held(_ kind: OrbstackHold.Kind, _ id: String, _ run: String?) -> Bool {
        (settings?.keep ?? []).contains { hold in
            (hold.kind == kind && hold.id == id) || (run != nil && [hold.run, hold.kind == .run ? hold.id : nil].contains { $0?.lowercased() == run!.lowercased() })
        }
    }
    /// A container by itself: marked, stopped for a day, and nothing can start it.
    func own(_ box: Box) -> Bool {
        guard box.state == "exited", wall - box.finished >= day, box.labels[mark] == "disposable-test" else { return false }
        guard let run = box.run, UUID(uuidString: run) != nil, let image = images[box.image] else { return false }
        return image[mark] == nil && image[runLabel] == nil && !["keep", "debug", "typo"].contains { box.labels["local.lookout." + $0] != nil }
            && box.restart == "no" && !box.autoRemove && box.execs.isEmpty && box.created <= box.started && box.started <= box.finished
    }
    func members(_ box: Box) -> [Box] { boxes.filter { $0.id == box.id || (box.run != nil && $0.run == box.run) } }
    func free(_ box: Box) -> Bool { !held(.container, box.id, box.run) && !boxes.contains { $0.id != box.id && $0.needs(box) } }
    func mustStay(_ store: Store) -> Bool {
        held(.volume, store.name, store.labels?[runLabel]) || (store.labels ?? [:]).keys.contains { $0.hasPrefix("local.lookout.") && ![scratch, runLabel].contains($0) }
    }
    /// The path shows files of the volume: its own folder, or the folder that its `device` option names.
    func shows(_ path: String?, _ store: Store) -> Bool {
        path.map { path in [store.path, store.options?["device"]].contains { $0.map { sameFiles(path, $0) } == true } } ?? false
    }
    /// One path is the other, or a folder above it. Docker's volume folder is on Linux, so its paths match only in the same case.
    /// OrbStack shows the content of each volume in the home folder on the Mac too, and Mac paths match in any case.
    private func sameFiles(_ a: String, _ b: String) -> Bool {
        let tree = "/var/lib/docker/volumes", view = home + "/OrbStack/docker/volumes"
        func inside(_ path: String, _ folder: String) -> Bool { (path + "/").hasPrefix(folder + "/") }
        func near(_ a: String, _ b: String) -> Bool { inside(a, b) || inside(b, a) }
        /// The one short way to write a Mac path, in small letters. Each front counts once, in this order. A folder above a front contains the whole Mac.
        func short(_ path: String) -> String {
            var path = path.lowercased()
            for front in ["/mnt/mac", "/system/volumes/data"] {
                if inside(path, front) { path.removeFirst(front.count) } else if inside(front, path) { return "" }
            }
            return path
        }
        func nearOnMac(_ a: String, _ b: String) -> Bool { near(short(a), short(b)) }
        /// Where the Mac shows a path of Linux. The view leaves out `_data`, the folder with the content, and all that is beside it.
        func shown(_ path: String) -> String? {
            guard inside(path, tree) else { return inside(tree, path) ? view : nil }
            var parts = path.dropFirst(tree.count).split(separator: "/")
            if parts.count > 1, parts.remove(at: 1) != "_data" { return nil }
            return ([view] + parts.map(String.init)).joined(separator: "/")
        }
        let a = a == "/" ? "" : a, b = b == "/" ? "" : b
        switch (inside(a, tree), inside(b, tree)) {
        case (true, true): return near(a, b)
        case (true, false): return near(a, b) || shown(a).map { nearOnMac($0, b) } == true
        case (false, true): return near(a, b) || shown(b).map { nearOnMac(a, $0) } == true
        case (false, false): return nearOnMac(a, b) || shown(a).map { nearOnMac($0, b) } == true || shown(b).map { nearOnMac(a, $0) } == true
        }
    }
    /// By name, by a bind mount, or through another volume with the same files.
    func touches(_ box: Box, _ store: Store) -> Bool {
        box.volumes.contains(store.name) || box.binds.contains { shows($0, store) }
            || stores.contains { ($0.options != nil || store.options != nil) && box.volumes.contains($0.name) && (shows($0.path, store) || shows($0.options?["device"], store)) }
    }
    /// No volume of the run, and no volume that the container uses, must stay.
    func noVeto(_ run: String, _ box: Box?) -> Bool {
        !stores.contains { store in
            (store.labels?[runLabel]?.lowercased() == run || store.name.lowercased().contains(run) || box.map { touches($0, store) } == true) && mustStay(store)
        }
    }
    func mayGo(_ box: Box) -> Bool { allowed && members(box).allSatisfy { own($0) && free($0) && noVeto($0.run!, $0) } }

    func users(_ store: Store) -> [Box] { boxes.filter { touches($0, store) } }
    func strangers(_ store: Store) -> [Box] { users(store).filter { $0.run == nil || $0.run != store.run } }
    /// A volume by itself.
    func own(_ store: Store) -> Bool {
        guard store.labels?.count == 2, store.labels?[scratch] == "single-use-scratch", let run = store.labels?[runLabel], UUID(uuidString: run) != nil else { return false }
        // Every place where a UUID can start.
        let shape = String(store.name.map { $0.isHexDigit ? "h" : $0 }), ids = shape.indices.filter { shape[$0...].hasPrefix("hhhhhhhh-hhhh-hhhh-hhhh-hhhhhhhhhhhh") }.count
        return store.name.contains(run) && ids == 1 && store.driver == "local" && (store.options ?? [:]).isEmpty && wall - store.created >= day && noVeto(run.lowercased(), nil)
    }
    func unused(_ store: Store) -> Bool { users(store).isEmpty && !stores.contains { $0.name != store.name && shows($0.options?["device"], store) } && !boxes.contains { $0.run != nil && $0.run == store.run } }
    func mayGo(_ store: Store, _ seen: [OrbstackSeen]) -> Bool {
        allowed && own(store) && unused(store) && seen.contains {
            $0.name == store.name && $0.created == stamp(store.created, 0) && !$0.shared && ($0.unusedSince.map { wall - Double($0) >= day && Double($0) >= store.created.rounded(.down) } ?? false)
        }
    }
}

@dynamicMemberLookup
private final class Engine {
    var now = World()
    subscript<T>(dynamicMember path: WritableKeyPath<World, T>) -> T { get { now[keyPath: path] } set { now[keyPath: path] = newValue } }
    var root: String? = "/var/lib/docker"
    var engineName = "orbstack", system = "OrbStack", swarm = "inactive"
    var steady = 1000.0, skew = 0.0, boot = "b"
    var saved: OrbstackState?, damaged = false, setAside = 0
    var disk = 0

    var count = 0
    var events: [(at: Int, event: Event)] = []
    /// Changes one answer: nil keeps it. The engine does the work first.
    var trouble: (_ engine: Engine, _ method: String, _ path: String) -> OrbstackReply? = { _, _, _ in nil }
    var onSave: (Engine) -> Void = { _ in }
    var diesAt: Int?, diesAfterWork = false, dead = false
    var saveFails = false
    var log: [String] = [], deleted: [String] = [], violations: [String] = []
    var exposed = 0
    /// Volumes that a stranger used while Lookout read the containers. They must stay for good.
    var shared: Set<String> = []
    private var history: [World] = []  // Just before each request in `log`.
    private var locked = false, late: [Event] = []

    // MARK: Events

    func apply(_ event: Event) {
        let settingsEvents: [Event] = [.keepContainer, .keepRun, .keepVolume, .disable]
        if locked, settingsEvents.contains(event) { late.append(event); return }  // The command waits for the lock.
        func hold(_ kind: OrbstackHold.Kind, _ id: String, _ run: String?) { now.settings!.keep.append(OrbstackHold(kind: kind, id: id, name: "x", run: run, since: 1)) }
        func change(_ number: Int, _ body: (inout Box) -> Void) { if let at = now.boxes.firstIndex(where: { $0.id == id(number) }) { body(&now.boxes[at]) } }
        let wall = now.wall, name = "scratch-" + runB
        switch event {
        case .start: change(1) { $0.state = "running"; $0.started = wall }
        case .finishAgain: change(1) { $0.started = wall; $0.finished = wall }
        case .siblingAgain: change(2) { $0.started = wall - 61; $0.finished = wall - 60 }
        case .siblingPolicy: change(2) { $0.restart = "always" }
        case .keepContainer: hold(.container, id(1), runA)
        case .keepRun: hold(.run, runA.lowercased(), nil)
        case .keepVolume: hold(.volume, name, runB)
        case .disable: now.settings!.enabled = false
        case .attach: now.boxes.append(Box(id: id(90), name: "late", labels: [:], state: "created", volumes: [name]))
        case .bind: now.boxes.append(Box(id: id(92), name: "late", labels: [:], binds: ["/var/lib/docker/volumes/\(name)/_data"]))
        case .recreate: if let at = now.stores.firstIndex(where: { $0.name == name }) { now.stores[at].created = wall.rounded(.down) }
        case .sibling: now.boxes.append(Box(id: id(91), name: "sibling", state: "running"))
        case .join: now.boxes.append(Box(id: id(93), name: "joined", labels: [:], pid: "container:" + id(1)))
        case .keepBeside: now.stores.append(Store(name: "debug-" + runA, labels: ["local.lookout.keep": "1"]))
        case .dropImage: now.images = [:]
        case .replaceEngine: now.identity = "7d5f3c1e-0000-4000-8000-000000000002"
        case .clock: now.wall += 40 * day
        case .sleep: now.wall += 9 * hour; steady += 9 * hour
        case .vanish: now.boxes.removeAll { $0.id == id(1) }
        }
    }

    // MARK: Docker

    private func json(_ value: Any) -> OrbstackReply { .answer(200, try! JSONSerialization.data(withJSONObject: value)) }
    private func describe(_ store: Store) -> [String: Any] {
        ["Name": store.name, "Driver": store.driver, "Scope": store.scope, "Mountpoint": store.path, "CreatedAt": stamp(store.created, 0),
         "Labels": store.labels as Any? ?? NSNull(), "Options": store.options as Any? ?? NSNull()]
    }

    func request(_ method: String, _ path: String) -> OrbstackReply {
        if dead { return .lost("dead") }
        count += 1
        steady += 0.01; now.wall += 0.01
        log.append(method + " " + path)
        history.append(now)
        for item in events where item.at == count { apply(item.event) }
        if diesAt == count, !diesAfterWork { dead = true; return .lost("dead") }
        var reply = answer(method, path)
        if diesAt == count { dead = true; return .lost("dead") }
        if let changed = trouble(self, method, path) { reply = changed }
        return reply
    }

    /// What the last request of this kind saw.
    private func seen(_ line: String) -> World? { log.dropLast().lastIndex(of: "GET " + line).map { history[$0 + 1] } }

    /// True if everything that Lookout could still read before this removal allowed it. Each part counts at its last reading.
    private var agreed: Bool { now.settings?.enabled == true && seen("/info")?.identity == now.settings?.engine }
    private func wasRight(_ box: Box) -> Bool {
        guard let list = seen("/containers/json?all=1"), let volumes = seen("/volumes"), let run = box.run, list.boxes.contains(where: { $0.id == box.id }) else { return false }
        return agreed && volumes.noVeto(run, box) && list.members(box).allSatisfy { member in
            guard let look = seen("/containers/\(member.id)/json"), var same = look.boxes.first(where: { $0.id == member.id }) else { return false }
            if now.images.isEmpty { same.image = digest(1) }  // Labels of an image never change, so a later loss of the image means nothing.
            var known = look
            if known.images.isEmpty { known.images = World().images }
            return known.own(same) && list.free(member) && !now.held(.container, member.id, member.run) && volumes.noVeto(run, member)
        }
    }
    private func wasRight(_ store: Store) -> Bool {
        guard let list = seen("/containers/json?all=1"), let volumes = seen("/volumes"), let same = volumes.stores.first(where: { $0.name == store.name }),
              let last = seen("/volumes/" + store.name)?.stores.first(where: { $0.name == store.name }), last.created == same.created, last.labels == same.labels
        else { return false }
        return agreed && !now.mustStay(store) && volumes.own(same) && list.unused(same) && !shared.contains(store.name)
            && (saved?.volumes ?? []).contains { $0.name == same.name && $0.created == stamp(same.created, 0) && !$0.shared && now.wall - Double($0.unusedSince ?? .max) >= day }
    }

    private func answer(_ method: String, _ path: String) -> OrbstackReply {
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init), names = parts[0].split(separator: "/").map(String.init)
        let query = parts.count > 1 ? parts[1] : ""
        if method == "DELETE" {
            let target = names.count == 2 ? names[1] : ""
            if !locked { violations.append("a removal without the settings lock") }
            if !(saved?.results.last?.actions.contains { $0.id == target && $0.status == .requested } ?? false) { violations.append("a removal that was not saved first") }
            if log.filter({ $0 == "DELETE " + path }).count > 1 { violations.append("a repeated removal") }
            if names[0] == "containers", query == "v=false&force=false&link=false" {
                guard let at = now.boxes.firstIndex(where: { $0.id == target }) else { return .answer(404, Data()) }
                if !wasRight(now.boxes[at]) { violations.append("container \(now.boxes[at].name) must stay") }
                if now.boxes[at].state != "exited" { return .answer(409, Data()) }
                if !now.mayGo(now.boxes[at]) { exposed += 1 }
                now.boxes.remove(at: at)
            } else if names[0] == "volumes", query == "force=false" {
                guard let at = now.stores.firstIndex(where: { $0.name == target }) else { return .answer(404, Data()) }
                if !wasRight(now.stores[at]) { violations.append("volume \(target) must stay") }
                if now.boxes.contains(where: { $0.volumes.contains(target) }) { return .answer(409, Data()) }
                if !now.mayGo(now.stores[at], saved?.volumes ?? []) { exposed += 1 }
                now.stores.remove(at: at)
            } else { violations.append("an unexpected removal: \(path)") }
            deleted.append(target)
            return .answer(204, Data())
        }
        switch (names.first, names.count, query) {
        case ("info", 1, ""):
            return json((root.map { ["DockerRootDir": $0] } ?? [:]).merging(["ID": now.identity, "Name": engineName, "OperatingSystem": system, "SystemTime": stamp(now.wall + skew), "ServerVersion": "29.0",
                         "Containers": now.boxes.count, "Swarm": ["LocalNodeState": swarm]] as [String: Any]) { $1 })
        case ("containers", 2, "all=1"):
            shared.formUnion(now.stores.filter { !now.strangers($0).isEmpty }.map(\.name))
            return json(now.boxes.map { box in
                ["Id": box.id, "Names": ["/" + box.name], "ImageID": box.image, "State": box.state, "Created": Int(box.created), "Labels": box.labels,
                 "Mounts": box.volumes.map { ["Type": "volume", "Name": $0, "Source": "/var/lib/docker/volumes/\($0)/_data"] }
                     + box.binds.map { ["Type": "bind", "Source": $0] }] as [String: Any]
            })
        case ("containers", 3, ""), ("containers", 3, "size=1"):
            guard let box = now.boxes.first(where: { $0.id == names[1] }) else { return .answer(404, Data()) }
            return json(["Id": box.id, "Created": stamp(box.created, 0), "Image": box.image, "Config": ["Labels": box.labels], "SizeRw": 7,
                         "ExecIDs": box.execs.isEmpty ? NSNull() : box.execs as Any,
                         "HostConfig": ["AutoRemove": box.autoRemove, "RestartPolicy": ["Name": box.restart], "NetworkMode": box.network, "PidMode": box.pid,
                                        "IpcMode": box.ipc, "VolumesFrom": box.from.isEmpty ? NSNull() : box.from as Any, "Links": box.links.isEmpty ? NSNull() : box.links as Any],
                         "State": ["Status": box.state, "Running": box.state == "running", "Paused": false, "Restarting": false, "Dead": false,
                                   "Pid": box.state == "running" ? 9 : 0, "StartedAt": stamp(box.started, 0), "FinishedAt": stamp(box.finished, 0)]])
        case ("images", 3, ""):
            guard let labels = now.images[names[1]] else { return .answer(404, Data()) }
            // Docker leaves out the labels if there are none.
            return json(["Id": names[1], "Config": labels.isEmpty ? [:] : ["Labels": labels]])
        case ("system", 2, "type=volume&verbose=1"):
            return json(["VolumeUsage": now.stores.isEmpty ? [:] : ["TotalCount": now.stores.count, "Items": now.stores.map { ["Name": $0.name, "UsageData": ["Size": $0.size, "RefCount": 0]] }]])
        case ("volumes", 1, _):
            let used = Set(now.boxes.flatMap(\.volumes)), filters = query.removingPercentEncoding ?? "?"
            guard ["", #"filters={"dangling":["true"]}"#].contains(filters) else { return .answer(500, Data()) }
            return json(["Volumes": now.stores.filter { filters.isEmpty || !used.contains($0.name) }.map(describe), "Warnings": NSNull()])
        case ("volumes", 2, ""):
            guard let store = now.stores.first(where: { $0.name == names[1] }) else { return .answer(404, Data()) }
            return json(describe(store))
        default:
            violations.append("an unexpected request: \(method) \(path)")
            return .answer(500, Data())
        }
    }

    var clock: OrbstackState.Clock { .init(boot: boot, wall: Int(now.wall), steady: Int(steady)) }
    var host: OrbstackHost {
        OrbstackHost(get: { [self] path, _ in request("GET", path) }, delete: { [self] path, _ in request("DELETE", path) },
                     wall: { [self] in now.wall }, steady: { [self] in steady }, freeSpace: { [self] in disk += 1; return 1000 + disk }, home: now.home,
                     clock: { [self] in clock }, settings: { [self] in now.settings },
                     state: { [self] in if damaged { throw OrbstackProblem.damaged("damaged") }; return saved },
                     setAside: { [self] in setAside += 1; (damaged, saved) = (false, nil) },
                     exclusive: { [self] body in
                         locked = true
                         let since = steady
                         defer { if steady - since > 25, !events.contains(where: { $0.event == .sleep }) { violations.append("the lock was held for \(steady - since) seconds") }; locked = false; let waiting = late; late = []; waiting.forEach(apply) }
                         try body()
                     },
                     save: { [self] state in
                         if dead || saveFails { throw OrbstackProblem.stop("Cannot save.") }
                         // The same bytes that the next check would read.
                         let data = try JSONEncoder().encode(state)
                         if data.count > 1_000_000 { violations.append("a report of \(data.count) bytes") }
                         saved = try JSONDecoder().decode(OrbstackState.self, from: data)
                         if !saved!.isValid { violations.append("a report that Lookout cannot read again") }
                         onSave(self)
                     })
    }

    /// One daily check, from the saved state.
    @discardableResult
    func check() -> OrbstackResult? {
        log = []; deleted = []; count = 0; history = []
        if saved != nil { saved!.due = min(saved!.due, Int(now.wall)) }
        _ = try? OrbstackRunner.daily(host)
        return saved?.results.last
    }
    func pass(_ seconds: Double) { now.wall += seconds; steady += seconds }
    var removals: Int { log.filter { $0.hasPrefix("DELETE") }.count }
    func has(_ name: String) -> Bool { now.stores.contains { $0.name == name } }
}

/// The state after a check one day ago.
private func record(_ engine: Engine, _ volumes: [OrbstackSeen]) -> OrbstackState {
    var state = OrbstackState(at: .init(boot: "b", wall: Int(engine.wall - day), steady: Int(engine.steady - day)))
    state.volumes = volumes
    return state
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
    engine.saved = record(engine, [OrbstackSeen(name: name, created: stamp(origin - 60 * hour, 0), unusedSince: Int(origin - 2 * day))])
    return engine
}

@main
struct OrbstackTests {
    nonisolated(unsafe) static var failures = 0, runs = 0
    static let seed = ProcessInfo.processInfo.environment["ORBSTACK_SEED"].flatMap { UInt64($0) } ?? UInt64.random(in: 0...UInt64.max)
    static func check(_ label: String, _ ok: Bool, _ detail: Any = "") {
        if ok { return }
        failures += 1
        print("FAIL: \(label) \(detail)")
        if failures == 20 { print("Stopped after 20 failures, seed \(seed)"); exit(1) }
    }
    static let clean = ["DELETE /containers/\(id(1))?v=false&force=false&link=false", "DELETE /containers/\(id(2))?v=false&force=false&link=false",
                 "DELETE /volumes/scratch-\(runB)?force=false"]

    /// The number of requests in one check of the plain scene.
    static let requests = { let engine = scene(); engine.check(); return engine.count }()

    static func main() {
        let parts = ["times": times, "plain": plain, "ages": ages, "protections": protections, "refusals": refusals, "answers": answers,
                     "replies": replies, "limits": limits, "volumes": volumes, "shared": shared, "names": names, "hidden": hidden, "cutoffs": cutoffs, "late": late, "orders": orders, "crashes": crashes, "generated": generated]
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
            engine.boxes[0].finished = origin - age; engine.boxes[0].started = origin - 40 * hour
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
        let other = "/var/lib/docker/volumes/scratch-\(runC)/_data"
        func keepOther(_ engine: Engine) { engine.stores.append(Store(name: "scratch-" + runC, labels: [scratch: "single-use-scratch", runLabel: runC, "local.lookout.keep": "1"])) }
        func keepFolder(_ engine: Engine) { (engine.stores[3].labels, engine.stores[3].options) = (["local.lookout.keep": "1"], ["type": "none", "o": "bind", "device": "/Users/x/Data/Proj"]) }
        func hold(_ engine: Engine, _ kind: OrbstackHold.Kind, _ id: String) { engine.settings!.keep = [OrbstackHold(kind: kind, id: id, name: "x", run: nil, since: 1)] }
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
            ("a shared process namespace", ["job", "helper"], { $0.boxes[3].pid = "container:job" }),
            ("a shared IPC namespace", ["job", "helper"], { $0.boxes[3].ipc = "container:" + id(2) }),
            ("a namespace by a name with a slash", ["job", "helper"], { $0.boxes[3].network = "container:/job" }),
            ("volumes taken from it", ["job", "helper"], { $0.boxes[3].from = ["helper"] }),
            ("volumes taken from it for reading", ["job", "helper"], { $0.boxes[3].from = ["helper:ro"] }),
            ("volumes taken from it by a name with a slash", ["job", "helper"], { $0.boxes[3].from = ["/helper:rw"] }),
            ("a hold on another container that was made without Docker", ["job", "helper"], { $0.settings!.keep = [OrbstackHold(kind: .container, id: id(2), name: "x", run: nil, since: 1)] }),
            ("a link", ["job", "helper"], { $0.boxes[2].links = ["/job:/server/db"] }),
            ("a command that still runs in it", ["job", "helper"], { $0.boxes[0].execs = ["x"] }),
            ("a start before the creation", ["job", "helper"], { $0.boxes[0].created = origin - 39 * hour }),
            ("a stop before the start", ["job", "helper"], { $0.boxes[0].started = origin - 29 * hour }),
            ("a kept volume that it uses", ["job", "helper"], { $0.stores[2].labels = ["local.lookout.keep": "1"] }),
            ("a held volume that it uses", ["job", "helper"], { $0.settings!.keep = [OrbstackHold(kind: .volume, id: "anonymous", name: "x", run: nil, since: 1)] }),
            ("a bind mount of a kept volume of another run", ["job", "helper"], { keepOther($0); $0.boxes[0].binds = [other] }),
            ("a bind mount below a kept volume, with dots in its path", ["job", "helper"], { keepOther($0); $0.boxes[1].binds = ["/var/lib/docker/tmp/../volumes/./scratch-\(runC)/_data/logs"] }),
            ("a bind mount above a kept volume", ["job", "helper", "volume"], { keepOther($0); $0.boxes[0].binds = ["/var/lib/docker/volumes"] }),
            ("another volume that points to a kept volume", ["job", "helper"], { keepOther($0); $0.stores[3].options = ["type": "none", "o": "bind", "device": other]; $0.boxes[0].volumes = ["detached-database"] }),
            ("a bind mount of the folder of a kept volume", ["job", "helper"], { $0.stores[3].options = ["type": "none", "o": "bind", "device": "/data/x"]; $0.stores[3].labels = ["local.lookout.keep": "1"]
                $0.boxes[0].binds = ["/data/x/logs"] }),
            ("a volume to which a kept volume points", ["job", "helper"], { $0.stores[3].options = ["type": "none", "o": "bind", "device": $0.stores[2].path]; $0.stores[3].labels = ["local.lookout.keep": "1"] }),
            ("a bind mount of a held volume", ["job", "helper"], { hold($0, .volume, "database"); $0.boxes[0].binds = ["/var/lib/docker/volumes/database/_data"] }),
            ("a bind mount of a held volume under its Mac path", ["job", "helper"], { hold($0, .volume, "database"); $0.boxes[0].binds = ["/Users/x/OrbStack/docker/volumes/database/logs"] }),
            ("another volume that points to a held volume", ["job", "helper"], { hold($0, .volume, "database"); $0.stores[3].options = ["device": "/var/lib/docker/volumes/database/_data"]; $0.boxes[1].volumes = ["detached-database"] }),
            ("a bind mount of a volume of a held run", ["job", "helper"], { hold($0, .run, runC); $0.stores.append(Store(name: "scratch-" + runC, labels: [runLabel: runC])); $0.boxes[0].binds = [other] }),
            ("a bind mount of a volume with an unknown label", ["job", "helper"], { $0.stores[3].labels = ["local.lookout.typo": "1"]; $0.boxes[0].binds = ["/var/lib/docker/volumes/detached-database/_data"] }),
            ("a held volume below a bind mount of the Mac volume folder", ["job", "helper", "volume"], { hold($0, .volume, "database"); $0.boxes[0].binds = ["/Users/x/OrbStack/docker/volumes"] }),
            ("a held volume below a bind mount of the Mac Docker folder", ["job", "helper", "volume"], { hold($0, .volume, "database"); $0.boxes[1].binds = ["/Users/x/OrbStack/tmp/../docker/./"] }),
            ("a kept volume below a bind mount of the Mac OrbStack folder", ["job", "helper", "volume"], { keepOther($0); $0.boxes[0].binds = ["/Users/x/OrbStack"] }),
            ("a held volume below another volume that points to the Mac folder", ["job", "helper", "volume"], { hold($0, .volume, "database"); $0.stores[3].options = ["type": "none", "o": "rbind", "device": "/Users/x/OrbStack/docker"]
                $0.boxes[0].volumes = ["detached-database"] }),
            ("a held volume below a bind mount of the home folder", ["job", "helper", "volume"], { hold($0, .volume, "database"); $0.boxes[0].binds = ["/Users/x"] }),
            ("a held volume below a bind mount of all home folders", ["job", "helper", "volume"], { hold($0, .volume, "database"); $0.boxes[1].binds = ["/Users/y/../../users/"] }),
            ("a held volume below a bind mount of the home folder through Linux", ["job", "helper", "volume"], { hold($0, .volume, "database"); $0.boxes[0].binds = ["/mnt/mac/Users/x/."] }),
            ("a held volume below another volume that points to the home folder", ["job", "helper", "volume"], { hold($0, .volume, "database"); $0.stores[3].options = ["type": "none", "o": "rbind", "device": "/Users/x"]
                $0.boxes[0].volumes = ["detached-database"] }),
            ("nothing, if a path only looks like the home folder", [], { hold($0, .volume, "database"); $0.stores[3].options = ["device": "/Users/y"]
                $0.boxes[0].binds = ["/Users/y", "/Users/y/OrbStack", "/Users/y/OrbStack/docker/volumes", "/mnt/mac/Users/y", "/mnt/machine/Users/x", "/Users/x/work", "/Users/xy", "/Users/x-\(runC)", "/backup/Users/x", "/home/x"] }),
            ("a held volume by its Mac path in another case", ["job", "helper"], { hold($0, .volume, "database"); $0.boxes[0].binds = ["/users/x/orbstack/Docker/volumes/database/logs"] }),
            ("a held volume by its path on the Mac data volume", ["job", "helper"], { hold($0, .volume, "database"); $0.boxes[1].binds = ["/System/Volumes/Data/Users/x/OrbStack/docker/volumes/database"] }),
            ("a held volume below a bind mount of the Mac data volume", ["job", "helper", "volume"], { hold($0, .volume, "database"); $0.boxes[1].binds = ["/system/volumes/data"] }),
            ("the Mac folder of a kept volume in another case", ["job", "helper"], { keepFolder($0); $0.boxes[0].binds = ["/Users/x/data/proj"] }),
            ("the Mac folder of a kept volume through Linux", ["job", "helper"], { keepFolder($0); $0.boxes[0].binds = ["/mnt/mac/Users/x/Data/Proj/logs"] }),
            ("a folder above the Mac folder of a kept volume", ["job", "helper"], { keepFolder($0); $0.boxes[1].binds = ["/mnt/mac/System/Volumes/Data/users/x/DATA"] }),
            ("another volume with the Mac folder of a kept volume", ["job", "helper"], { keepFolder($0); $0.stores.append(Store(name: "other", options: ["device": "/System/Volumes/Data/Users/x/data/Proj"])); $0.boxes[0].volumes = ["other"] }),
            ("a volume to which a kept volume points by its Mac path", ["job", "helper"], { keepFolder($0); $0.stores[3].options = ["device": "/users/x/OrbStack/docker/volumes/anonymous/logs"] }),
            ("nothing, if a path only looks like the folder of a kept volume", [], { keepFolder($0); $0.boxes[0].binds = ["/Users/x/Data/Proj2", "/Users/y/Data/Proj", "/Data/Proj", "/mnt/Users/x/Data/Proj"] }),
            ("nothing, if a path only looks like the folder of a held volume", [], { hold($0, .volume, "database")
                $0.boxes[0].binds = ["/Users/x/src/OrbStack/docker/volumes/database", "/Users/y/OrbStack/docker/volumes/database", "/VAR/lib/docker/volumes/database", "/var/lib/docker/volumes/Database/_data", "/srv/volumes/database"] }),
            ("nothing, if an unrelated folder has the name of the volume", [], { $0.boxes[3].binds = ["/tmp/scratch-\(runB)/app", "/Users/x/src/OrbStack/docker/volumes/scratch-\(runB)"] }),
            ("a container without a name of its own", ["(name not shown)", "helper"], { $0.boxes[0].name = "(name not shown)" }),
            ("another volume that points to the Mac volume folder", ["volume"], { $0.stores[3].options = ["type": "none", "o": "bind", "device": "/Users/x/OrbStack/docker/volumes/"] }),
            ("a bind mount of the Mac folder by a container without labels", ["volume"], { $0.boxes[3].binds = ["/Users/x/OrbStack"] }),
            ("nothing, if a path only looks like the Mac folder", [], { hold($0, .volume, "database"); $0.stores[3].options = ["device": "/Users/x/src/OrbStack"]
                $0.boxes[0].binds = ["/Users/x/src/OrbStack", "/tmp/work-\(runC)/OrbStack/docker/volumes", "/Users/x/OrbStack-\(runC)/docker", "/Users/x/OrbStack/config", "/Users/x/OrbStack/docker/containers", "/Users/x/docker/volumes"] }),
            ("nothing, if a path only looks like a held volume", [], { hold($0, .volume, "database"); $0.boxes[0].binds = ["/Users/x/database", "/var/lib/docker/volumes/database2/_data"] }),
            ("a debug volume of its run", ["job", "helper"], { $0.stores.append(Store(name: "x", labels: [runLabel: runA.lowercased(), "local.lookout.debug": "0"])) }),
            ("a kept volume with its run only in the name", ["job", "helper"], { $0.apply(.keepBeside) }),
            ("a held volume of its run", ["job", "helper"], { $0.stores.append(Store(name: "x", labels: [runLabel: runA]))
                $0.settings!.keep = [OrbstackHold(kind: .volume, id: "x", name: "x", run: nil, since: 1)] }),
            ("an unknown label on a volume of its run", ["job", "helper"], { $0.stores.append(Store(name: "x", labels: [runLabel: runA, "local.lookout.typo": "1"])) }),
            ("a kept volume beside a scratch volume", ["volume"], { $0.stores.append(Store(name: "x", labels: [runLabel: runB, "local.lookout.keep": "1"])) }),
            ("a stopped container with a bind mount of the files", ["volume"], { $0.apply(.bind) }),
            ("a bind mount with dots in its path", ["volume"], { $0.boxes[3].binds = ["/var/lib/docker/tmp/.././volumes/"] }),
            ("another volume that points to the files", ["volume"], { $0.stores[3].options = ["type": "none", "o": "bind", "device": "/var/lib/docker/tmp/../volumes/scratch-\(runB)/_data"] }),
            ("another volume that points to a folder above", ["volume"], { $0.stores[3].options = ["type": "none", "o": "rbind", "device": "/var/lib"] }),
            ("a bind mount of the files under another path", ["volume"], { $0.boxes[3].binds = ["/Users/x/OrbStack/docker/volumes/scratch-\(runB)"] }),
            ("a volume from before a lost record", ["volume"], { $0.saved!.trustedFrom = Int(origin - 59 * hour) }),
            ("an observation from before the volume existed", ["volume"], { $0.stores[0].created = origin - 30 * hour
                $0.saved!.volumes[0].created = stamp(origin - 30 * hour, 0) }),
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
        deviceFolders()
    }

    /// A kept volume names a folder in its `device` option, and a job mounts a path. The answers are written by hand.
    static func deviceFolders() {
        let tree = "/var/lib/docker/volumes", view = "/Users/x/OrbStack/docker/volumes"
        let twice = ["/mnt/mac/mnt/mac", "/System/Volumes/Data/mnt/mac", "/System/Volumes/Data/System/Volumes/Data"]
        let cases: [(device: String, same: [String], other: [String])] = [
            (tree + "/Files/_data",
             [tree + "/Files/_data", tree + "/Files/_data/logs", tree + "/Files", view + "/Files", view + "/Files/logs", "/users/x/orbstack/docker/volumes/files",
              "/mnt/mac" + view + "/Files", "/System/Volumes/Data" + view + "/FILES/logs", "/mnt/mac/system/volumes/data" + view + "/Files"],
             [tree + "/files/_data", tree + "/FILES", "/VAR/lib/docker/volumes/Files/_data", tree + "/Files/_DATA", tree + "/Files2/_data", tree + "/Files/_data2", "/mnt/mac" + tree + "/Files/_data",
              view + "/Files2", view + "/File", "/Users/y/OrbStack/docker/volumes/Files", "/Users/x/src/OrbStack/docker/volumes/Files", "/Users/x/OrbStack/docker/volumes2/Files"]),
            // The Mac leaves out only the first `_data`.
            (tree + "/Files/_data/a/_data/b", [view + "/Files/a/_data/b/c", view + "/files/A", view + "/Files"], [view + "/Files/a/b", view + "/Files/_data/a", view + "/Files/a2"]),
            (tree + "/Files", [view + "/files/logs", tree + "/Files/_data/logs"], [tree + "/files/_data", view + "/Files2"]),
            (tree, [tree + "/Other/_data", view + "/other/logs"], ["/VAR/lib/docker/volumes", "/var/lib/docker/volumes2", "/Users/x/OrbStack/docker/containers"]),
            ("/var/lib", [tree + "/Other/_data", view + "/other/logs", "/var/lib/x"], ["/var/lib2", "/Users/x/OrbStack/config"]),
            ("/", [tree + "/Other/_data", view + "/other", "/data"], []),
            // A Mac path can mean a volume with other letters.
            (view + "/Files", [tree + "/Files/_data", tree + "/files/_data/logs", "/users/x/orbstack/docker/volumes/files"],
             [tree + "/Files2/_data", view + "/Files2", tree + "/Files/other"] + twice.map { $0 + view + "/Files" }),  // The Mac does not show what is beside `_data`.
            (tree + "/Files/other", [tree + "/Files/other/logs", tree + "/Files"], [view + "/Files", view + "/Files/other", tree + "/Files/_data"]),
            ("/Users/x/OrbStack", [tree + "/Other/_data", view + "/other"], ["/Users/x/OrbStack2"]),
            ("/VAR/lib/docker/volumes/Files", ["/Var/lib/docker/volumes/files/logs"], [tree + "/Files", tree + "/Files/_data", view + "/Files"]),
            ("/Users/x/Data", ["/users/x/data/logs", "/mnt/mac/Users/x/DATA", "/mnt/mac/System/Volumes/Data/Users/x/Data", "/mnt", "/mnt/mac", "/System/Volumes", "/mnt/mac/System"],
             ["/Users/x/Data2", "/Users/y/Data", "/Data", "/mnt/mac/mnt", "/System/Volumes/Data/System"] + twice.map { $0 + "/Users/x/Data" }),
            // Each front counts once, and `/mnt/mac` comes first. Any other order names another folder.
            (twice[0] + "/Users/x/Data", [twice[0] + "/users/x/data/logs", "/System/Volumes/Data/mnt/mac/Users/x/Data", "/mnt"], ["/Users/x/Data", "/mnt/mac/Users/x/Data"]),
            (twice[1] + "/Users/x/Data", [twice[1] + "/users/x/data/logs", twice[0] + "/Users/x/Data"], ["/Users/x/Data", "/System/Volumes/Data/Users/x/Data"]),
            (twice[2] + "/Users/x/Data", [twice[2] + "/users/x/data/logs", "/System"], ["/Users/x/Data", "/System/Volumes/Data/Users/x/Data"]),
        ]
        for (device, same, other) in cases {
            for (path, stays) in same.map({ ($0, true) }) + other.map({ ($0, false) }) {
                let engine = scene()
                (engine.stores[3].labels, engine.stores[3].options) = (["local.lookout.keep": "1"], ["type": "none", "o": "bind", "device": device])
                engine.boxes = [engine.boxes[0]]; engine.boxes[0].binds = [path]  // The volume of the helper is below some of these folders.
                check("device: the test rules for \(path) and a kept volume in \(device)", engine.now.shows(path, engine.stores[3]) == stays && engine.now.mayGo(engine.boxes[0]) == !stays, "want stays \(stays)")
                engine.check()
                check("device: a job with \(path) and a kept volume in \(device)", engine.boxes.contains { $0.name == "job" } == stays && engine.violations.isEmpty, "want stays \(stays) \(engine.violations)")
            }
        }
    }

    static func refusals() {
        // Whole checks that must not remove anything.
        let refusals: [(String, OrbstackResult.Outcome, (Engine) -> Void)] = [
            ("another engine name", .unavailable, { $0.engineName = "docker-desktop" }), ("another system", .unavailable, { $0.system = "Ubuntu" }),
            ("an engine without an ID", .unavailable, { $0.identity = "x" }), ("an engine that the user did not choose", .unavailable, { $0.apply(.replaceEngine) }),
            ("a swarm", .unavailable, { $0.swarm = "active" }), ("an engine clock that is behind", .unavailable, { $0.skew = -90 }),
            ("an engine clock that is ahead", .unavailable, { $0.skew = 90 }), ("no connection", .unavailable, { $0.trouble = { _, _, _ in .unsent("x") } }),
        ]
        // A job uses a held volume by its path. Without the right data folder, Lookout cannot see that.
        let roots: [(String?, OrbstackResult.Outcome)] = [(nil, .unavailable), ("", .unavailable), ("var/lib/docker", .unavailable), ("./var/lib/docker", .unavailable), ("/", .unavailable), ("/var/lib/docker/", .unavailable),
                                                          ("//var/lib/docker", .unavailable), ("/var/lib/../lib/docker", .unavailable), ("/srv/docker", .partial), ("/VAR/lib/docker", .partial)]
        let badRoots = roots.map { root, outcome in
            ("the data folder \(root ?? "missing")", outcome, { (engine: Engine) in
                engine.root = root; engine.boxes[0].binds = ["/var/lib/docker/volumes/database/_data"]
                engine.settings!.keep = [OrbstackHold(kind: .volume, id: "database", name: "database", run: nil, since: 1)]
            })
        }
        for (label, outcome, change) in refusals + badRoots {
            let engine = scene()
            change(engine)
            let result = engine.check()
            check("refuse: \(label)", engine.removals == 0 && result?.outcome == outcome && result?.problems.isEmpty == false, result as Any)
            let wait = Double(engine.saved!.due) - engine.wall
            check("refuse: \(label) does not cause a retry storm", outcome == .unavailable ? wait > 3000 : wait > day - 60, wait)
        }
        do {
            let engine = scene(); engine.settings!.enabled = false
            engine.check()
            check("refuse: a setting that is off sends no request", engine.log.isEmpty && engine.saved!.results.isEmpty)
        }
        do {
            let engine = scene(); engine.saveFails = true
            engine.check()
            check("refuse: a report that cannot be saved stops the check before it contacts the engine", engine.log.isEmpty)
        }
    }

    /// Changes the JSON of one kind of answer.
    fileprivate static func edit(_ engine: Engine, _ place: String, _ change: @escaping (inout Any) -> Void) {
        var inner = false
        engine.trouble = { engine, method, path in
            guard !inner, method == "GET", path == place else { return nil }
            inner = true
            defer { inner = false }
            let other = Engine(); other.now = engine.now
            guard case .answer(let code, let data) = other.request(method, path), var value = try? JSONSerialization.jsonObject(with: data) else { return nil }
            change(&value)
            return .answer(code, try! JSONSerialization.data(withJSONObject: value))
        }
    }
    static let dangling = "/volumes?filters=%7B%22dangling%22%3A%5B%22true%22%5D%7D"

    static func answers() {
        // Damaged, partial, late and refused answers. `gone`: what can still go without this answer.
        let bad: [OrbstackReply] = [.answer(500, Data()), .answer(404, Data()), .answer(200, Data()), .answer(200, Data("[]".utf8)), .answer(200, Data("{".utf8)), .answer(200, Data("{}".utf8)),
                                    .answer(200, Data("null".utf8)), .answer(200, Data(#"[{"Id":"x"}]"#.utf8)), .lost("late"), .answer(301, Data())]
        let volume = ["scratch-" + runB]
        for (place, gone) in [("/info", []), ("/containers/json", []), ("/volumes", []), (dangling, []), ("/containers/\(id(1))/json", volume), ("/containers/\(id(2))/json", volume),
                              ("/containers/\(id(3))/json", volume), ("/images/", volume), ("/system/df", [id(1), id(2)] + volume)] as [(String, [String])] {
            for reply in bad {
                let engine = scene()
                engine.trouble = { _, method, path in
                    guard method == "GET", place == "/volumes" ? path == place : path.hasPrefix(place), !path.hasSuffix("size=1") else { return nil }
                    return reply
                }
                let result = engine.check()
                check("answer: \(place) \(reply) removes nothing that needs it", engine.deleted == gone && engine.violations.isEmpty, engine.deleted)
                // Docker can remove an image of a container. The container then stays, and nothing went wrong.
                let quiet = { if case .answer(404, _) = reply { place == "/images/" } else { false } }()
                check("answer: \(place) \(reply) is reported", quiet || result?.outcome != .complete && result?.problems.isEmpty == false, result as Any)
            }
        }
        // A 404 about a container that Docker still lists proves nothing, so what that container needs stays.
        func hide(_ engine: Engine, _ box: String, from first: Int, times: Int) {
            var turn = 0
            engine.trouble = { _, method, path in
                guard method == "GET", path == "/containers/\(box)/json" else { return nil }
                turn += 1
                return (first..<first + times).contains(turn) ? .answer(404, Data()) : nil
            }
        }
        for state in ["created", "exited", "running"] {
            for (first, times) in [(1, 1), (1, 2), (1, 99), (2, 1), (2, 99)] {
                let engine = scene(), label = "a \(state) container that needs another, 404 from \(first) for \(times)"
                engine.boxes.append(Box(id: id(5), name: "dependent", labels: [:], state: state, pid: "container:" + id(1)))
                hide(engine, id(5), from: first, times: times)
                let result = engine.check(), known = times < 99 || first > 1
                check("answer: \(label)", engine.deleted == volume && engine.violations.isEmpty, engine.deleted)
                check("answer: \(label) is reported", known ? result?.outcome == .complete && result?.counts["container-referenced"] == 2
                    : result?.outcome == .partial && result?.problems.isEmpty == false && result?.counts["container-unchecked"] == 2, result as Any)
                engine.trouble = { _, _, _ in nil }; engine.boxes.removeAll { $0.id == id(5) }
                engine.pass(day + 60); engine.check()
                check("answer: \(label) is gone a day later", engine.deleted == [id(1), id(2)] && engine.violations.isEmpty, engine.deleted)
            }
        }
        for at in 1...requests {
            // It appears during the check, and Docker never gives its details.
            let engine = scene(); engine.events = [(at, .join)]; hide(engine, id(93), from: 1, times: 99)
            engine.check()
            check("answer: a container that joins at request \(at) without details", engine.violations.isEmpty, engine.violations)
        }
        for box in [id(2), id(3), id(4)] {
            // It really ends between the list and its details. The next list shows that.
            let engine = scene()
            engine.trouble = { engine, _, path in
                guard path == "/containers/\(box)/json", engine.boxes.contains(where: { $0.id == box }) else { return nil }
                engine.boxes.removeAll { $0.id == box }
                return .answer(404, Data())
            }
            let result = engine.check()
            check("answer: \(box.suffix(1)) ends during a reading", engine.deleted == [id(1), id(2)].filter { $0 != box } + volume && result?.outcome == .complete && engine.violations.isEmpty, result as Any)
        }
        // Lists that are valid JSON but not complete, or not possible.
        typealias List = [[String: Any]]
        let containers: [(String, (inout List) -> Void)] = [
            ("a missing row", { $0.removeLast() }), ("a row without mounts", { $0[3]["Mounts"] = NSNull() }), ("a row twice", { $0[3] = $0[2] }), ("a row with a short ID", { $0[3]["Id"] = "abc" }),
            ("a volume mount without a name", { $0[3]["Mounts"] = [["Type": "volume"]] }), ("a volume mount with the words for a bad name", { $0[3]["Mounts"] = [["Type": "volume", "Name": "(name not shown)"]] }),
            ("a volume mount with an empty name", { $0[3]["Mounts"] = [["Type": "volume", "Name": ""]] }),
            ("a bind mount without a source", { $0[3]["Mounts"] = [["Type": "bind", "Source": ""]] }), ("an unknown kind of mount", { $0[3]["Mounts"] = [["Type": "new"]] }),
        ]
        for (label, change) in containers {
            let engine = scene()
            edit(engine, "/containers/json?all=1") { value in var list = value as! List; change(&list); value = list }
            let result = engine.check()
            check("answer: \(label) makes the list incomplete", engine.removals == 0 && result?.outcome == .partial, result as Any)
        }
        let volumes: [(String, String, (inout [String: Any]) -> Void)] = [
            ("a missing volume that a container uses", "/volumes", { $0["Volumes"] = ($0["Volumes"] as! List).filter { $0["Name"] as? String != "database" } }),
            ("a missing kept volume", "/volumes", { $0["Volumes"] = ($0["Volumes"] as! List).filter { $0["Name"] as? String != "debug-" + runA } }),
            ("a warning", "/volumes", { $0["Warnings"] = ["a driver did not answer"] }), ("a warning about unused volumes", dangling, { $0["Warnings"] = ["x"] }),
            ("no list", "/volumes", { $0["Volumes"] = nil }), ("an empty list", "/volumes", { $0["Volumes"] = [] as List }), ("a volume twice", "/volumes", { $0["Volumes"] = ($0["Volumes"] as! List) + ($0["Volumes"] as! List) }),
        ]
        for (label, place, change) in volumes {
            let engine = scene(); engine.apply(.keepBeside)
            edit(engine, place) { value in var answer = value as! [String: Any]; change(&answer); value = answer }
            let result = engine.check()
            check("answer: \(label) removes nothing", engine.removals == 0 && result?.outcome == .partial, result as Any)
        }
        for (label, key, value) in [("the details of another container", "Id", id(7)), ("another image", "Image", digest(2)), ("another creation time", "Created", stamp(origin - 51 * hour, 0))] {
            let engine = scene()
            edit(engine, "/containers/\(id(1))/json") { answer in var detail = answer as! [String: Any]; detail[key] = value; answer = detail }
            engine.check()
            check("answer: \(label) protects the run", engine.deleted == volume, engine.deleted)
        }
        do {
            // The count is right only on average.
            let engine = scene(); var turn = 0
            edit(engine, "/info") { value in var info = value as! [String: Any]; turn += 1; info["Containers"] = turn % 2 == 1 ? 3 : 5; value = info }
            engine.check()
            check("answer: a count that changes proves nothing", engine.removals == 0)
        }
        do {
            // A short-lived container is normal, so one reading that does not fit is made again.
            let engine = scene(); var first = true
            edit(engine, "/info") { value in var info = value as! [String: Any]; if first { info["Containers"] = 9 }; first = false; value = info }
            check("answer: one reading that does not fit is made again", engine.check()?.outcome == .complete && engine.deleted.count == 3)
        }
    }

    static func replies() {
        // Replies to a removal. Never a second request for the same item, and never a false claim.
        for (label, reply, works, status, more) in [
            ("a conflict", OrbstackReply.answer(409, Data()), false, OrbstackAction.Status.kept, true), ("an item that is gone", .answer(404, Data()), true, .gone, true),
            ("an error that did nothing", .answer(500, Data()), false, .failed, false), ("an error after the work", .answer(500, Data()), true, .gone, false),
            ("a lost reply after the work", .lost("late"), true, .gone, false), ("a lost reply without the work", .lost("late"), false, .unknown, false),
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

    static func late() {
        // After a lost reply, only a full answer about this item tells what happened.
        for target in [id(1), "scratch-" + runB] {
            for body in ["", "{", "{}", "[]", "null", #"{"CreatedAt":123}"#, #"{"CreatedAt":"2027-01-01T00:00:00Z"}"#, #"{"Name":"other","CreatedAt":"2027-01-01T00:00:00Z"}"#,
                         #"{"Name":"scratch-\#(runB)","CreatedAt":"soon"}"#, #"{"Id":"\#(id(2))"}"#, #"{"Id":"\#(id(1))"}"#] {
                let engine = scene(); if target != id(1) { engine.boxes.removeFirst(2) }
                engine.trouble = { engine, method, path in
                    guard engine.removals > 0, path.contains(target) else { return nil }
                    return method == "DELETE" ? .lost("late") : .answer(200, Data(body.utf8))
                }
                let result = engine.check()
                check("late: \(body) says nothing about \(target)", result?.actions.map(\.status) == [.unknown] && result?.outcome == .partial, result as Any)
            }
        }
        for (label, state, later) in [("a stopped container", "exited", OrbstackAction.Status.failed), ("a container that Docker still removes", "removing", .unknown), ("a dead container", "dead", .unknown)] {
            let engine = scene(), before = engine.boxes[0]
            engine.trouble = { engine, method, path in
                guard method == "DELETE" else { return nil }
                engine.boxes.insert(before, at: 0); engine.boxes[0].state = state
                return .lost("late")
            }
            check("late: \(label) proves nothing right after a lost reply", engine.check()?.actions.map(\.status) == [.unknown])
            engine.trouble = { _, _, _ in nil }; engine.pass(day + 60); engine.apply(.keepRun); engine.check()
            check("late: \(label) a day later", engine.saved!.results.dropLast().last?.actions.map(\.status) == [later], engine.saved!.results)
        }
        for step in [-25 * hour, 25 * hour] {
            // The clock of the Mac moves during any request, and is right again five minutes later.
            for at in 1...requests {
                let engine = scene(); engine.saved!.volumes = []
                engine.trouble = { engine, _, _ in if engine.count == at { engine.wall += step }; return nil }
                engine.check(); engine.trouble = { _, _, _ in nil }
                engine.pass(300); engine.wall -= step; engine.check()
                engine.pass(300); engine.check()
                check("late: a clock that moves \(step) seconds at request \(at) makes no volume old", engine.has("scratch-" + runB) && engine.violations.isEmpty, engine.violations)
            }
        }
        do {
            // The clock is ten days behind the moment of `enable`. A scan runs every five minutes.
            let engine = scene(), open = OrbstackAction(kind: .container, id: id(77), name: "x", created: "", bytes: nil, status: .unknown, detail: "")
            engine.settings!.since = Int(origin - hour); engine.saved!.clock = .init(boot: "b", wall: Int(origin - hour), steady: Int(engine.steady - hour)); engine.saved!.due = Int(origin)
            engine.saved!.trustedFrom = Int(origin - 2 * hour)
            engine.saved!.results = [OrbstackResult(started: 1, engine: engineID, outcome: .partial, actions: [open])]
            func scan() { engine.pass(300); engine.count = 0; _ = try? OrbstackRunner.daily(engine.host) }
            engine.wall -= 10 * day; engine.log = []
            for _ in 0..<20 { scan() }
            check("late: a clock that moved back is reported once", engine.saved!.results.map(\.outcome) == [.partial, .skipped] && engine.log.isEmpty, engine.saved!.results.count)
            check("late: a clock that moved back ends no protection", engine.saved!.trustedFrom >= Int(origin - 2 * hour), engine.saved!.trustedFrom)
            engine.pass(day); scan(); scan()
            check("late: the next check follows a day later", engine.saved!.results.count == 3 && engine.saved!.results[0].actions[0].status == .gone && engine.saved!.results[2].outcome == .complete, engine.saved!.results)
            engine.wall += 10 * day
            for _ in 0..<20 { scan() }
            check("late: the right clock is reported once too", engine.saved!.results.map(\.outcome) == [.partial, .skipped, .complete, .skipped] && engine.violations.isEmpty, engine.saved!.results.count)
        }
        do {
            // A saved request is a part of a request path, and saved numbers are used in sums.
            let good = OrbstackAction(kind: .container, id: id(1), name: "x", created: "", bytes: nil, status: .unknown, detail: "")
            func state(_ action: OrbstackAction, steady: Int = 5, counts: [String: Int] = [:]) -> OrbstackState {
                var state = OrbstackState(at: .init(boot: "b", wall: Int(origin), steady: steady))
                state.results = [OrbstackResult(started: 1, engine: engineID, outcome: .partial, counts: counts, actions: [action])]
                return state
            }
            check("late: a good record is valid", state(good).isValid && state(OrbstackAction(kind: .volume, id: "a", name: "x", created: "", bytes: .max, status: .gone, detail: "")).isValid)
            for (kind, bad) in [(.container, "../volumes/x"), (.container, "job"), (.container, id(1) + "?force=true"), (.volume, "x/../../containers"), (.volume, ""), (.volume, "x?force=true"), (.run, runA)] as [(OrbstackHold.Kind, String)] {
                check("late: a saved request for \(kind) '\(bad)' is refused", !state(OrbstackAction(kind: kind, id: bad, name: "x", created: "", bytes: nil, status: .unknown, detail: "")).isValid)
            }
            for bad in ["(name not shown)", "", "a b", "../x", "-x", "é", String(repeating: "n", count: 256)] {
                check("late: '\(bad.prefix(20))' is no name", !orbstackIsName(bad) && orbstackName(bad) == "(name not shown)"
                    && !OrbstackHold(kind: .volume, id: bad, name: "x", run: nil, since: 1).isValid && !OrbstackHold(kind: .container, id: id(1), name: bad, run: nil, since: 1).isValid
                    && !OrbstackSeen(name: bad).isValid && !state(OrbstackAction(kind: .volume, id: bad, name: "x", created: "", bytes: nil, status: .unknown, detail: "")).isValid
                    && !state(OrbstackAction(kind: .container, id: id(1), name: bad, created: "", bytes: nil, status: .unknown, detail: "")).isValid
                    && !OrbstackRow.Mount(Type: "volume", Name: bad, Source: nil).isClear)
            }
            check("late: a normal name is valid", orbstackIsName("scratch-" + runB) && OrbstackHold(kind: .volume, id: "a.b_c-1", name: "a.b_c-1", run: runA, since: 1).isValid && OrbstackSeen(name: "a").isValid)
            for steady in [Int.min, -1, Int.max] { check("late: a steady time of \(steady) is refused", !state(good, steady: steady).isValid) }
            for count in [Int.min, -1, Int.max] { check("late: a count of \(count) is refused", !state(good, counts: ["container-active": count]).isValid) }
            check("late: a sum of sizes has a limit", orbstackSum([.max, 5, .max]) == .max && orbstackSum([1, -7, 2]) == 3 && orbstackSum([]) == 0)
        }
        do {
            let engine = scene(); engine.boxes.removeFirst(2)
            engine.trouble = { engine, method, path in
                guard method == "DELETE" else { return nil }
                engine.stores.append(Store(name: "scratch-" + runB, labels: [scratch: "single-use-scratch", runLabel: runB], created: origin))
                return .lost("late")
            }
            check("late: a full answer about a newer volume shows that the old one is gone", engine.check()?.actions.map(\.status) == [.gone])
        }
        // The Mac sleeps, or its clock moves, while Lookout saves the intention.
        for (label, change) in [("a sleep", { $0.pass(60) }), ("a changed clock", { $0.wall += 3600 }), ("a clock that moved back", { $0.wall -= 3600 })] as [(String, (Engine) -> Void)] {
            let engine = scene()
            engine.onSave = { engine in if engine.saved!.results.last!.actions.contains(where: { $0.status == .requested }) { change(engine) } }
            let result = engine.check()
            check("late: \(label) during the save stops the request", engine.removals == 0 && result?.actions.map(\.status) == [.kept] && result?.outcome == .partial, result as Any)
        }
        // Unconfirmed requests of earlier checks.
        for (label, other, looks) in [("this engine", false, 5), ("another engine", true, 0)] {
            let engine = scene(); engine.boxes = []; engine.stores = []
            engine.saved!.results = (0..<12).map { n in
                OrbstackResult(started: 1, engine: other ? "7d5f3c1e-0000-4000-8000-000000000002" : engineID, outcome: .partial, actions: [
                    OrbstackAction(kind: .container, id: id(100 + n), name: "x", created: "", bytes: nil, status: .unknown, detail: "")])
            }
            engine.check()
            let gone = engine.saved!.results.flatMap(\.actions).filter { $0.status == .gone }.count
            check("late: earlier requests to \(label) are looked up within a limit", engine.log.filter { $0.contains("/containers/0") }.count == looks && gone == looks, gone)
        }
    }

    static func limits() {
        do {
            let engine = scene(); engine.stores = []
            engine.boxes = (1...60).map { Box(id: id($0), name: "job\($0)", labels: [mark: "disposable-test", runLabel: UUID().uuidString]) }
            let result = engine.check()
            check("limit: one check removes 50 items", engine.removals == 50 && engine.boxes.count == 10 && result?.outcome == .complete && result?.counts == ["container-eligible": 50, "container-next-check": 10], result as Any)
            check("limit: the report names 20 items that stay", result?.stayed.count == 10 && result?.stayed.first?.code == "next-check")
            engine.pass(day + 60); engine.check()
            check("limit: the next check removes the rest", engine.boxes.isEmpty && engine.violations.isEmpty, engine.violations)
        }
        do {
            let engine = scene()
            engine.trouble = { engine, _, _ in engine.steady += 4; engine.wall += 4; return nil }
            engine.check()
            check("limit: a slow engine ends the check in time", engine.steady - 1000 < 60 && engine.removals == 0 && engine.violations.isEmpty, engine.violations)
        }
        for start in 1...requests {
            // The engine becomes slow at some request.
            let engine = scene()
            engine.trouble = { engine, _, _ in if engine.count >= start { engine.pass(3.3) }; return nil }
            engine.check()
            check("limit: an engine that is slow from request \(start) does not hold the lock", engine.violations.isEmpty, engine.violations)
        }
        do {
            // The largest possible record: long names everywhere, and evidence that must stay.
            let engine = scene(); engine.stores = []; engine.boxes = []
            let long = String(repeating: "n", count: 200)
            engine.stores = (0..<499).map { Store(name: "\(long)\($0)-" + runC, labels: [scratch: "other", runLabel: runC]) }
            engine.saved!.volumes = engine.stores.map { OrbstackSeen(name: $0.name, run: runC, created: stamp($0.created, 0), shared: true) }
            engine.saved!.results = (0..<14).map { n in
                OrbstackResult(started: n, engine: engineID, outcome: .complete, actions: (0..<50).map { m in
                    OrbstackAction(kind: .container, id: id(m), name: long + long.prefix(50), created: long, bytes: 1, status: .kept, detail: String(repeating: "d", count: 900)) })
            }
            engine.boxes = [Box(id: id(1), name: "job")]
            let result = engine.check()
            check("limit: a full record drops old results only", engine.violations.isEmpty && result?.actions.count == 1 && engine.saved!.volumes.count == 499 && (1..<14).contains(engine.saved!.results.count),
                  "\(engine.saved!.results.count) \(engine.violations)")
        }
        do {
            let engine = scene(); engine.boxes += (100..<700).map { Box(id: id($0), name: "c\($0)", labels: [:]) }
            let result = engine.check()
            check("limit: too many containers to check protect the marked ones", engine.deleted == ["scratch-" + runB] && result?.counts["container-unchecked"] == 2, result as Any)
        }
        for (count, limited) in [(300, false), (301, false), (498, false), (520, true)] {
            let engine = scene(); engine.stores = []
            engine.boxes = (1...count).map { Box(id: id($0), name: "job\($0)", labels: [mark: "disposable-test", runLabel: UUID().uuidString]) }
            let result = engine.check()
            check("limit: \(count) marked containers", result?.problems.isEmpty == !limited && engine.removals == (limited ? 0 : 50) && engine.violations.isEmpty, result?.problems as Any)
        }
        do {
            let engine = scene(); engine.boxes[0].labels = [:]; engine.boxes[1].labels = [:]
            engine.check()
            check("limit: without a marked container, no container is inspected", !engine.log.contains { $0.hasPrefix("GET /containers/0") }, engine.log)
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
    }

    static func shared() {
        // Once a stranger used a volume, it stays for good, whatever happens to the record, the setting or the clock.
        let name = "scratch-" + runB
        func reenable(_ engine: Engine, other: Bool = false) {
            engine.saved = OrbstackState(after: (try? OrbstackTrust(engine.host))?.state, lost: other, at: engine.clock)
            engine.settings!.enabled = true
        }
        func crowd(_ engine: Engine) {
            let more = (0..<620).map { n in Store(name: String(format: "a%03d-", n) + runC, labels: [scratch: "other", runLabel: runC]) }
            engine.stores = more + engine.stores
        }
        let paths: [(String, (Engine) -> Void)] = [
            ("nothing else", { _ in }), ("a disable and enable", { $0.settings!.enabled = false; $0.pass(day); reenable($0) }), ("another engine and back", { reenable($0, other: true) }),
            ("a clock that moves ahead", { $0.wall += 40 * day }), ("a clock that moves back", { $0.wall -= 10 * day }), ("a clock that moves ahead and back", { $0.wall += 40 * day; $0.check(); $0.wall -= 40 * day }),
            ("a restart of the Mac with an older clock", { $0.boot = "c"; $0.wall -= 10 * day; $0.steady = 5 }),
            ("600 other volumes that come first", crowd), ("a damaged record", { $0.damaged = true }), ("a missing record", { $0.saved = nil }),
            ("a damaged record and an enable", { $0.settings!.enabled = false; $0.damaged = true; reenable($0) }), ("a new volume with the name", { $0.apply(.recreate) }),
            ("a failed volume list", { engine in engine.trouble = { _, _, path in path.hasPrefix("/volumes") ? .answer(500, Data()) : nil }; engine.check(); engine.trouble = { _, _, _ in nil } }),
            ("a shorter volume list", { engine in edit(engine, "/volumes") { $0 = ["Volumes": [] as [Any], "Warnings": NSNull()] }; engine.check(); engine.trouble = { _, _, _ in nil } }),
        ]
        for (use, stranger) in [("a volume mount", Box(id: id(8), name: "stranger", labels: [:], volumes: [name])), ("a bind mount", Box(id: id(8), name: "stranger", labels: [:], binds: ["/var/lib/docker/tmp/.."])),
                                ("a bind mount of the home folder", Box(id: id(8), name: "stranger", labels: [:], binds: ["/Users/x"])),
                                ("a bind mount on the Mac", Box(id: id(8), name: "stranger", labels: [:], binds: ["/Users/x/OrbStack/docker"])),
                                ("another run", Box(id: id(8), name: "stranger", labels: [mark: "disposable-test", runLabel: runC], state: "created", volumes: [name]))] {
            for (label, change) in paths {
                let engine = scene(); engine.boxes = [stranger]
                engine.check()
                check("shared: \(use) is on record", engine.saved!.volumes.contains { $0.name == name && $0.shared })
                engine.boxes = []
                change(engine)
                for _ in 0..<5 { engine.pass(day + 60); engine.check() }
                check("shared: \(use) counts after \(label)", engine.has(name) && engine.violations.isEmpty, engine.violations)
            }
        }
        for (use, stranger) in [("a volume mount", Box(id: id(8), name: "stranger", labels: [:], volumes: [name])), ("a bind mount", Box(id: id(8), name: "stranger", labels: [:], binds: ["/var/lib/docker/volumes/\(name)/_data"]))] {
            // The volume list fails in the only check that sees the stranger, and Lookout never saw the volume before.
            let engine = scene(); engine.saved!.volumes = []; engine.boxes = [stranger]
            engine.trouble = { _, _, path in path.hasPrefix("/volumes") ? .answer(500, Data()) : nil }
            engine.check()
            engine.trouble = { _, _, _ in nil }; engine.boxes = []
            for _ in 0..<5 { engine.pass(day + 60); engine.check() }
            check("shared: \(use) counts without a volume list", engine.has(name))
        }
        do {
            // The record is full before the stranger comes.
            let engine = scene(); engine.saved!.volumes = []; crowd(engine); engine.check()
            engine.pass(day + 60); engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], volumes: [name])]; engine.check()
            check("shared: a full record still takes a shared volume", engine.saved!.volumes.contains { $0.name == name && $0.shared })
        }
        do {
            // Another volume with a path to the same files.
            let engine = scene(); engine.stores.append(Store(name: "alias", options: ["o": "bind", "device": "/var/lib/docker/./volumes/\(name)/_data"]))
            engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], volumes: ["alias"])]
            engine.check(); engine.boxes = []; engine.stores.removeLast()
            for _ in 0..<4 { engine.pass(day + 60); engine.check() }
            check("shared: use through another volume counts", engine.has(name))
        }
        for event in [Event.attach, .bind] {
            // The stranger appears at each request of the check, and is gone the next day. A check that dies then must remember it too.
            for at in 1...requests {
                for dies in [false, true] {
                    let engine = scene(); engine.events = [(at, event)]
                    engine.trouble = { engine, _, path in if dies, engine.shared.contains(name), path != "/containers/json?all=1" { engine.dead = true; return .lost("dead") }; return nil }
                    engine.check(); runs += 1
                    let seen = engine.shared.contains(name)
                    engine.events = []; engine.trouble = { _, _, _ in nil }; engine.dead = false
                    engine.boxes.removeAll { $0.name == "late" }
                    for _ in 0..<3 { engine.pass(day + 60); engine.check() }
                    check("shared: \(event) at request \(at), dies \(dies)", (!seen || engine.has(name)) && engine.violations.isEmpty, engine.violations)
                }
            }
        }
        do {
            // More shared volumes than the record can hold. None may go later.
            let engine = scene()
            engine.stores = (0..<520).map { n in Store(name: String(format: "a%03d-", n) + runB, labels: [scratch: "single-use-scratch", runLabel: runB]) }
            engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], volumes: engine.stores.map(\.name))]
            engine.check(); engine.boxes = []
            for _ in 0..<4 { engine.pass(day + 60); engine.check() }
            check("shared: a full record protects all volumes", engine.stores.count == 520 && engine.saved!.trustedFrom > 0, engine.stores.count)
        }
        do {
            // The protection is for shared volumes only. An ordinary one goes after a day of watching.
            let engine = scene(); engine.settings!.enabled = false; reenable(engine)
            engine.check()
            check("shared: an enable starts the watch again", engine.has(name))
            engine.pass(day + 60); engine.check()
            check("shared: an ordinary volume goes a day after an enable", !engine.has(name) && engine.violations.isEmpty, engine.violations)
        }
        do {
            let engine = scene(); engine.saved!.volumes[0].unusedSince = Int(origin + day)
            engine.check()
            check("shared: a time in the future starts again", engine.saved!.volumes.first?.unusedSince.map { $0 <= Int(engine.wall) } == true)
        }
        do {
            let engine = scene(); engine.damaged = true
            let result = engine.check()
            check("shared: a damaged record removes nothing and is kept", result?.outcome == .skipped && engine.log.isEmpty && engine.setAside == 1 && engine.saved!.due > Int(engine.wall + day - 60))
        }
    }

    static func names() {
        let name = "scratch-" + runB
        // With two UUIDs in its name, also if they overlap, nobody can always tell whose volume it is, so it stays. With one,
        // only use by another run counts.
        for (name, other) in [(name, runA), ("scratch-\(runA)-\(runB)", runA), ("scratch-\(runB)-\(runA)", runA), ("scratch-\(runB)\(runC.dropFirst(8))", String(runB.suffix(8) + runC.dropFirst(8)))] {
            for user in [runB, other] {
                for (way, volumes, binds) in [("a volume mount", [name], []), ("its path", [], ["/var/lib/docker/volumes/\(name)/_data"]), ("a Mac path in small letters", [], ["/users/x/orbstack/docker/volumes/\(name.lowercased())"])] as [(String, [String], [String])] {
                    for (listed, dies, full) in [(true, false, false), (true, true, false), (false, false, false), (false, true, false), (false, false, true)] where !full || user == runA && volumes.isEmpty {
                        let engine = scene()
                        let crowd = (0..<(full ? 500 : 0)).map { n in Store(name: String(format: "a%03d-", n) + runC, labels: [scratch: "other", runLabel: runC]) }
                        engine.stores = crowd + [Store(name: name, labels: [scratch: "single-use-scratch", runLabel: runB])]
                        engine.saved!.volumes = crowd.map { OrbstackSeen(name: $0.name, run: runC, created: stamp($0.created, 0), shared: true) }
                        engine.boxes = [Box(id: id(1), name: "job", labels: [mark: "disposable-test", runLabel: user], volumes: volumes, binds: binds)]
                        engine.trouble = { engine, _, path in
                            if dies, engine.log.contains("GET /containers/json?all=1"), path != "/containers/json?all=1" { engine.dead = true; return .lost("dead") }
                            return !listed && path.hasPrefix("/volumes") ? .answer(500, Data()) : nil
                        }
                        engine.check(); engine.dead = false; engine.trouble = { _, _, _ in nil }; engine.boxes = []
                        if full { engine.stores.removeFirst(10) }  // The record has free places again.
                        for _ in 0..<5 { engine.pass(day + 60); engine.check() }
                        let single = name == "scratch-" + runB, label = "\(name) used by \(user) through \(way), listed \(listed), dies \(dies), full \(full)"
                        // Without a list, any mounted volume can be another name for the files of a volume that nobody can name.
                        check("shared: \(label)", engine.has(name) == (!single || user != runB || !listed && !volumes.isEmpty) && engine.violations.isEmpty, engine.violations)
                        check("shared: the reason for \(label)", single || engine.saved!.results.last!.stayed.contains { $0.name == name && $0.reason.contains("more than one UUID") } || full, engine.saved!.results.last!.stayed)
                    }
                }
            }
        }
        for later in [runB, runC] {
            // A volume that another run used is gone, and a new one has its name.
            let engine = scene(); engine.saved!.volumes = []; engine.stores = [Store(name: name, labels: [scratch: "single-use-scratch", runLabel: later])]
            engine.boxes = [Box(id: id(1), name: "job", labels: [mark: "disposable-test", runLabel: later], volumes: [name])]
            engine.check(); engine.boxes = []; engine.stores[0].labels![runLabel] = runB; engine.apply(.recreate)
            for _ in 0..<5 { engine.pass(day + 60); engine.check() }
            check("shared: a new volume with the name of a volume of \(later)", engine.has(name) == (later == runC) && engine.violations.isEmpty, engine.violations)
        }
    }

    /// Docker refuses these requests, all of them or the first ones.
    fileprivate static func fail(_ engine: Engine, _ places: [String], times: Int = .max) {
        var turn = 0
        engine.trouble = { _, _, path in guard places.contains(path) else { return nil }; turn += 1; return turn <= times ? .answer(500, Data()) : nil }
    }

    static func hidden() {
        let name = "scratch-" + runB
        // Docker gives no volume list in the only check that sees the container, and Lookout has no record yet. The engine
        // clock can be ahead, so the volume can be younger than the Mac clock allows.
        let files = "/var/lib/docker/volumes/\(name)/_data", alias = Store(name: "alias", options: ["o": "bind", "device": files])
        for (use, labels, volumes, binds) in [
            ("a bind mount of all volumes", [:], [], ["/var/lib/docker/volumes"]), ("a bind mount above all volumes", [:], [], ["/var/lib"]), ("a bind mount of everything", [:], [], ["/"]),
            ("a bind mount of all volumes with dots", [:], [], ["/var/lib/docker/tmp/../volumes/."]), ("another volume with its files", [:], ["alias"], []),
            ("a bind mount and an empty run", [runLabel: ""], [], [files]), ("a mount and an empty run", [runLabel: ""], [name], []), ("a bind mount and a run that is no UUID", [runLabel: "x"], [], [files]),
            ("a bind mount under the Mac path", [:], [], ["/Users/x/OrbStack/docker/volumes/\(name)/logs"]),
            ("a bind mount of the Mac volume folder", [:], [], ["/Users/x/OrbStack/docker/volumes"]), ("a bind mount of the Mac Docker folder", [:], [], ["/Users/x/OrbStack/docker"]),
            ("a bind mount of the Mac OrbStack folder", [:], [], ["/Users/x/OrbStack"]), ("a bind mount of the Mac folder with dots", [:], [], ["/Users/x/src/../OrbStack/docker/"]),
            ("a Mac path in another case", [:], [], ["/Users/x/orbstack/docker/volumes/\(name)"]), ("a Mac path in small letters", [:], [], ["/users/x/orbstack/docker/volumes/\(name)/logs"]),
            ("a Mac path through Linux", [:], [], ["/mnt/mac/Users/x/orbstack/docker/volumes/\(name)"]), ("a Mac path on the data volume", [:], [], ["/System/Volumes/Data/Users/x/OrbStack/docker/volumes/\(name)"]),
            ("a Mac path on the data volume through Linux", [:], [], ["/mnt/mac/system/volumes/data/Users/x/OrbStack/docker/volumes/\(name)"]),
            ("a Mac path with the volume name in another case", [:], [], ["/Users/x/OrbStack/docker/volumes/\(name.uppercased())/logs"]),
            ("the home folder on the data volume", [:], [], ["/System/Volumes/Data/Users/x"]), ("a bind mount above the data volume", [:], [], ["/System/Volumes"]),
            ("a bind mount of the home folder", [:], [], ["/Users/x"]), ("a bind mount of all home folders", [:], [], ["/Users"]), ("a bind mount of the whole Mac", [:], [], ["/mnt/mac"]),
            ("a bind mount of the home folder through Linux", [:], [], ["/mnt/mac/Users/x"]), ("a bind mount above the whole Mac", [:], [], ["/mnt"]),
            ("a bind mount of the Mac folder in small letters", [:], [], ["/Users/x/orbstack/docker"]), ("a bind mount of the Mac folder through Linux", [:], [], ["/mnt/mac/Users/x/OrbStack/docker/volumes"]),
        ] as [(String, [String: String], [String], [String])] {
            for (skew, dies) in [(0.0, false), (30, false), (59, false), (30, true)] {
                for places in [["/volumes", dangling], [dangling], []] {
                    let engine = scene(); engine.saved!.volumes = []; engine.stores.append(alias); engine.skew = skew
                    engine.stores[0].created = origin + max(skew - 10, -hour)
                    engine.boxes = [Box(id: id(8), name: "stranger", labels: labels, volumes: volumes, binds: binds)]
                    fail(engine, places)
                    let trouble = engine.trouble
                    engine.trouble = { engine, method, path in
                        if dies, engine.shared.contains(name), path != "/containers/json?all=1" { engine.dead = true; return .lost("dead") }
                        return trouble(engine, method, path)
                    }
                    engine.check()
                    check("shared: \(use) was seen", engine.shared.contains(name) || use.contains("dots"))  // The rules here do not read `..`.
                    engine.dead = false; engine.trouble = { _, _, _ in nil }; engine.boxes = []; engine.stores.removeAll { $0.name == "alias" }
                    for _ in 0..<5 { engine.pass(day + 60); engine.check() }
                    check("shared: \(use) counts, \(places.count) lists fail, clock \(skew) ahead, dies \(dies)", engine.has(name) && engine.violations.isEmpty, engine.violations)
                }
            }
        }
        for listed in [true, false] {
            // The home folder is not always below /Users.
            let engine = scene(); engine.home = "/Volumes/Data/me"; engine.saved!.volumes = []; engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], binds: ["/Volumes/Data"])]
            if !listed { fail(engine, ["/volumes"]) }
            engine.check(); engine.trouble = { _, _, _ in nil }; engine.boxes = []
            for _ in 0..<5 { engine.pass(day + 60); engine.check() }
            check("shared: another home folder counts, listed \(listed)", engine.has(name) && engine.violations.isEmpty, engine.violations)
        }
        do {
            // Docker never lists the other volume, so the lists do not fit.
            let engine = scene(); engine.saved!.volumes = []; engine.stores.append(alias)
            engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], volumes: ["alias"])]
            edit(engine, "/volumes") { value in var answer = value as! [String: Any]; answer["Volumes"] = (answer["Volumes"] as! [[String: Any]]).filter { $0["Name"] as? String != "alias" }; value = answer }
            engine.check(); engine.trouble = { _, _, _ in nil }; engine.boxes = []; engine.stores.removeLast()
            for _ in 0..<5 { engine.pass(day + 60); engine.check() }
            check("shared: use through a volume that Docker does not list counts", engine.has(name))
        }
        for count in [0, 1, 499, 500] {
            // Each list is good. A Mac path with other letters leads to a listed volume, or to one that is gone.
            for (use, path) in [("an unmarked volume", "db-" + runC), ("a volume with a record", "a000-" + runC), ("a volume that is gone", "gone-" + runC)] where use != "a volume with a record" || count > 0 {
                if use == "a volume that is gone", count > 1 { continue }  // It takes one place in the record.
                let engine = scene(), marked = (0..<count).map { n in Store(name: String(format: "a%03d-", n) + runC, labels: [scratch: "single-use-scratch", runLabel: runC]) }
                engine.stores = marked + [engine.stores[0], Store(name: "db-" + runC)]
                engine.boxes = [Box(id: id(8), name: "server", labels: [:], binds: ["/Users/x/orbStack/docker/volumes/" + path.uppercased(), "/mnt/mac/users/x/OrbStack/docker/volumes/\(path.lowercased())/logs"])]
                engine.saved!.volumes = marked.map { OrbstackSeen(name: $0.name, run: runC, created: stamp($0.created, 0), shared: true) } + (count < 500 ? engine.saved!.volumes : [])
                let before = Set(engine.saved!.volumes.map(\.name))
                engine.check()
                let after = Set(engine.saved!.volumes.map(\.name))
                check("shared: a Mac path of \(use) adds no record, \(count) shared", use == "a volume that is gone" || after.isSubset(of: before), after.subtracting(before))
                check("shared: a Mac path of \(use) keeps no other volume, \(count) shared", engine.saved!.trustedFrom == 0 && engine.has(name) == (count == 500) && engine.violations.isEmpty, engine.violations)
            }
        }
        for places in [[], ["/volumes", dangling]] {
            // Linux keeps `A` and `a` apart. A Mac path does not, so it can mean each volume with the same letters.
            for (use, path, stays) in [("a Linux path with other letters", "/var/lib/docker/volumes/\(name.uppercased())/_data", false), ("a Mac path", "/Users/x/OrbStack/docker/volumes/" + name, true),
                                       ("a Mac path with other letters", "/Users/x/OrbStack/docker/volumes/" + name.uppercased(), true)] {
                let engine = scene(), twin = "Scratch-" + runB
                engine.stores = [engine.stores[0], Store(name: twin, labels: engine.stores[0].labels)]; engine.saved!.volumes = []
                engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], binds: [path])]
                fail(engine, places); engine.check(); engine.trouble = { _, _, _ in nil }; engine.boxes = []
                for _ in 0..<5 { engine.pass(day + 60); engine.check() }
                check("shared: \(use) and two volumes with the same letters, \(places.count) lists fail", engine.has(name) == stays && engine.has(twin) == stays && engine.violations.isEmpty, engine.violations)
            }
        }
        for dies in [false, true] {
            // One of the two was shared before, so only the meaning of the Mac path is new.
            let engine = scene(), twin = "Scratch-" + runB
            engine.stores = [engine.stores[0], Store(name: twin, labels: engine.stores[0].labels)]; engine.saved!.volumes[0].shared = true; engine.saved!.volumes[0].unusedSince = nil
            engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], binds: ["/Users/x/OrbStack/docker/volumes/" + name])]
            engine.trouble = { engine, _, path in
                if dies, engine.log.contains("GET /containers/json?all=1"), path != "/containers/json?all=1" { engine.dead = true; return .lost("dead") }
                return path.hasPrefix("/volumes") ? .answer(500, Data()) : nil
            }
            engine.check(); engine.dead = false; engine.trouble = { _, _, _ in nil }; engine.boxes = []
            for _ in 0..<5 { engine.pass(day + 60); engine.check() }
            check("shared: a Mac path of a volume that was shared before also protects its twin, dies \(dies)", engine.has(name) && engine.has(twin) && engine.violations.isEmpty, engine.violations)
        }
        for dies in [false, true] {
            // The volume is newer than both lists, so only the container shows it. The path has other letters.
            let engine = scene(); engine.saved!.volumes = []; engine.stores[0].created = origin - 1
            engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], binds: ["/users/x/orbstack/docker/volumes/" + name.uppercased()])]
            engine.trouble = { engine, method, path in
                if dies, engine.log.contains("GET /containers/json?all=1"), path != "/containers/json?all=1" { engine.dead = true; return .lost("dead") }
                guard path.hasPrefix("/volumes") else { return nil }
                let other = Engine(); other.now = engine.now; other.stores.removeFirst()
                return other.request(method, path)
            }
            engine.check(); engine.dead = false; engine.trouble = { _, _, _ in nil }; engine.boxes = []
            for _ in 0..<5 { engine.pass(day + 60); engine.check() }
            check("shared: a Mac path of a volume that is newer than the lists, dies \(dies)", engine.has(name) && engine.saved!.trustedFrom == 0 && engine.violations.isEmpty, engine.violations)
        }
        for (label, times, volumes, binds) in [("a list that fails once", 1, ["database"], ["/var/lib/docker"]), ("a failed list and an unrelated container", Int.max, [],
            ["/Users/x/work", "/var/lib/docker/volumes2", "/Users/x/src/OrbStack", "/tmp/work-\(runC)/OrbStack/docker/volumes", "/Users/x/OrbStack/docker/containers",
             "/Users/y", "/Users/y/OrbStack/docker/volumes", "/mnt/mac/Users/y", "/Users/xy"])] {
            let engine = scene(); engine.boxes = [Box(id: id(8), name: "server", labels: [:], volumes: volumes, binds: binds)]
            engine.stores.removeFirst(); fail(engine, ["/volumes"], times: times)
            let result = engine.check()
            check("shared: \(label) protects nothing for good", engine.saved!.trustedFrom == 0 && (result?.outcome == .complete) == (times == 1), result as Any)
        }
    }

    static func cutoffs() {
        let name = "scratch-" + runB
        for (label, places) in [("complete lists", []), ("no list", ["/volumes"]), ("no list of unused volumes", [dangling])] as [(String, [String])] {
            // The record is full. A folder of the Mac with a UUID in its name is not a volume.
            for isShared in [false, true] {
                let engine = scene(); engine.boxes = [Box(id: id(8), name: "server", labels: [:], binds: [
                    "/tmp/work-\(runC)/app", "/Users/x/\(runA)/volumes/\(runB)", "/Users/x/src/OrbStack/docker/volumes/fixture-\(runC)", "/Users/y/OrbStack/docker/volumes/fixture-\(runC)",
                    "/tmp/OrbStack/docker/volumes/fixture-\(runA)", "/backup/var/lib/docker/volumes/fixture-\(runC)/_data", "/VAR/lib/docker/volumes/fixture-\(runA)"])]
                engine.stores = (0..<500).map { n in Store(name: String(format: "a%03d-", n) + runB, labels: [scratch: "single-use-scratch", runLabel: runB]) }
                engine.stores.append(Store(name: "db-" + runC))
                engine.saved!.volumes = engine.stores.dropLast().map { OrbstackSeen(name: $0.name, run: runB, created: stamp($0.created, 0), unusedSince: isShared ? nil : Int(origin - hour), shared: isShared) }
                let before = engine.saved!.volumes
                fail(engine, places); engine.check()
                check("shared: a host folder changes no full record, \(label), shared \(isShared)", engine.saved!.volumes == before && engine.saved!.trustedFrom == 0, engine.saved!.trustedFrom)
                if places == [dangling] {
                    engine.boxes[0].volumes = ["db-" + runC]; engine.pass(day); engine.check()
                    check("shared: an ordinary volume with a UUID changes no full record, shared \(isShared)", engine.saved!.volumes == before && engine.saved!.trustedFrom == 0, engine.saved!.trustedFrom)
                }
            }
        }
        for skew in [0.0, 30, 59] {
            // Lookout loses its record while the volume is younger than the Mac clock allows.
            for (label, lose) in [("damaged", { $0.damaged = true }), ("missing", { $0.saved = nil })] as [(String, (Engine) -> Void)] {
                let engine = scene(); engine.skew = skew; engine.stores[0].created = origin + max(skew - 10, 0); lose(engine)
                engine.check()
                for _ in 0..<4 { engine.pass(day + 60); engine.check() }
                check("shared: a \(label) record protects a new volume, clock \(skew) ahead", engine.has(name) && engine.violations.isEmpty, engine.violations)
            }
            for dies in [false, true] {
                // One more shared volume than the record can hold, and the check can die right after it saw that.
                let engine = scene(); engine.skew = skew
                engine.stores = (0..<501).map { n in Store(name: String(format: "a%03d-", n) + runB, labels: [scratch: "single-use-scratch", runLabel: runB]) }
                engine.stores[500].created = origin + max(skew - 10, 0)
                engine.saved!.volumes = engine.stores.prefix(500).map { OrbstackSeen(name: $0.name, run: runB, created: stamp($0.created, 0), shared: true) }
                engine.boxes = [Box(id: id(8), name: "stranger", labels: [:], volumes: ["a500-" + runB])]
                engine.trouble = { engine, _, path in if dies, engine.count > 4 { engine.dead = true; return .lost("dead") }; return nil }
                engine.check()
                engine.dead = false; engine.trouble = { _, _, _ in nil }; engine.boxes = []
                engine.stores.removeFirst()  // The record has a free place again.
                for _ in 0..<4 { engine.pass(day + 60); engine.check() }
                check("shared: a volume that does not fit in the record stays, clock \(skew) ahead, dies \(dies)", engine.has("a500-" + runB) && engine.violations.isEmpty, engine.violations)
            }
        }
        for old in [0, Int(origin - 9 * day), Int(origin), Int(origin + 9 * day)] {
            for (lost, moved) in [(false, false), (false, true), (true, false), (true, true)] {
                var state = OrbstackState(at: .init(boot: "b", wall: Int(origin), steady: 5)); state.trustedFrom = old
                let new = OrbstackState(after: state, lost: lost, moved: moved, at: .init(boot: "b", wall: Int(origin - 5 * day), steady: 6)).trustedFrom
                check("shared: a new start never ends a protection, \(old) \(lost) \(moved)", new >= old && (!lost || new >= Int(origin - 5 * day) + 60), new)
            }
        }
        do {
            // A time from before the volume existed starts again, so the volume is not watched forever.
            let engine = scene(); engine.boxes = []; engine.saved!.volumes[0].unusedSince = Int(origin - 60 * hour) - 10
            engine.check()
            check("shared: a time from before the volume starts again", engine.has(name) && engine.saved!.volumes[0].unusedSince.map { $0 >= Int(origin) } == true)
            engine.pass(day + 60); engine.check()
            check("shared: the volume then goes a day later", !engine.has(name) && engine.violations.isEmpty, engine.violations)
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
        check("order: only these events can fall into the last gap", exposed.isSubset(of: ["finishAgain", "siblingAgain", "siblingPolicy", "recreate", "bind", "sibling", "join", "keepBeside", "dropImage", "replaceEngine", "clock", "sleep"]), exposed)
        check("order: the gap was reached, so the cases are real", exposed.isSuperset(of: ["finishAgain", "recreate", "bind"]), exposed)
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
                var store = Store(name: "s\(n)-" + pick(run, runs + [runA + "-" + runB, runB + "_" + runC]), labels: pick([scratch: "single-use-scratch", runLabel: run], [nil, [scratch: "x", runLabel: run], [runLabel: run]]))
                store.created = origin - pick(60, [1, 23.9, 24.1]) * hour
                store.options = pick(nil, [["device": "/x"], ["device": "/var/lib/docker/volumes/s\(Int.random(in: 0...3, using: &random))-\(run)/_data"]])
                if Int.random(in: 0..<16, using: &random) == 0 { store.labels = [runLabel: run, "local.lookout.keep": "1"] }
                return store
            }
            // Other ways to write the Mac path of a volume, and paths that only look like it.
            let last = "/docker/volumes/" + (engine.stores.last?.name ?? "none")
            let macPaths = ["/users/x/orbstack\(last)/logs", "/mnt/mac/Users/x/OrbStack\(last)", "/System/Volumes/Data/Users/x/orbStack\(last.uppercased())", "/Users/x/src/OrbStack\(last)", "/VAR/lib\(last)", "/mnt/mac/X/Y"]
            engine.boxes = (0..<Int.random(in: 0...6, using: &random)).map { n in
                var box = Box(id: id(n + 1), name: "c\(n)")
                box.labels = pick([mark: "disposable-test", runLabel: runs.randomElement(using: &random)!], [[:], [mark: "disposable-test"], [mark: "x", runLabel: runA]])
                if pick(false, [true]) { box.labels[["local.lookout.keep", "local.lookout.debug", "local.lookout.typo"].randomElement(using: &random)!] = "0" }
                box.image = pick(digest(1), [digest(2), digest(3), digest(4)])
                if box.image == digest(3) { box.labels["local.lookout.image"] = "disposable-test" }
                box.state = pick("exited", ["running", "created", "paused"])
                box.finished = origin - pick(30, [23.99, 24.01, 1]) * hour
                box.started = min(origin - 40 * hour, box.finished)
                box.restart = pick("no", ["always", "on-failure"])
                box.autoRemove = pick(false, [true])
                box.network = pick("bridge", ["container:" + id(1)]); box.pid = pick("", ["container:c2"]); box.links = pick([], [["/c3:/c\(n)/db"]])
                box.volumes = pick([], [engine.stores.prefix(1).map(\.name), engine.stores.map(\.name)])
                box.binds = pick([], [engine.stores.suffix(1).map(\.path), ["/x/y"], ["/x"], ["/Users/x/OrbStack/docker"], ["/Users/x/src/OrbStack"], ["/Users"], ["/Users/y"]] + macPaths.map { [$0] })
                return box
            }
            if pick(false, [true]) { engine.apply([.keepContainer, .keepRun, .keepVolume].randomElement(using: &random)!) }
            let seen = engine.stores.map { store in
                OrbstackSeen(name: store.name, created: stamp(store.created, 0),
                             unusedSince: pick(Int(origin - 2 * day), [nil, Int(origin - 23 * hour)]), shared: pick(false, [true]))
            }
            engine.saved = record(engine, seen)
            let expected = Set(engine.boxes.filter { engine.now.mayGo($0) }.map(\.id) + engine.stores.filter { store in
                engine.now.mayGo(store, seen)
            }.map(\.name))
            engine.check()
            removed += engine.deleted.count
            check("generated \(number) seed \(seed)", Set(engine.deleted) == expected && engine.violations.isEmpty, "\(engine.deleted) \(expected) \(engine.violations)")
        }
        check("generated: the cases remove something", removed > 1000, removed)
    }
}
