// Run: swiftc -O -parse-as-library -warnings-as-errors CleanupTypes.swift CleanupPolicy.swift CleanupStore.swift tests/CleanupTests.swift -o /tmp/cleanup-tests && /tmp/cleanup-tests
// Drives the policy through sample times and the store through a temporary HOME. `CLEANUP_SEED=N` replays one random sequence.
import Foundation

private let minute = 60, hour = 3600, tick = 300
private let origin = 1_800_000_000
private let one = CleanupHolder(pid: 1, app: "one", reference: "cwd"), two = CleanupHolder(pid: 2, app: "two", reference: "cwd")

private func seen(_ activity: CleanupActivity, pending: Bool = true, failed: Bool = false,
                  holders: [CleanupHolder] = [one], id: String = "a") -> CleanupObservation {
    CleanupObservation(id: id, repo: "repo", name: id, path: "/w/\(id)", pending: pending, failed: failed,
                       holders: holders, activity: activity, detail: "")
}

private func sampled(_ items: [CleanupObservation], complete: Bool = true) -> CleanupSample {
    CleanupSample(observations: items, complete: complete, log: nil)
}

/// Feeds samples to the policy as the scan job does.
private struct Timeline {
    var now = origin
    var report: CleanupReport?
    var row: CleanupIncident? { report?.incidents.first }
    var due: Int { report?.due.count ?? 0 }
    var visible: Int { report?.visible.count ?? 0 }

    mutating func step(_ sample: CleanupSample, after gap: Int = tick) {
        if report != nil { now += gap }
        report = CleanupPolicy.advance(previous: report, sample: sample, now: now)
    }
    /// Repeats one observation until `seconds` more have passed.
    mutating func hold(_ item: CleanupObservation, _ seconds: Int) {
        if report == nil { step(sampled([item])) }
        for _ in 0..<(seconds / tick) { step(sampled([item])) }
    }
}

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

/// Recomputes one incident from its whole history, by the requirements, to compare with the running totals.
private struct Expected {
    var history: [(time: Int, item: CleanupObservation, linked: Bool)] = []
    var notified = false, snoozed = 0

    mutating func add(_ item: CleanupObservation, _ time: Int, follows: Bool) {
        let recovered = history.last?.item.pending != false
        let gap = history.last.map { time - $0.time } ?? 0
        history.append((time, item, follows && gap >= 1 && gap <= 660))
        if !item.pending && !item.failed {
            let failure = history.lastIndex { $0.item.failed }
            if recovered || failure == nil || observed(from: failure!) > 2 * hour { self = Expected() }
        }
    }
    private func observed(from first: Int) -> Int {
        guard first < history.count else { return 0 }
        return (first..<history.count).dropFirst().reduce(0) { $0 + (history[$1].linked ? history[$1].time - history[$1 - 1].time : 0) }
    }
    var visible: Bool {
        guard let last = history.last else { return false }
        return observed(from: 0) >= 30 * minute && (last.item.pending || history.filter(\.item.failed).count >= 2)
    }
    var due: Bool {
        guard visible, !notified, let last = history.last, last.time >= snoozed, last.item.activity != .active else { return false }
        let quiet = (history.lastIndex { $0.item.activity == .active } ?? -1) + 1
        let likely = (history.lastIndex { $0.item.activity != .likely || $0.item.holders != last.item.holders } ?? -1) + 1
        return observed(from: quiet) >= 24 * hour || observed(from: likely) >= 6 * hour
    }
}

@main
struct CleanupTests {
    static func main() async throws {
        var failures = 0
        func check(_ label: String, _ ok: Bool, _ detail: Any = "") {
            print(ok ? "ok: \(label)" : "FAIL: \(label) \(detail)")
            if !ok { failures += 1 }
        }

        // Appearing in the list.
        var t = Timeline()
        t.hold(seen(.likely), 30 * minute - tick)
        check("hidden before 30 minutes", t.visible == 0 && t.report?.visibleCount == 0)
        t.hold(seen(.likely), tick)
        check("visible at 30 minutes, without an alert", t.visible == 1 && t.report?.visibleCount == 1 && t.due == 0)
        t.step(sampled([]))
        check("a finished cleanup leaves the list", t.report?.incidents.isEmpty == true)
        t.step(sampled([seen(.likely)]))
        check("the same worktree starts again from zero", t.row?.seconds == 0 && t.visible == 0)

        // Alert times.
        for (activity, limit) in [(CleanupActivity.likely, 6 * hour), (.uncertain, 24 * hour), (.unknown, 24 * hour)] {
            t = Timeline()
            t.hold(seen(activity), limit - tick)
            check("\(activity): no alert just before its limit", t.due == 0)
            t.hold(seen(activity), tick)
            check("\(activity): an alert at its limit", t.due == 1)
        }
        t = Timeline()
        t.hold(seen(.unknown, holders: []), 24 * hour)
        check("no known holder still alerts after 24 hours", t.due == 1)

        // Active work.
        t = Timeline()
        t.hold(seen(.active), 72 * hour)
        check("active work is listed but never alerts", t.visible == 1 && t.due == 0)
        t.hold(seen(.likely), 6 * hour)
        check("idle time starts after active work", t.due == 0)
        t.hold(seen(.likely), tick)
        check("the first idle sample starts the 6 hours", t.due == 1)
        t.hold(seen(.active), tick)
        check("work that resumes stops the alert", t.due == 0)
        t = Timeline()
        t.hold(seen(.uncertain), 23 * hour)
        t.hold(seen(.active), tick)
        t.hold(seen(.uncertain), 24 * hour)
        check("one active sample restarts the 24 hours", t.due == 0)
        t.hold(seen(.uncertain), tick)
        check("24 quiet hours after activity alert", t.due == 1)

        // A stable reference.
        for (label, other) in [("another holder", seen(.likely, holders: [two])), ("a second holder", seen(.likely, holders: [one, two])),
                               ("an uncertain sample", seen(.uncertain))] {
            t = Timeline()
            t.hold(seen(.likely), 5 * hour + 55 * minute)
            t.hold(other, tick)
            t.hold(seen(.likely), 6 * hour)
            check("\(label) restarts the 6 hours", t.due == 0)
            t.hold(seen(.likely), tick)
            check("\(label): a new stable 6 hours alerts", t.due == 1)
        }

        // Time that nobody observed.
        for (gap, counted) in [(660, 660), (661, 0), (30 * 24 * hour, 0), (0, 0), (-hour, 0)] {
            t = Timeline()
            t.step(sampled([seen(.likely)]))
            t.step(sampled([seen(.likely)]), after: gap)
            check("a gap of \(gap) s counts \(counted) s", t.row?.seconds == counted && t.row?.quietSeconds == counted && t.due == 0, t.row as Any)
        }
        t = Timeline()
        t.hold(seen(.uncertain), 23 * hour)
        t.step(sampled([seen(.uncertain)]), after: 48 * hour)
        check("sleep does not cause an alert", t.due == 0 && t.row?.quietSeconds == 23 * hour)

        // Incomplete probes.
        t = Timeline()
        t.hold(seen(.likely), 6 * hour)
        let id = t.row?.id
        t.step(sampled([], complete: false))
        check("a partial probe keeps the record", t.visible == 1 && t.row?.id == id && t.report?.complete == false)
        check("a partial probe sends nothing", t.due == 0)
        t.step(sampled([seen(.likely)]))
        check("the next full probe delivers it", t.due == 1 && t.row?.id == id && t.row?.likelySeconds == 6 * hour)
        t = Timeline()
        t.step(sampled([seen(.active)], complete: false))
        check("a first partial probe adds nothing", t.report?.incidents.isEmpty == true)
        let cursor = CleanupCursor(inode: 7, offset: 100), later = CleanupCursor(inode: 7, offset: 200)
        let first = CleanupPolicy.advance(previous: nil, sample: CleanupSample(observations: [], complete: true, log: cursor), now: origin)
        let partial = CleanupPolicy.advance(previous: first, sample: CleanupSample(observations: [], complete: false, log: later), now: origin + tick)
        let full = CleanupPolicy.advance(previous: partial, sample: CleanupSample(observations: [], complete: true, log: later), now: origin + 2 * tick)
        check("a partial probe reads the same log lines again", partial.log?.offset == 100 && full.log?.offset == 200)

        // Failed removals of worktrees that are not pending.
        let broken = seen(.uncertain, pending: false, failed: true), silent = seen(.uncertain, pending: false)
        t = Timeline()
        t.step(sampled([silent]))
        check("a worktree without a problem has no record", t.report?.incidents.isEmpty == true)
        t.step(sampled([broken]))
        t.hold(silent, 2 * hour)
        check("one failure stays hidden", t.visible == 0 && t.report?.incidents.count == 1)
        t.hold(silent, tick)
        check("one failure is forgotten after two hours", t.report?.incidents.isEmpty == true)
        for (label, gap) in [("sleep", 7500), ("a long sleep", 30 * 24 * hour), ("a clock change", -hour)] {
            t = Timeline()
            t.step(sampled([broken]))
            t.hold(silent, hour)
            t.step(sampled([broken]))
            t.report?.incidents[0].notified = true
            t.report?.incidents[0].snoozedUntil = t.now + 90 * 24 * hour
            let old = t.row!
            t.step(sampled([silent]), after: gap)
            check("\(label) does not forget a failure", t.row?.id == old.id && t.row?.seconds == old.seconds && t.row?.firstSeen == old.firstSeen
                  && t.row?.snoozedUntil == old.snoozedUntil && t.row?.notified == true && t.visible == 1, t.row as Any)
            t.step(sampled([broken]))
            t.report?.incidents[0].snoozedUntil = 0
            for _ in 0..<25 { t.hold(silent, hour - tick); t.step(sampled([broken])) }
            check("\(label): later failures do not alert again", t.row?.id == old.id && t.row?.failures == 28 && t.due == 0 && t.visible == 1, t.row as Any)
            t.hold(silent, 2 * hour)
            check("\(label): two observed hours keep it", t.row?.id == old.id)
            t.hold(silent, tick)
            check("\(label): more than two observed hours forget it", t.report?.incidents.isEmpty == true)
        }
        t = Timeline()
        t.step(sampled([broken]))
        for _ in 0..<24 { t.step(sampled([], complete: false)); t.step(sampled([silent])) }
        check("time beside partial probes does not forget a failure", t.now - origin > 2 * hour && t.report?.incidents.count == 1)
        t.hold(silent, 2 * hour)
        check("two hours of full probes still keep it", t.report?.incidents.count == 1)
        t.hold(silent, tick)
        check("then it is forgotten", t.report?.incidents.isEmpty == true)
        t = Timeline()
        t.step(sampled([broken]))
        t.hold(silent, hour)
        t.step(sampled([broken]))
        check("a second failure is listed", t.visible == 1 && t.due == 0)
        for _ in 0..<23 { t.hold(silent, hour - tick); t.step(sampled([broken])) }
        check("repeated failures alert after 24 hours", t.due == 1)
        t = Timeline()
        t.hold(seen(.uncertain, failed: true), hour)
        t.step(sampled([silent]))
        check("a pending worktree that recovers leaves the list", t.report?.incidents.isEmpty == true)

        // Delivery once, and snoozing.
        t = Timeline()
        t.hold(seen(.likely), 6 * hour)
        t.report?.incidents[0].notified = true
        check("a delivered alert is not due", t.due == 0)
        t.hold(seen(.likely), 48 * hour)
        t.hold(seen(.active), tick)
        t.hold(seen(.likely), 48 * hour)
        check("a delivered alert never repeats", t.due == 0 && t.visible == 1)
        t = Timeline()
        t.hold(seen(.likely), 6 * hour)
        t.report?.incidents[0].snoozedUntil = t.now + hour
        t.hold(seen(.likely), hour - tick)
        check("a snoozed alert waits and stays listed", t.due == 0 && t.visible == 1)
        t.hold(seen(.likely), tick)
        check("a snoozed alert is due when the snooze ends", t.due == 1)

        // Worktrees do not affect each other.
        t = Timeline()
        for _ in 0...(6 * hour / tick) { t.step(sampled([seen(.likely), seen(.active, id: "b")])) }
        check("only the idle worktree alerts", t.report?.due.map(\.observation.id) == ["a"] && t.visible == 2)

        // Random sequences against a full recount.
        let replay = ProcessInfo.processInfo.environment["CLEANUP_SEED"].flatMap(UInt64.init)
        let seeds = replay.map { [$0] } ?? Array(1...100)
        var alerts = 0, broke: String?
        for seed in seeds where broke == nil {
            var random = Random(state: seed), report: CleanupReport?, now = origin, complete = false
            var expected = ["a": Expected(), "b": Expected()], item = ["a": seen(.likely), "b": seen(.uncertain, id: "b")]
            for step in 0..<600 {
                now += Int.random(in: 0..<100, using: &random) == 0 ? [661, 2 * hour, -tick].randomElement(using: &random)! : Int.random(in: 240...660, using: &random)
                let whole = Int.random(in: 0..<40, using: &random) != 0
                var items: [CleanupObservation] = []
                for key in ["a", "b"] {
                    if Int.random(in: 0..<120, using: &random) == 0 {
                        item[key] = seen([.active, .likely, .likely, .uncertain, .unknown].randomElement(using: &random)!,
                                         pending: Int.random(in: 0..<4, using: &random) != 0,
                                         holders: [[one], [two], []].randomElement(using: &random)!, id: key)
                    }
                    let base = item[key]!
                    let fails = Int.random(in: 0..<(base.pending ? 50 : 8), using: &random) == 0
                    let now0 = seen(base.activity, pending: base.pending, failed: fails, holders: base.holders, id: key)
                    if Int.random(in: 0..<400, using: &random) != 0 { items.append(now0) }
                    if whole {
                        if let found = items.first(where: { $0.id == key }) { expected[key]!.add(found, now, follows: complete) } else { expected[key] = Expected() }
                    }
                }
                let next = CleanupPolicy.advance(previous: report, sample: sampled(items, complete: whole), now: now)
                complete = whole
                let visible = Set(next.visible.map(\.observation.id)), due = Set(next.due.map(\.observation.id))
                let wantVisible = Set(expected.filter { $0.value.visible }.keys)
                let wantDue = whole ? Set(expected.filter { $0.value.due }.keys) : []
                if visible != wantVisible || due != wantDue || next.visibleCount != visible.count {
                    broke = "CLEANUP_SEED=\(seed) step \(step): visible \(visible) not \(wantVisible), due \(due) not \(wantDue)"
                    break
                }
                alerts += due.count
                var saved = next
                for index in saved.incidents.indices where due.contains(saved.incidents[index].observation.id) {
                    let key = saved.incidents[index].observation.id
                    if Bool.random(using: &random) {
                        saved.incidents[index].notified = true
                        expected[key]!.notified = true
                    } else {
                        saved.incidents[index].snoozedUntil = now + hour
                        expected[key]!.snoozed = now + hour
                    }
                }
                report = saved
            }
        }
        check("random sequences match a full recount", broke == nil, broke ?? "")
        check("random sequences reach alerts", replay != nil || alerts > 100, alerts)

        // The store, in a temporary HOME.
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent("lookout-cleanup-\(UUID().uuidString)")
        let folder = home.appendingPathComponent(".local/state/lookout"), file = folder.appendingPathComponent("cleanup.json")
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("HOME", home.path, 1)
        func throwsError(_ body: () throws -> Void) -> Bool { do { try body(); return false } catch { return true } }
        t = Timeline()
        t.hold(seen(.likely), 6 * hour)
        let report = t.report!, key = t.row!.id
        check("store: a missing folder loads nothing and is not created", CleanupStore.load() == nil && throwsError { try CleanupStore.save(report) }
              && !manager.fileExists(atPath: folder.path))
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        check("store: a missing report loads nothing", CleanupStore.load() == nil)
        check("store: snoozing without a report fails", throwsError { try CleanupStore.snooze(key, until: 1) } && !manager.fileExists(atPath: file.path))
        try CleanupStore.save(report)
        let loaded = CleanupStore.load()
        check("store: a saved report loads with its alert", loaded?.due.map(\.id) == [key] && loaded?.now == report.now && loaded?.visibleCount == 1)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        check("store: other programs can read the summary", json?["visibleCount"] as? Int == 1 && json?["now"] as? Int == report.now && json?["complete"] as? Bool == true)
        let until = report.now + 24 * hour
        try CleanupStore.snooze(key, until: until)
        let snoozed = CleanupStore.load()
        check("store: a snooze is saved and defers the alert", snoozed?.incidents.first?.snoozedUntil == until && snoozed?.due.isEmpty == true && snoozed?.visible.count == 1)
        check("store: a snooze changes nothing else", snoozed?.incidents.first?.likelySeconds == 6 * hour && snoozed?.now == report.now)
        let after = snoozed.map { CleanupPolicy.advance(previous: $0, sample: sampled([seen(.likely)]), now: $0.now + tick) }
        check("store: a snooze survives the next scan", after?.incidents.first?.snoozedUntil == until && after?.due.isEmpty == true)
        let before = try Data(contentsOf: file)
        check("store: an unknown worktree cannot be snoozed", throwsError { try CleanupStore.snooze("other", until: 1) })
        try CleanupStore.locked {
            check("store: a snooze during an update is refused", throwsError { try CleanupStore.snooze(key, until: 1) })
        }
        check("store: a refused snooze changes nothing", try Data(contentsOf: file) == before)
        try CleanupStore.snooze(key, until: until + 1)
        check("store: a snooze works after the update", CleanupStore.load()?.incidents.first?.snoozedUntil == until + 1)

        // Grouped delivery with a fake notification service.
        struct Refused: Error {}
        var posts: [(id: String, body: String)] = []
        func deliver(_ during: () throws -> Void = {}) async -> Bool {
            do { try await deliverCleanup { posts.append(($0, $1)); try during() }; return true } catch { return false }
        }
        func rows() -> [String: CleanupIncident] {
            Dictionary(uniqueKeysWithValues: (CleanupStore.load()?.incidents ?? []).map { ($0.observation.id, $0) })
        }
        func scan(_ items: [CleanupObservation], complete: Bool = true) throws {
            t.step(sampled(items, complete: complete))
            try CleanupStore.save(t.report!)
        }
        let idle = [seen(.likely), seen(.likely, holders: [two], id: "b")], busy = seen(.active, id: "c"), fresh = seen(.likely, id: "d")
        t = Timeline()
        for _ in 0..<(6 * hour / tick) { t.step(sampled(idle + [busy])) }
        try scan(idle + [busy, fresh])
        let ready = try Data(contentsOf: file)
        let refused = await deliver { throw Refused() }
        check("delivery: a refusal is reported", !refused && posts.count == 1)
        check("delivery: a refusal marks nothing", try Data(contentsOf: file) == ready)
        let locked = await deliver { try CleanupStore.locked { throw Refused() } }
        check("delivery: the post runs without the store lock", !locked && posts.count == 2)
        let accepted = await deliver()
        check("delivery: the retry is accepted", accepted && posts.count == 3)
        check("delivery: one notification covers both idle worktrees", posts.last?.body.contains("2 worktrees") == true
              && posts.last?.body.contains("one") == true && posts.last?.body.contains("two") == true, posts)
        check("delivery: a retry keeps its identifier", Set(posts.map(\.id)).count == 1 && posts[0].id.hasPrefix("cleanup-"), posts)
        check("delivery: only the delivered worktrees are marked", rows().filter { $0.value.notified }.keys.sorted() == ["a", "b"]
              && rows()["a"]?.noticeID == posts[0].id && rows()["b"]?.noticeID == posts[0].id && rows()["c"]?.noticeID == nil)
        let again = await deliver()
        check("delivery: a second attempt posts nothing", again && posts.count == 3)
        t.report = CleanupStore.load()
        for _ in 0..<(5 * hour / tick) {
            try scan(idle + [busy, seen(.active, id: "d")])
            _ = await deliver()
        }
        check("delivery: later scans repeat nothing", posts.count == 3, posts.count)
        for _ in 0...(6 * hour / tick) {
            try scan(idle + [busy, fresh])
            _ = await deliver()
        }
        check("delivery: a newly idle worktree gets its own notification", posts.count == 4 && posts[3].id != posts[0].id
              && posts[3].body.contains("1 worktree is"), posts)

        posts = []
        try ready.write(to: file)
        for row in rows().values where ["a", "b"].contains(row.observation.id) { try CleanupStore.snooze(row.id, until: t.now + 10 * hour) }
        let deferred = await deliver()
        check("delivery: snoozed worktrees post nothing", deferred && posts.isEmpty)
        try CleanupStore.snooze(rows()["b"]!.id, until: 0)
        let single = await deliver()
        check("delivery: the snoozed worktree is left out", single && posts.count == 1 && posts[0].body.contains("1 worktree is")
              && rows()["a"]?.notified == false && rows()["b"]?.notified == true, posts)
        posts = []
        try ready.write(to: file)
        let target0 = rows()["a"]!.id
        let raced = await deliver { try CleanupStore.snooze(target0, until: 1_900_000_000) }
        check("delivery: a snooze made during the post is kept", raced && rows()["a"]?.snoozedUntil == 1_900_000_000 && rows()["b"]?.notified == true)
        // Another process holds the store lock when the post returns.
        func hold() -> Int32 {
            let fd = open(folder.appendingPathComponent("cleanup.lock").path, O_RDWR | O_CLOEXEC)
            check("delivery: the test holds the lock", fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
            return fd
        }
        posts = []
        try ready.write(to: file)
        let brief = await deliver {
            let fd = hold()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { close(fd) }
        }
        check("delivery: a lock held for 50 ms does not lose the mark", brief && posts.count == 1
              && rows()["a"]?.notified == true && rows()["b"]?.notified == true && rows()["a"]?.noticeID == posts[0].id)
        let repeated = await deliver()
        check("delivery: nothing repeats after a held lock", repeated && posts.count == 1, posts.count)
        posts = []
        try ready.write(to: file)
        var held: Int32 = -1
        var began = Date()
        let stuck = await deliver { held = hold(); began = Date() }
        let waited = Date().timeIntervalSince(began)
        check("delivery: a lock that stays held fails within a limit", !stuck && waited < 2, waited)
        check("delivery: the failure marks nothing", try Data(contentsOf: file) == ready)
        began = Date()
        let busyID = rows()["a"]!.id
        let snoozeFails = throwsError { try CleanupStore.snooze(busyID, until: 1) }
        check("store: a snooze does not wait for the lock", snoozeFails && Date().timeIntervalSince(began) < 0.2, Date().timeIntervalSince(began))
        close(held)
        let recovered = await deliver()
        check("delivery: the next try uses the same identifier", recovered && posts.count == 2 && posts[0].id == posts[1].id && rows()["a"]?.notified == true)

        posts = []
        t.report = try JSONDecoder().decode(CleanupReport.self, from: ready)
        try scan([], complete: false)
        let incomplete = await deliver()
        check("delivery: a partial scan posts nothing", incomplete && posts.isEmpty && rows().count == 4)

        let good = String(decoding: before, as: UTF8.self)
        let bad = ["", "{", "[]", "{}", good + good, good.replacingOccurrences(of: "\"visibleCount\":1", with: "\"visibleCount\":2"),
                   good.replacingOccurrences(of: "\"now\":\(report.now)", with: "\"now\":-1"),
                   good.replacingOccurrences(of: "\"notified\":false", with: "\"notified\":0")]
        for (index, text) in bad.enumerated() {
            try Data(text.utf8).write(to: file)
            check("store: damaged report \(index) loads nothing", text != good && CleanupStore.load() == nil)
        }
        let target = home.appendingPathComponent("target")
        try before.write(to: target)
        try manager.removeItem(at: file)
        try manager.createSymbolicLink(at: file, withDestinationURL: target)
        check("store: a linked report is not read", CleanupStore.load() == nil)
        check("store: a linked report cannot be snoozed", throwsError { try CleanupStore.snooze(key, until: 5) })
        try? CleanupStore.save(Timeline(now: 1, report: CleanupPolicy.advance(previous: nil, sample: sampled([]), now: 1)).report!)
        check("store: saving never writes through a link", try Data(contentsOf: target) == before)

        func names() throws -> [String] { try manager.contentsOfDirectory(atPath: folder.path).sorted() }
        let mode = try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        check("store: a saved report is private and leaves no temporary file", try mode == 0o600 && names() == ["cleanup.json", "cleanup.lock"], try names())
        try manager.removeItem(at: file)
        try manager.createDirectory(at: file, withIntermediateDirectories: false)
        check("store: a save that cannot finish fails and leaves no temporary file",
              try throwsError { try CleanupStore.save(report) } && names() == ["cleanup.json", "cleanup.lock"], try names())

        print(failures == 0 ? "PASS" : "\(failures) FAILED")
        try? manager.removeItem(at: home)  // `exit` skips `defer`.
        exit(failures == 0 ? 0 : 1)
    }
}
