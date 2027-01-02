import Foundation

// Synthetic tests of the notification on this Mac when a lead may not know about a worker's approval. Nothing is shown.

/// Stands in for Lookout.app. Like the app, it withdraws what no longer applies and never shows the same ID twice.
final class Mac {
    /// `silent` does not answer. `late` shows the notification but fails to say so.
    enum Mode { case works, silent, late }
    struct Call { let time: Int, notices: [MacNotice], keep: [String] }
    var mode = Mode.works, calls: [Call] = [], screen: Set<String> = [], banners: [(time: Int, notice: MacNotice)] = []
    /// Runs during each call.
    var during: () -> Void = {}

    func show(_ notices: [MacNotice], _ keep: [String], at time: Int) -> Bool {
        calls.append(Call(time: time, notices: notices, keep: keep))
        during()
        guard mode != .silent else { return false }
        screen.formIntersection(keep)
        for notice in notices where screen.insert(notice.id).inserted { banners.append((time, notice)) }
        return mode == .works
    }
    func times(since start: Int) -> [Int] { banners.map { $0.time - start } }
}

/// One approval of one worker, here or on a linked machine.
private struct Case {
    let w = World(), linked: Bool, start: Int

    init(linked: Bool, idle: Bool = false, answer: String = "uncertain") {
        (self.linked, start) = (linked, w.clock)
        if linked { w.assign("r1") }
        if idle { w.run("lead", is: "completed") }
        w.answer = answer
        open("a1")
    }
    func open(_ id: String) {
        if linked { w.linked["wsl/r1", default: [:]][id] = w.clock } else { w.request(id) }
    }
    func close(_ id: String, _ status: String = "resolved") {
        if linked { w.linked["wsl/r1"]?[id] = nil } else { w.close(id, status) }
    }
    func sweep(after seconds: Int = 0) async {
        w.clock += seconds
        await w.scan(linked ? [] : [SteeringTests.blocked(w, age: w.clock - start)])
    }
    func pass(_ seconds: Int) async { for _ in 0..<(seconds / 15) { await sweep(after: 15) } }
    var banners: [Int] { w.mac.times(since: start) }
    var incidents: [Incident] { w.saved.incidents.filter { $0.key.hasSuffix("|approval") }.map(\.value) }
}

extension SteeringTests {
    static func notices() async {
        await noticeOutcomes()
        await noticeRecovery()
        await noticeEnds()
        await noticeGroups()
        await noticeTexts()
        await noticeSequences()
    }

    /// Only a receipt that proves delivery keeps the person out of it.
    static func noticeOutcomes() async {
        for linked in [false, true] {
            for idle in [false, true] {
                let note = "\(linked ? "linked" : "local"), \(idle ? "idle" : "active") lead"
                for answer in ["steered", "notified"] {
                    let c = Case(linked: linked, idle: idle, answer: answer)
                    await c.sweep(); await c.pass(1500)
                    expect(c.w.mac.calls.isEmpty && c.w.alerts.count == 13, "\(note), \(answer): \(c.banners)")
                }
                // The incident: T3 rejected the message, and Lookout could not tell whether it was stored.
                for (answer, sends) in [("uncertain", 1), ("uncertain:runtime_mode_escalation_denied", 1), ("surprise", 1), ("unavailable", 3), ("refused", 3)] {
                    let c = Case(linked: linked, idle: idle, answer: answer)
                    await c.sweep()
                    expect(c.banners == [0] && c.w.mac.screen.count == 1, "\(note), \(answer): at once: \(c.banners)")
                    await c.pass(1500)
                    expect(c.banners == [0] && c.w.mac.calls.count == 1 && c.w.mac.screen.count == 1, "\(note), \(answer): once: \(c.w.mac.calls.count) calls")
                    expect(c.w.alerts.count == sends && Set(c.w.alerts.map(\.request)).count == sends, "\(note), \(answer): \(c.w.alerts.count) sends")
                    c.close("a1")
                    await c.pass(300)
                    expect(c.banners == [0] && c.w.mac.calls.count == 2 && c.w.mac.screen.isEmpty, "\(note), \(answer): withdrawn once: \(c.w.mac.calls.count) calls")
                }
            }
            // The lead heard twice. The third reminder is unconfirmed, and no other one follows.
            var c = Case(linked: linked, answer: "steered")
            await c.sweep(); await c.pass(120)
            c.w.answer = "uncertain"
            await c.pass(900)
            expect(c.banners == [240] && c.w.alerts.count == 3, "linked \(linked), a later reminder: \(c.banners)")
            // A failed send is tried again as before. Its success shows nothing new, and the approval is still open.
            c = Case(linked: linked, answer: "refused")
            await c.sweep()
            c.w.answer = "steered"
            await c.pass(600)
            expect(c.banners == [0] && c.w.mac.calls.count == 1 && c.w.alerts.count == 6, "linked \(linked), a later success: \(c.banners)")
            // macOS did not show it, and then the lead heard after all. Nobody else has to know.
            c = Case(linked: linked, answer: "refused")
            c.w.mac.mode = .silent
            await c.sweep()
            (c.w.answer, c.w.mac.mode) = ("steered", .works)
            await c.pass(600)
            expect(c.banners.isEmpty && c.w.mac.calls.count == 1 && c.w.alerts.count == 6, "linked \(linked), a success before it was shown: \(c.banners)")
        }
        // Other messages and a worker's question have no notification. Neither has a lead that holds the message back.
        let w = World()
        w.answer = "uncertain"
        w.question("q1", at: -90)
        await w.scan([blocked(w, age: 90), w.row("duplicate", "w2")])
        await w.pass(600) { [blocked(w, age: 600), w.row("duplicate", "w2")] }
        expect(!w.sent.isEmpty && w.mac.calls.isEmpty, "only approvals: \(w.sent.count) sent")
        let held = World()
        held.request("b1", in: "lead"); held.request("a1")
        await held.scan([blocked(held)])
        expect(held.sent.isEmpty && held.mac.calls.isEmpty, "a message that was never tried")
    }

    /// Every sweep is a new process, so the history alone carries this over.
    static func noticeRecovery() async {
        for linked in [false, true] {
            // The process ends during the send. The next sweep finds only the reservation.
            var c = Case(linked: linked), saved = Data()
            c.w.duringSend = { [w = c.w] in saved = try! Data(contentsOf: w.state) }
            c.w.mac.mode = .silent
            await c.sweep()
            try! saved.write(to: c.w.state)
            c.w.mac.mode = .works
            await c.pass(900)
            expect(c.banners == [15] && c.w.alerts.count == 1, "linked \(linked), a crash during the send: \(c.banners)")

            // The process ends after macOS showed it, but before the history says so.
            c = Case(linked: linked)
            c.w.mac.during = { [w = c.w] in saved = try! Data(contentsOf: w.state) }
            await c.sweep()
            try! saved.write(to: c.w.state)
            await c.pass(900)
            expect(c.banners == [0] && c.w.mac.calls.map { $0.time - c.start } == [0, 120] && Set(c.w.mac.calls.flatMap(\.notices).map(\.id)).count == 1,
                   "linked \(linked), a crash after the notification: \(c.banners)")

            // No app, or no permission. It is tried again until it works. A late answer does not show it twice.
            c = Case(linked: linked)
            c.w.mac.mode = .silent
            await c.sweep(); await c.pass(345)
            expect(c.w.mac.calls.map { $0.time - c.start } == [0, 120, 240], "linked \(linked), tries: \(c.w.mac.calls.map { $0.time - c.start })")
            c.w.mac.mode = .late
            await c.pass(15)
            c.w.mac.mode = .works
            await c.pass(900)
            expect(c.banners == [360] && c.w.mac.calls.count == 5 && c.w.alerts.count == 1, "linked \(linked), a late answer: \(c.banners)")

            // Without a record, every sweep would show it again.
            c = Case(linked: linked)
            await c.sweep()
            c.open("a2")
            c.w.duringSend = { [w = c.w] in try! FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: w.folder.path) }
            c.w.clock += 130
            try! JSONSerialization.data(withJSONObject: linked ? [] : [blocked(c.w, age: 130)]).write(to: c.w.latest)
            let failed = (try? await c.w.deliver()) == nil
            expect(failed && c.w.alerts.count == 2 && c.banners == [0], "linked \(linked), a history that cannot be saved: \(c.banners)")
            try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: c.w.folder.path)
            c.w.duringSend = {}
            await c.sweep(after: 15)
            expect(c.banners == [0, 145], "linked \(linked), after that: \(c.banners)")

            // The history of an older version has unconfirmed alerts without the new fields.
            c = Case(linked: linked)
            c.w.mac.mode = .silent
            await c.sweep()
            var old = try! JSONSerialization.jsonObject(with: Data(contentsOf: c.w.state)) as! [String: Any]
            old["incidents"] = (old["incidents"] as! [String: [String: Any]]).mapValues { $0.filter { !["notice", "reason"].contains($0.key) } }
            try! JSONSerialization.data(withJSONObject: old).write(to: c.w.state)
            c.w.mac.mode = .works
            await c.sweep(after: 15)
            expect(c.banners == [15], "linked \(linked), an older history: \(c.banners)")
        }
    }

    /// An approval that cleared, or that nobody needs any more, shows nothing and leaves nothing behind.
    static func noticeEnds() async {
        typealias Change = (note: String, both: Bool, apply: (World) -> Void)
        let changes: [Change] = [
            ("the lead was stopped", true, { $0.item("lead", "run_interrupt_request", "completed") }),
            ("the lead was archived", true, { $0.sql("UPDATE orchestration_v2_projection_threads SET archived_at='x' WHERE thread_id='lead'") }),
            ("the assignment was cancelled", true, { $0.sql("UPDATE orchestration_v2_projection_subagents SET status='cancelled' WHERE child_thread_id='w1' OR child_thread_id IS NULL") }),
            ("the worker was stopped", false, { $0.item("w1", "run_interrupt_request", "completed") }),
            ("the worker's run ended", false, { $0.run("w1", is: "failed") }),
            ("the worker has a newer run", false, { $0.turn("w1", 2, "running", started: 0) }),
            ("the request was cancelled", false, { $0.close("a1", "cancelled") }),
            ("the request expired", false, { $0.close("a1", "expired") }),
        ]
        for linked in [false, true] {
            for change in changes where change.both || !linked {
                var c = Case(linked: linked)
                c.w.duringSend = { [w = c.w] in change.apply(w) }
                await c.sweep()
                c.w.duringSend = {}
                await c.pass(300)
                expect(c.w.mac.calls.isEmpty && c.w.alerts.count == 1, "linked \(linked), \(change.note) during the send: \(c.banners)")
                c = Case(linked: linked)
                await c.sweep()
                change.apply(c.w)
                await c.sweep(after: 15)
                expect(c.banners == [0] && c.w.mac.screen.isEmpty, "linked \(linked), \(change.note) later")
                await c.pass(600)
                expect(c.banners == [0] && c.w.mac.calls.count == 2, "linked \(linked), \(change.note): \(c.w.mac.calls.count) calls")
            }
            // The user wrote to the lead during the send. They may be dealing with it, so the next sweep decides.
            var c = Case(linked: linked)
            c.w.duringSend = { [w = c.w] in w.say("lead", "go on") }
            await c.sweep()
            expect(c.w.mac.calls.isEmpty, "linked \(linked), new direction: \(c.banners)")
            await c.sweep(after: 15)
            expect(c.banners == [15], "linked \(linked), after new direction: \(c.banners)")
            // The lead cannot take a message any more. A person is the only one left.
            for (note, change) in [("request", { $0.request("b1", in: "lead") }), ("failed run", { $0.run("lead", is: "failed") })] as [(String, (World) -> Void)] {
                c = Case(linked: linked)
                c.w.duringSend = { [w = c.w] in change(w) }
                await c.sweep()
                expect(c.banners == [0], "linked \(linked), the lead has a \(note): \(c.banners)")
            }
            // It clears during more than a day asleep.
            c = Case(linked: linked)
            await c.sweep()
            c.close("a1")
            await c.sweep(after: 100_000)
            expect(c.w.mac.screen.isEmpty && c.banners == [0], "linked \(linked), cleared during a long sleep")
            await c.sweep(after: 15)
            // The record of a linked worker stays for as long as its assignment is open.
            expect(c.incidents.count == (linked ? 1 : 0) && c.w.mac.calls.count == 2, "linked \(linked), the record: \(c.incidents)")
        }
        // A machine that does not answer proves nothing.
        let c = Case(linked: true), id = { c.w.mac.screen.count }
        await c.sweep()
        c.w.linked = [:]
        await c.pass(900)
        expect(id() == 1 && c.w.mac.calls.count == 1, "an offline machine keeps its notification")
        await c.sweep(after: 200_000)
        expect(id() == 1 && c.w.mac.calls.count == 1, "also for days")
        c.w.linked["wsl/r1"] = [:]
        await c.sweep(after: 15)
        expect(id() == 0, "until it answers")
        // A damaged record of one worker does not prove that the other approvals cleared.
        let d = Case(linked: false)
        await d.sweep()
        d.w.clock += 130
        d.w.request("a2", in: "w2")
        await d.w.scan([blocked(d.w), blocked(d.w, "w2")])
        d.w.sql("UPDATE orchestration_v2_projection_turn_items SET payload_json='{' WHERE run_id='w2-r1'")
        d.w.clock += 15
        await d.w.scan([blocked(d.w), blocked(d.w, "w2")])
        expect(d.w.mac.screen.count == 2 && d.w.mac.calls.count == 2, "a damaged record: \(d.w.mac.calls.count) calls")
    }

    static func noticeGroups() async {
        // One message about two workers has one notification. It stays until both approvals cleared.
        var w = World(), start = w.clock
        let both = { [blocked(w), blocked(w, "w2")] }
        w.answer = "uncertain"
        w.request("a1"); w.request("a2", in: "w2")
        await w.scan(both())
        expect(w.mac.banners.count == 1 && w.mac.banners[0].notice.text.hasPrefix("2 workers have stopped"), "\(w.mac.banners)")
        w.close("a1")
        await w.pass(60, both)
        expect(w.mac.screen.count == 1 && w.mac.calls.count == 1, "one of two cleared")
        w.close("a2")
        await w.pass(60, both)
        expect(w.mac.screen.isEmpty && w.mac.calls.count == 2, "both cleared")

        // A lead with many approvals gets one banner in two minutes. No approval is forgotten, and another lead does not wait.
        w = World(); start = w.clock
        w.thread("lead2"); w.thread("x1", under: "lead2", root: "lead2")
        w.answer = "uncertain"
        w.request("a1")
        let all = { [blocked(w), blocked(w, "w2"), blocked(w, "w3"), blocked(w, "x1", age: 0, ["parent": "lead2"])] }
        await w.scan(all())
        w.request("a2", in: "w2")
        await w.pass(15, all)
        w.request("a3", in: "w3"); w.request("b1", in: "x1")
        await w.pass(600, all)
        expect(w.mac.times(since: start) == [0, 30, 120] && w.mac.screen.count == 3, "several approvals: \(w.mac.times(since: start))")
        expect(w.mac.banners.last?.notice.text.hasPrefix("2 workers") == true && w.alerts.count == 4, "\(w.mac.banners)")

        // A worker here and one on a linked machine share their lead's message.
        w = World()
        w.answer = "uncertain"
        w.request("a1"); w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
        await w.scan([blocked(w)])
        expect(w.sent.count == 1 && w.mac.banners.count == 1 && w.mac.banners[0].notice.text.hasPrefix("2 workers"), "\(w.mac.banners)")
        w.close("a1"); w.clock += 15
        await w.scan([blocked(w)])
        expect(w.mac.screen.count == 1, "the linked one is still open")
        w.linked["wsl/r1"] = [:]; w.clock += 15
        await w.scan([blocked(w)])
        expect(w.mac.screen.isEmpty, "both cleared")
    }

    /// What a person reads, and what stays out of the messages and the history.
    static func noticeTexts() async {
        func named(_ title: String) -> (World) -> Void {
            { w in w.sql("UPDATE orchestration_v2_projection_threads SET payload_json=json_set(payload_json,'$.title','\(title)') WHERE thread_id='lead'") }
        }
        let long = String(repeating: "é", count: 200)
        for (title, expected) in [("Fix the login page", "Fix the login page"), ("a\n\tb\u{7}c", "a b c"), (long, String(long.prefix(79)) + "…"), ("", "")] {
            let c = Case(linked: false)
            named(title)(c.w)
            await c.sweep()
            expect(c.w.mac.banners.first?.notice.thread == expected, "title \(title): \(c.w.mac.banners)")
            let text = c.w.text() + (try! String(contentsOf: c.w.state, encoding: .utf8))
            expect(title.isEmpty || !text.contains(title.prefix(20)), "the title stays out of messages and the history")
        }
        let parts: [(linked: Bool, answer: String, text: String)] = [
            (false, "uncertain", "A worker has stopped at an approval request. Lookout could not confirm that its lead knows. Ask the lead in T3 Code to check on it."),
            (true, "uncertain", "A worker on a linked machine has stopped at an approval request. Lookout could not confirm that its lead knows. Ask the lead in T3 Code to check on it."),
            (false, "refused", "A worker has stopped at an approval request. Lookout could not tell its lead. Ask the lead in T3 Code to check on it."),
        ]
        for (linked, answer, text) in parts {
            let c = Case(linked: linked, answer: answer)
            await c.sweep()
            expect(c.w.mac.banners.first?.notice.text == text, "\(c.w.mac.banners)")
        }
        expect(noticeText(workers: 2, linked: false, failed: true) == "2 workers have stopped at approval requests. Lookout could not tell their lead. Ask the lead in T3 Code to check on them.")

        // T3's own code explains an unconfirmed send. Other text never enters the history.
        for (answer, code) in [("uncertain:orchestration_error", "orchestration_error"), ("uncertain", nil), ("uncertain:", nil), ("uncertain:CANARY", nil),
                               ("uncertain:a b", nil), ("uncertain:x\ny", nil), ("uncertain:" + String(repeating: "a", count: 65), nil), ("refused:x", nil)] as [(String, String?)] {
            let c = Case(linked: false, answer: answer)
            await c.sweep()
            expect(c.incidents.map(\.reason) == [code] && c.incidents.map(\.outcome) == ["uncertain"], "\(answer): \(c.incidents)")
            expect(c.w.status() == "uncertain", c.w.status())
            let label = "not confirmed\(code == nil ? "" : ", orchestration error"), shown on this Mac"
            expect(c.w.advice().hasSuffix(" [Delivery: \(label)]"), c.w.advice())
            // A cached report carries the status of the last sweep.
            await c.w.scan([blocked(c.w, age: 0, ["advice": c.w.advice()])])
            expect(c.w.advice().components(separatedBy: "[Delivery:").count == 2, c.w.advice())
        }
        let c = Case(linked: false, answer: "refused")
        c.w.mac.mode = .silent
        await c.sweep()
        expect(c.w.advice().hasSuffix("[Delivery: refused, not shown on this Mac]"), c.w.advice())
    }

    /// Every order of three of these events, a minute apart, and random orders of eight. Then comes a quiet end in which
    /// everything works. Each rule follows from the requirements alone.
    static func noticeSequences() async {
        enum Step: String, CaseIterable { case delivered, refused, unconfirmed, close, second, sendCrash, macSilent, macLate, macCrash, offline }
        var paths: [(linked: Bool, path: [Step])] = []
        for linked in [false, true] {
            let steps = Step.allCases.filter { linked || $0 != .offline }
            for a in steps { for b in steps { for c in steps { paths.append((linked, [a, b, c])) } } }
            for seed in seeds {
                var random = Random(state: seed)
                for _ in 0..<20 { paths.append((linked, (0..<8).map { _ in steps.randomElement(using: &random)! })) }
            }
        }
        let shards = 8, all = paths
        let wrong = await withTaskGroup(of: [String].self) { group in
            for shard in 0..<shards {
                group.addTask {
                    var wrong: [String] = []
                    for linked in [false, true] {
                        let real = World(), twin = World()
                        for w in [real, twin] where linked { w.assign("r1") }
                        for index in stride(from: shard, to: all.count, by: shards) where all[index].linked == linked {
                            let path = all[index].path, problems = await play(path, real, linked), sends = real.sent.map { $0.time - real.clock }
                            _ = await play(path, twin, linked, mac: false)
                            // The notification never changes what is sent to a thread.
                            let same = sends == twin.sent.map { $0.time - twin.clock }
                            if !problems.isEmpty || !same { wrong.append("linked \(linked), \(path.map(\.rawValue)): \(problems) same sends \(same)") }
                        }
                    }
                    return wrong
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
        for note in wrong.sorted().prefix(3) { print("  \(note)") }
        expect(wrong.isEmpty, "\(wrong.count) of \(all.count) wrong notification sequences")

        @Sendable func play(_ path: [Step], _ w: World, _ linked: Bool, mac: Bool = true) async -> [String] {
            try? FileManager.default.removeItem(at: w.state)
            w.sent = []; w.mac.calls = []; w.mac.banners = []; w.mac.screen = []
            w.sql("DELETE FROM orchestration_v2_projection_runtime_requests; DELETE FROM orchestration_v2_projection_turn_items WHERE type='approval_request'")
            w.clock += 1000
            // The facts: the open approvals, and for each one whether its latest message is known to have arrived.
            var open: [String: Int] = [:], known: [String: Bool] = [:], problems: [String] = [], all = 1
            func begin(_ id: String) { open[id] = w.clock; if !linked { w.request(id, in: id == "a1" ? "w1" : "w2") } }
            begin("a1")
            for (index, step) in (path.map(Optional.some) + [nil, nil, nil]).enumerated() {
                if step == .close, let id = open.keys.sorted().first { open[id] = nil; if !linked { w.close(id) } }
                if step == .second, all == 1 { all = 2; begin("a2") }
                w.linked["wsl/r1"] = step == .offline ? nil : open
                // At the end, a send would be confirmed only if the last step of the path was.
                w.answer = step == .delivered ? "steered" : step == .refused ? "refused" : step == nil && path.last == .delivered ? "steered" : "uncertain"
                w.mac.mode = !mac || [.macSilent, .sendCrash].contains(step) ? .silent : [.macLate, .macCrash].contains(step) ? .late : .works
                var saved: Data?
                w.duringSend = { if step == .sendCrash { saved = try! Data(contentsOf: w.state) } }
                w.mac.during = { if step == .macCrash { saved = try! Data(contentsOf: w.state) } }
                let sends = w.sent.count, banners = w.mac.banners.count, before = known
                await w.scan(linked ? [] : [blocked(w), blocked(w, "w2")])
                for message in w.sent.dropFirst(sends) {
                    // Two approvals can share a message, or only one of them is due. The history has the exact ones.
                    for (key, incident) in (try! JSONDecoder().decode(State.self, from: saved ?? Data(contentsOf: w.state))).incidents where incident.request == message.request {
                        known[key] = w.answer == "steered" && step != .sendCrash
                    }
                }
                if let saved { try! saved.write(to: w.state) }
                let state = w.saved.incidents
                let unsure = state.filter { known[$0.key] == false }
                if w.mac.banners.count > banners {
                    if unsure.isEmpty { problems.append("\(index): a banner although every lead knows: \(before)") }
                    if open.isEmpty { problems.append("\(index): a banner without an open approval") }
                }
                if w.mac.screen.count > all { problems.append("\(index): more notifications than approvals") }
                w.clock += 60
            }
            guard mac else { return problems }
            if w.mac.banners.count > all { problems.append("\(w.mac.banners.count) banners for \(all) approvals") }
            if Set(w.mac.banners.map(\.notice.id)).count != w.mac.banners.count { problems.append("a repeated banner") }
            let state = w.saved.incidents
            if open.isEmpty, !w.mac.screen.isEmpty { problems.append("a notification outlived its approval") }
            // Every open approval that its lead may not know about is on screen in the end.
            let unsure = state.filter { known[$0.key] == false && $0.value.seen >= w.clock - 400 }
            let hidden = unsure.filter { key, incident in
                isOpen(key, incident) && !(incident.notice?.id.map(w.mac.screen.contains) ?? false)
            }
            if !hidden.isEmpty { problems.append("hidden: \(hidden.keys)") }
            return problems

            /// In this history, an approval is open if T3 still shows it. For a linked machine, the last sweep saw it.
            func isOpen(_ key: String, _ incident: Incident) -> Bool {
                linked ? incident.seen >= w.clock - 60 : open[String(key.dropLast("|approval".count))] != nil
            }
        }
    }
}
