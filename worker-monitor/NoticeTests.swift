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
    /// The leads that the notifications on screen name.
    var titles: [String] { screen.compactMap { id in banners.last { $0.notice.id == id }?.notice.thread }.sorted() }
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
        await noticeWithdrawals()
        await assignmentChanges()
        await leadsOfOneThread()
        await leadSequences()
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

    /// A notification that has to go is withdrawn until the app confirms it. Nothing else would ever remove it.
    static func noticeWithdrawals() async {
        for linked in [false, true] {
            for (note, gap) in [("soon", 15), ("after more than a day", 100_000)] {
                // The app does not answer, or answers too late, or this process ends before or after the app acts.
                for (failure, mode, crash) in [("no answer", .silent, false), ("a late answer", .late, false), ("a crash before", .silent, true), ("a crash after", .late, true)] as [(String, Mac.Mode, Bool)] {
                    let c = Case(linked: linked), note = "linked \(linked), cleared \(note), \(failure)"
                    await c.sweep()
                    c.close("a1")
                    var saved = Data()
                    c.w.mac.mode = mode
                    c.w.mac.during = { [w = c.w] in saved = try! Data(contentsOf: w.state) }
                    await c.sweep(after: gap)
                    if crash { try! saved.write(to: c.w.state) }
                    (c.w.mac.mode, c.w.mac.during) = (.works, {})
                    expect(c.w.mac.screen.count == (mode == .silent ? 1 : 0), "\(note): \(c.w.mac.screen)")
                    await c.pass(600)
                    expect(c.w.mac.screen.isEmpty && c.banners == [0], "\(note): \(c.w.mac.screen)")
                    // It ends with the first confirmation, and no thread hears about any of this.
                    expect(c.w.mac.calls.map { $0.time - c.start } == [0, gap, gap + 120] && c.w.alerts.count == 1, "\(note): \(c.w.mac.calls.map { $0.time - c.start })")
                }
            }
            // The app is missing for an hour. Meanwhile another approval opens, and it clears again before the app is back.
            let c = Case(linked: linked)
            await c.sweep()
            c.close("a1")
            c.w.mac.mode = .silent
            await c.pass(1800)
            c.open("a2")
            await c.pass(900)
            c.close("a2")
            await c.pass(900)
            expect(c.w.mac.calls.count <= 32 && c.w.mac.screen.count == 1, "linked \(linked), without the app: \(c.w.mac.calls.count) calls")
            c.w.mac.mode = .works
            c.open("a3")
            await c.sweep(after: 15)
            expect(c.w.mac.screen == Set(c.w.mac.calls.last!.notices.map(\.id)) && c.banners == [0, 3615], "linked \(linked), one call does both: \(c.banners)")
            let calls = c.w.mac.calls.count
            await c.pass(600)
            expect(c.w.mac.calls.count == calls && c.w.mac.screen.count == 1, "linked \(linked), and then it is quiet")
        }

        // Approvals of one lead share a notification. What is known about one of them survives when the other is unknown.
        for linkedFirst in [true, false] {
            let w = World()
            w.answer = "uncertain"
            w.request("a1"); w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
            let rows = { [blocked(w), blocked(w, "w2")] }
            await w.scan(rows())
            expect(w.mac.banners.count == 1, "one for both")
            if linkedFirst { w.linked["wsl/r1"] = [:] } else { w.close("a1") }
            w.clock += 15
            await w.scan(rows())
            expect(w.mac.screen.count == 1 && w.mac.calls.count == 1, "the other one is still open")
            if linkedFirst {
                w.linked = [:]
                w.close("a1")
            } else {
                w.request("a2", in: "w2")
                w.sql("UPDATE orchestration_v2_projection_turn_items SET payload_json='{' WHERE run_id='w2-r1'")
                w.linked["wsl/r1"] = [:]
            }
            w.clock += 15
            await w.scan(rows())
            expect(w.mac.screen.isEmpty, "linked first \(linkedFirst): both cleared, and the first one is unknown now")
        }
    }

    /// T3 can change an assignment while Lookout asks its machine. Only the end of the assignment ends the alert.
    static func assignmentChanges() async {
        let run = { (w: World) in w.sql("UPDATE orchestration_v2_projection_subagents SET payload_json=json_set(payload_json,'$.remoteChild.runId','r9') WHERE subagent_id='task-r1'") }
        let changes: [(note: String, run: String?, apply: (World) -> Void)] = [
            ("the run got its ID", nil, run),
            ("a follow-up was added", "r1", { $0.assign("r1", run: nil, status: "pending", task: "task-r2", at: 0) }),
            ("a follow-up replaced it", nil, { $0.assign("r1", run: "r2", task: "task-r2", at: 0); $0.finish("task-r1") }),
        ]
        for change in changes {
            func started() async -> World {
                let w = World()
                w.answer = "uncertain"
                w.assign("r1", run: change.run)
                w.linked["wsl/r1"] = ["a1": w.clock]
                await w.scan([])
                expect(w.mac.screen.count == 1, "\(change.note): shown")
                w.duringAsk = { [unowned w] in w.duringAsk = {}; change.apply(w) }
                w.clock += 15
                return w
            }
            var w = await started()
            await w.scan([])
            await w.pass(600) { [] }
            expect(w.mac.screen.count == 1 && w.mac.calls.count == 1 && w.alerts.count == 1, "\(change.note), still open: \(w.mac.screen)")
            w.linked["wsl/r1"] = [:]
            await w.pass(15) { [] }
            expect(w.mac.screen.isEmpty, "\(change.note), cleared later")
            // The answer is about the earlier runs, so it does not prove that nothing is open in the new one.
            w = await started()
            w.linked["wsl/r1"] = [:]
            await w.scan([])
            expect(w.mac.screen.count == 1, "\(change.note), an answer about the earlier runs")
            await w.pass(15) { [] }
            expect(w.mac.screen.isEmpty, "\(change.note), the next answer")
            // The assignment can also change during the send.
            w = World()
            w.answer = "uncertain"
            w.assign("r1", run: change.run)
            w.linked["wsl/r1"] = ["a1": w.clock]
            w.duringSend = { [unowned w] in change.apply(w) }
            await w.scan([])
            expect(w.mac.banners.count == 1 && w.alerts.count == 1, "\(change.note) during the send: \(w.mac.banners)")
        }
        // The assignment ends while the machine is asked.
        var w = World()
        w.answer = "uncertain"
        w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
        await w.scan([])
        w.duringAsk = { [unowned w] in w.duringAsk = {}; w.finish("task-r1") }
        await w.pass(15) { [] }
        expect(w.mac.screen.isEmpty && w.alerts.count == 1, "a real end: \(w.mac.screen)")
        // Another lead gave work to the same thread, and was stopped.
        w = World()
        w.thread("lead2")
        w.answer = "uncertain"
        w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
        await w.scan([])
        let lead = w.alerts.first?.thread
        w.assign("r1", to: "lead2", task: "task-other")
        w.item("lead2", "run_interrupt_request", "completed")
        await w.pass(600) { [] }
        expect(lead == "lead" && w.mac.screen.count == 1 && w.mac.calls.count == 1, "another lead of the same thread: \(w.mac.screen)")
    }

    /// Two leads have work in the same thread of a linked machine. The message about its approval was for the first one.
    private static func twoLeads(_ answer: String = "uncertain") -> World {
        let w = World()
        w.thread("lead2")
        w.sql("UPDATE orchestration_v2_projection_threads SET payload_json=json_set(payload_json,'$.title','Title of '||thread_id)")
        w.answer = answer
        w.assign("r1"); w.assign("r1", to: "lead2", task: "task-r2")
        w.linked["wsl/r1"] = ["a1": w.clock]
        return w
    }

    /// What one lead has or knows says nothing about the other one.
    static func leadsOfOneThread() async {
        let archive = { (w: World) in w.sql("UPDATE orchestration_v2_projection_threads SET archived_at='x' WHERE thread_id='lead'") }
        for (note, end) in [("cancelled", { $0.finish("task-r1", "cancelled") }), ("completed", { $0.finish("task-r1") }), ("archived", archive)] as [(String, (World) -> Void)] {
            var w = twoLeads()
            await w.scan([])
            expect(w.mac.banners.map(\.notice.thread) == ["Title of lead"], "\(note): \(w.mac.banners)")
            end(w)
            await w.pass(15) { [] }
            expect(w.mac.titles == ["Title of lead2"], "\(note) after it was shown: \(w.mac.titles)")
            await w.pass(600) { [] }
            expect(w.mac.banners.count == 2 && w.alerts.map(\.thread) == ["lead"], "\(note), later: \(w.mac.banners) \(w.alerts.map(\.thread))")
            w = twoLeads()
            w.duringSend = { [unowned w] in end(w) }
            await w.scan([])
            await w.pass(600) { [] }
            expect(w.mac.banners.map(\.notice.thread) == ["Title of lead2"] && w.alerts.map(\.thread) == ["lead"], "\(note) during the send: \(w.mac.banners)")
        }

        // T3 has no answer for the first lead, or cannot be asked. The other lead's empty answer does not count for it.
        let damage = { (w: World) in w.sql("UPDATE orchestration_v2_projection_subagents SET payload_json=json_set(payload_json,'$.remoteChild.runId',5) WHERE subagent_id='task-r1'") }
        for (note, change) in [("no answer", { $0.linkedFor["lead"] = .some(nil) }), ("a damaged run", damage)] as [(String, (World) -> Void)] {
            let w = twoLeads()
            await w.scan([])
            change(w)
            w.linkedFor["lead2"] = [:]
            await w.pass(600) { [] }
            expect(w.mac.screen.count == 1 && w.mac.calls.count == 1 && w.alerts.count == 1, "\(note): \(w.mac.screen)")
            w.linkedFor["lead"] = [:]
            w.sql("UPDATE orchestration_v2_projection_subagents SET payload_json=json_set(payload_json,'$.remoteChild.runId','r1') WHERE subagent_id='task-r1'")
            await w.pass(15) { [] }
            expect(w.mac.screen.isEmpty, "\(note), and then an answer")
        }
        // The other way round, the approval is the other lead's now.
        var w = twoLeads()
        await w.scan([])
        (w.linkedFor["lead"], w.linkedFor["lead2"]) = ([:], ["a1": w.clock])
        await w.pass(600) { [] }
        expect(w.mac.titles == ["Title of lead2"] && w.mac.banners.count == 2 && w.alerts.count == 1, "open for the other lead only: \(w.mac.titles) \(w.alerts.count)")

        // An answer about an earlier run is worth nothing, and it is worth nothing in the next sweep either.
        for gap in [0, 15, -5, -60] {
            w = twoLeads()
            await w.scan([])
            w.linked["wsl/r1"] = [:]
            w.duringAsk = { [unowned w] in
                w.duringAsk = {}
                w.sql("UPDATE orchestration_v2_projection_subagents SET payload_json=json_set(payload_json,'$.remoteChild.runId','r9') WHERE subagent_id='task-r1'")
            }
            w.clock += 15
            await w.scan([])
            w.linked = [:]
            w.clock += gap
            await w.scan([])
            expect(w.mac.screen.count == 1, "offline \(gap) seconds after an answer about an earlier run")
        }

        // A later reminder goes to the other lead. The notification about the first one does not fit any more.
        for (answer, titles) in [("refused", ["Title of lead", "Title of lead2"]), ("uncertain", ["Title of lead", "Title of lead2"]), ("steered", ["Title of lead"])] {
            for mode in [Mac.Mode.works, .silent] {
                w = twoLeads("refused")
                await w.scan([])
                w.finish("task-r1", "cancelled")
                (w.answer, w.mac.mode) = (answer, mode)
                w.clock += 130
                await w.scan([])
                w.mac.mode = .works
                await w.pass(900) { [] }
                expect(w.mac.banners.map(\.notice.thread) == titles && w.mac.screen.count == titles.count - 1, "then \(answer): \(w.mac.banners.map(\.notice.thread)) \(w.mac.screen)")
                expect(Set(w.alerts.dropFirst().map(\.thread)) == ["lead2"] && w.alerts.count == ["refused": 3, "uncertain": 2, "steered": 9][answer], "then \(answer): \(w.alerts.map(\.thread))")
            }
        }
    }

    /// Two leads of one thread again, in all combinations of answers, changes and times, and in random orders of four sweeps.
    /// The notification about a lead has to stay until that lead's assignment ends, or an answer for that lead, about the
    /// assignment as it still is, lacks the approval, or the approval is open for the other lead only. That one then has its
    /// own notification. Each lead has one at most.
    static func leadSequences() async {
        enum Answer: CaseIterable { case open, empty, none }
        enum Change: CaseIterable { case nothing, run, damage, cancel, archive, otherRun, otherCancel }
        struct Step { var first = Answer.open, second = Answer.open, change = Change.nothing, late = false, gap = 15 }
        struct Path { var duringSend = Change.nothing, steps: [Step] }
        var every: [Step] = []
        for first in Answer.allCases { for second in Answer.allCases { for change in Change.allCases { for late in [false, true] where change != .nothing || !late {
            for gap in [0, 15, -5] { every.append(Step(first: first, second: second, change: change, late: late, gap: gap)) }
        } } } }
        let ends = [Step(first: .none, second: .none, gap: 0), Step(), Step(first: .empty, second: .none), Step(first: .none, second: .empty, gap: -5)]
        var paths = every.flatMap { step in ends.map { Path(steps: [step, $0]) } }
        for change in Change.allCases { paths += every.filter { $0.gap == 15 }.map { Path(duringSend: change, steps: [$0]) } }
        for seed in seeds {
            var random = Random(state: seed)
            for _ in 0..<40 { paths.append(Path(duringSend: Change.allCases.randomElement(using: &random)!, steps: (0..<4).map { _ in every.randomElement(using: &random)! })) }
        }
        let shards = 8, all = paths
        let wrong = await withTaskGroup(of: [String].self) { group in
            for shard in 0..<shards {
                group.addTask {
                    let w = twoLeads()
                    var wrong: [String] = []
                    for index in stride(from: shard, to: all.count, by: shards) {
                        if let problem = await play(all[index], w) {
                            let steps = all[index].steps.map { "\($0.first)/\($0.second) \($0.change)\($0.late ? " late" : "") \($0.gap)" }
                            wrong.append("\(problem): \(all[index].duringSend) during the send, \(steps)")
                        }
                    }
                    return wrong
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
        for note in wrong.sorted().prefix(3) { print("  \(note)") }
        expect(wrong.isEmpty, "\(wrong.count) of \(all.count) wrong sequences with two leads")

        @Sendable func play(_ path: Path, _ w: World) async -> String? {
            try? FileManager.default.removeItem(at: w.state)
            w.sent = []; w.mac.calls = []; w.mac.banners = []; w.mac.screen = []
            w.sql("DELETE FROM orchestration_v2_projection_subagents WHERE origin='app_owned'; UPDATE orchestration_v2_projection_threads SET archived_at=NULL")
            w.clock += 1000
            w.assign("r1"); w.assign("r1", to: "lead2", task: "task-r2")
            // For each lead's assignment: whether it is open, whether its run can be read, and how often that run changed.
            var open = [true, true], readable = true, runs = [0, 0]
            func apply(_ change: Change) {
                let run = { (task: String, value: String) in
                    w.sql("UPDATE orchestration_v2_projection_subagents SET payload_json=json_set(payload_json,'$.remoteChild.runId',\(value)) WHERE subagent_id='\(task)'")
                }
                switch change {
                case .nothing: break
                case .run: runs[0] += 1; readable = true; run("task-r1", "'n\(runs[0])'")
                case .damage: readable = false; run("task-r1", "5")
                case .cancel: open[0] = false; w.finish("task-r1", "cancelled")
                case .archive: open[0] = false; w.sql("UPDATE orchestration_v2_projection_threads SET archived_at='x' WHERE thread_id='lead'")
                case .otherRun: runs[1] += 1; run("task-r2", "'m\(runs[1])'")
                case .otherCancel: open[1] = false; w.finish("task-r2", "cancelled")
                }
            }
            func answer(_ step: Answer) -> [String: Int]? { step == .none ? nil : step == .open ? ["a1": w.clock] : [:] }
            w.linkedFor = ["lead": ["a1": w.clock], "lead2": ["a1": w.clock]]
            w.duringSend = { apply(path.duringSend) }
            await w.scan([])
            w.duringSend = {}
            var shown: Int?, told: [Int] = []
            for (index, step) in ([nil] + path.steps.map(Optional.some)).enumerated() {
                // What each lead's answer proves: true for open, false for cleared, nil for nothing.
                var proof: [Bool?] = [true, true]
                if let step {
                    w.clock += step.gap
                    if !step.late { apply(step.change) }
                    w.linkedFor = ["lead": answer(step.first), "lead2": answer(step.second)]
                    let asked = [open[0] && readable, open[1]], before = runs
                    w.duringAsk = { [unowned w] in w.duringAsk = {}; if step.late { apply(step.change) } }
                    await w.scan([])
                    w.duringAsk = {}
                    for (lead, answer) in [step.first, step.second].enumerated() {
                        let same = runs[lead] == before[lead] && (lead == 1 || readable)
                        proof[lead] = !asked[lead] || answer == .none ? nil : answer == .open ? true : same ? false : nil
                    }
                }
                for lead in [0, 1] where !open[lead] { proof[lead] = false }
                let owner = proof.firstIndex(of: true)
                if let now = shown, owner.map({ $0 != now }) ?? (proof[now] == false) { shown = nil }
                if let owner, !told.contains(owner) { told.append(owner); shown = owner }
                let names = ["Title of lead", "Title of lead2"]
                if w.mac.titles != shown.map({ [names[$0]] }) ?? [] { return "sweep \(index): \(w.mac.titles) on screen" }
                if w.mac.banners.map(\.notice.thread) != told.map({ names[$0] }) { return "sweep \(index): \(w.mac.banners.count) banners" }
                // An unconfirmed message is never sent again, and not to the other lead either.
                if w.sent.map(\.thread) != ["lead"] { return "sweep \(index): sent to \(w.sent.map(\.thread))" }
            }
            return nil
        }
    }

    /// T3 moves the thread to another lead, or the lead is blocked, while the approval stays open or clears.
    static func leadChanges() async {
        /// T3 answers only for the lead that the thread belongs to now.
        func give(_ w: World, to lead: String?, open: Bool = true) {
            w.linkedFor = ["lead": Optional<[String: Int]>.none, "lead2": Optional<[String: Int]>.none]
            if let lead { w.linkedFor[lead] = .some(open ? ["a1": w.clock] : [:]) }
        }
        let blocks: [(note: String, block: (World, String) -> Void)] = [
            ("open request", { $0.request("b1", in: $1) }), ("failed run", { $0.run($1, is: "failed") }),
        ]

        // The approval stays open for more than a day. Then its assignment ends, and a follow-up starts one sweep later.
        for (answer, sends) in [("uncertain", 1), ("refused", 3)] {
            for day in [50_000, 90_000, 200_000] {
                let w = World()
                w.answer = answer
                w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
                await w.scan([]); await w.pass(600) { [] }
                w.clock += day
                await w.scan([])
                w.finish("task-r1", "cancelled")
                await w.pass(15) { [] }
                w.assign("r1", run: "r2", task: "task-r2", at: 0)
                await w.pass(600) { [] }
                expect(w.alerts.count == sends && w.mac.banners.count == 1, "\(answer), a follow-up after \(day): \(w.alerts.count) sends, \(w.mac.banners.count) banners")
            }
        }

        for (note, block) in blocks {
            // The approval clears while its lead is blocked. A machine that is only offline clears nothing.
            var w = World()
            w.answer = "uncertain"
            w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
            await w.scan([])
            block(w, "lead")
            w.linked = [:]
            await w.pass(300) { [] }
            expect(w.mac.screen.count == 1 && w.mac.calls.count == 1, "offline, and the lead has an \(note)")
            w.linked["wsl/r1"] = [:]
            await w.pass(15) { [] }
            expect(w.mac.screen.isEmpty, "cleared, and the lead has an \(note)")
            // The process ends during the send. Nothing is shown until an answer proves that the approval is still open.
            for stillOpen in [true, false] {
                w = World()
                var saved = Data()
                w.answer = "uncertain"
                w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
                w.duringSend = { [unowned w] in saved = try! Data(contentsOf: w.state) }
                w.mac.mode = .silent
                await w.scan([])
                try! saved.write(to: w.state)
                (w.duringSend, w.mac.mode, w.linked) = ({}, .works, [:])
                block(w, "lead")
                await w.pass(300) { [] }
                expect(w.mac.banners.isEmpty, "offline after a crash, and the lead has an \(note): \(w.mac.banners)")
                w.linked["wsl/r1"] = stillOpen ? ["a1": w.clock] : [:]
                await w.pass(300) { [] }
                expect(w.mac.banners.count == (stillOpen ? 1 : 0) && w.alerts.count == 1, "then open \(stillOpen), and the lead has an \(note): \(w.mac.banners)")
            }
        }

        // The thread goes to the other lead and back, again and again. Each lead has its notification once.
        for answer in ["refused", "unavailable", "uncertain"] {
            for (other, sends) in [(answer, answer == "uncertain" ? 1 : 3), ("steered", nil)] as [(String, Int?)] {
                let w = twoLeads(answer)
                for cycle in 0..<4 {
                    give(w, to: "lead"); w.answer = answer
                    await w.pass(cycle == 0 ? 15 : 150) { [] }
                    give(w, to: "lead2"); w.answer = other
                    await w.pass(150) { [] }
                }
                let titles = w.mac.banners.map(\.notice.thread), note = "\(answer) and \(other) in turns"
                expect(titles == ["Title of lead"] + (other == answer || answer == "uncertain" ? ["Title of lead2"] : []), "\(note): \(titles)")
                // A message that arrives starts a new series. Then there is one every two minutes in these 1050 seconds.
                expect(w.alerts.count == sends ?? (answer == "uncertain" ? 1 : 9), "\(note): \(w.alerts.count) sends")
                give(w, to: "lead2", open: false)
                await w.pass(15) { [] }
                expect(w.mac.screen.isEmpty, "\(note), and then cleared")
            }
        }

        // No message about this approval can go out any more. Then its lead stops, and the thread is the other lead's.
        let ends: [(note: String, end: (World) -> Void)] = [
            ("cancelled", { $0.finish("task-r1", "cancelled") }), ("interrupted", { $0.item("lead", "run_interrupt_request", "completed") }),
            ("archived", { $0.sql("UPDATE orchestration_v2_projection_threads SET archived_at='x' WHERE thread_id='lead'") }), ("moved", { _ in }),
        ]
        for (answer, sends) in [("refused", 3), ("unavailable", 3), ("uncertain", 1)] {
            for (note, end) in ends {
                for (block, apply) in blocks + [("turn", { _, _ in })] {
                    let w = twoLeads(answer), note = "\(answer), \(note), the other lead has an \(block)"
                    give(w, to: "lead")
                    await w.scan([]); await w.pass(600) { [] }
                    expect(w.mac.titles == ["Title of lead"] && w.alerts.count == sends, "\(note): \(w.mac.titles)")
                    end(w)
                    w.answer = "steered"
                    give(w, to: nil)
                    await w.pass(300) { [] }
                    // Nobody has proved yet whose approval it is, or that it is still open.
                    expect(w.mac.titles == (note.contains("moved") ? ["Title of lead"] : []) && w.mac.banners.count == 1, "\(note), offline: \(w.mac.titles)")
                    give(w, to: "lead2"); apply(w, "lead2")
                    await w.pass(15) { [] }
                    expect(w.mac.titles == ["Title of lead2"], "\(note), proved: \(w.mac.titles)")
                    await w.pass(1500) { [] }
                    expect(w.mac.banners.count == 2 && w.alerts.map(\.thread) == Array(repeating: "lead", count: sends), "\(note), later: \(w.alerts.map(\.thread))")
                    give(w, to: "lead2", open: false)
                    await w.pass(15) { [] }
                    expect(w.mac.screen.isEmpty, "\(note), cleared")
                }
            }
        }

        // A history from before the notification had its own lead names the lead of the message.
        for outcome in ["refused", "uncertain"] {
            let w = twoLeads(outcome)
            give(w, to: "lead")
            await w.scan([]); await w.pass(600) { [] }
            var old = try! JSONSerialization.jsonObject(with: Data(contentsOf: w.state)) as! [String: Any]
            old["incidents"] = (old["incidents"] as! [String: [String: Any]]).mapValues { incident in
                var incident = incident
                incident["notice"] = (incident["notice"] as? [String: Any])?.filter { ["id", "tried", "shown"].contains($0.key) }
                return incident
            }
            try! JSONSerialization.data(withJSONObject: old).write(to: w.state)
            await w.pass(150) { [] }
            expect(w.mac.banners.count == 1 && w.mac.titles == ["Title of lead"], "\(outcome), an older history: \(w.mac.banners)")
            for lead in ["lead2", "lead", "lead2"] { give(w, to: lead); await w.pass(150) { [] } }
            expect(w.mac.banners.map(\.notice.thread) == ["Title of lead", "Title of lead2"], "\(outcome), moves after an older history: \(w.mac.banners)")
        }

        // The list of earlier leads has an end.
        let w = twoLeads()
        give(w, to: "lead")
        await w.scan([])
        for index in 3...20 {
            w.thread("lead\(index)"); w.assign("r1", to: "lead\(index)", task: "task-r\(index)")
            w.finish("task-r\(index - 1)")
            w.linkedFor = Dictionary(uniqueKeysWithValues: (["lead", "lead2"] + (3...20).map { "lead\($0)" }).map { ($0, $0 == "lead\(index)" ? ["a1": w.clock] : nil) })
            await w.pass(15) { [] }
        }
        expect(w.mac.banners.count == 19 && w.mac.screen.count == 1 && w.alerts.count == 1, "many leads: \(w.mac.banners.count)")
        expect(w.saved.incidents.values.allSatisfy { $0.notice?.told?.count == Limit.told }, "the list: \(w.saved.incidents.values.map { $0.notice?.told?.count ?? 0 })")
    }

    /// T3 can also give a worker on this Mac to another lead while its approval is open.
    static func localMoves() async {
        let archive = { (w: World) in w.sql("UPDATE orchestration_v2_projection_threads SET archived_at='x' WHERE thread_id='lead'") }
        let blocks: [(note: String, block: (World) -> Void)] = [
            ("is free", { _ in }), ("has an open request", { $0.request("b1", in: "lead2") }), ("has a failed run", { $0.run("lead2", is: "failed") }),
        ]
        for (answer, sends) in [("uncertain", 1), ("refused", 3), ("unavailable", 3)] {
            for archived in [false, true] {
                for (note, block) in blocks {
                    for when in ["later", "during the send", "crash", "through none", "after the scan"] {
                        let w = twoLeads(answer), note = "\(answer), moved \(when), archived \(archived), the new lead \(note)"
                        w.sql("DELETE FROM orchestration_v2_projection_subagents WHERE origin='app_owned'")
                        w.request("a1")
                        var parent = "lead", saved: Data?
                        let rows = { [blocked(w, age: 60, ["parent": parent])] }
                        func move() { w.move("w1", to: "lead2"); if archived { archive(w) }; block(w) }
                        if sends > 1 { await w.scan(rows()); await w.pass(120, rows); w.clock += 120 }
                        if when == "during the send" || when == "crash" {
                            w.duringSend = { [unowned w] in
                                w.duringSend = {}
                                if when == "crash" { saved = try! Data(contentsOf: w.state) }
                                move()
                            }
                        }
                        if when == "crash" { w.mac.mode = .silent }
                        await w.scan(rows())
                        if let saved { try! saved.write(to: w.state) }
                        w.mac.mode = .works
                        let before = w.mac.banners.count
                        if when == "through none" {
                            w.move("w1", to: nil); parent = ""
                            await w.pass(30, rows)
                            expect(w.mac.screen.isEmpty, "\(note), without a lead: \(w.mac.titles)")
                        }
                        if !["during the send", "crash"].contains(when) { move() }
                        if when == "after the scan" {
                            await w.pass(15, rows)
                            expect(w.mac.screen.isEmpty && w.mac.banners.count == before, "\(note), an older scan: \(w.mac.titles)")
                        }
                        parent = "lead2"
                        w.answer = "steered"
                        await w.pass(15, rows)
                        // An unconfirmed message and three failed ones stay the last. A crash leaves the third one unconfirmed.
                        expect(w.mac.titles == ["Title of lead2"], "\(note): \(w.mac.titles)")
                        await w.pass(600, rows)
                        expect(w.mac.titles == ["Title of lead2"] && w.mac.banners.count <= 2, "\(note), later: \(w.mac.banners.map(\.notice.thread))")
                        expect(w.alerts.map(\.thread) == Array(repeating: "lead", count: sends), "\(note): \(w.alerts.map(\.thread))")
                        expect(!w.mac.banners.dropFirst(before).contains { $0.notice.thread == "Title of lead" }, "\(note), the earlier lead")
                        // It goes back. Nobody is told twice.
                        w.sql("UPDATE orchestration_v2_projection_threads SET archived_at=NULL")
                        w.move("w1", to: "lead"); parent = "lead"
                        await w.pass(300, rows)
                        let titles = w.mac.banners.map(\.notice.thread)
                        expect(Set(titles).count == titles.count && !w.mac.titles.contains("Title of lead2") && w.alerts.count == sends, "\(note), and back: \(titles)")
                        w.close("a1")
                        await w.pass(15, rows)
                        expect(w.mac.screen.isEmpty, "\(note), cleared")
                    }
                }
            }
        }
        // The scan saw the worker with the other lead, but it is back already. That proves nothing against its lead.
        let back = twoLeads()
        back.sql("DELETE FROM orchestration_v2_projection_subagents WHERE origin='app_owned'")
        back.request("a1")
        await back.scan([blocked(back)])
        back.move("w1", to: "lead2"); back.clock += 5; back.move("w1", to: "lead")
        for parent in ["lead2", "lead", "lead"] { await back.pass(15) { [blocked(back, age: 60, ["parent": parent])] } }
        expect(back.mac.titles == ["Title of lead"] && back.mac.calls.count == 1 && back.alerts.count == 1, "back before the delivery: \(back.mac.titles)")
        // With messages left, the new lead gets the next one, within the same limit.
        for (answer, next, threads) in [("refused", "steered", ["lead", "lead2", "lead2"]), ("refused", "refused", ["lead", "lead2", "lead2"]), ("steered", "steered", ["lead", "lead2", "lead2"])] {
            let w = twoLeads(answer)
            w.sql("DELETE FROM orchestration_v2_projection_subagents WHERE origin='app_owned'")
            w.request("a1")
            await w.scan([blocked(w)])
            w.move("w1", to: "lead2"); w.answer = next
            await w.pass(285) { [blocked(w, age: 60, ["parent": "lead2"])] }
            expect(w.alerts.map(\.thread) == threads, "\(answer), then \(next): \(w.alerts.map(\.thread))")
            expect(w.mac.titles == (next == "refused" ? ["Title of lead2"] : []), "\(answer), then \(next): \(w.mac.titles)")
        }
    }

    /// The record of an unconfirmed message, or of three failed ones, outlasts a gap between two assignments, no matter how
    /// long nobody could see the approval before that.
    static func longWaits() async {
        func started(_ answer: String) async -> World {
            let w = World()
            w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
            w.answer = answer == "crash" ? "uncertain" : answer
            var saved = Data()
            if answer == "crash" { w.duringSend = { [unowned w] in saved = try! Data(contentsOf: w.state) }; w.mac.mode = .silent }
            await w.scan([])
            if answer == "crash" { try! saved.write(to: w.state); w.duringSend = {}; w.mac.mode = .works } else { await w.pass(300) { [] } }
            return w
        }
        func gap(_ w: World, _ run: String) async {
            await w.pass(15) { [] }
            w.assign("r1", run: run, task: "task-\(run)", at: 0)
            w.linked["wsl/r1"] = ["a1": w.clock]
            await w.pass(600) { [] }
        }
        let table = "orchestration_v2_projection_subagents", threads = "orchestration_v2_projection_threads"
        for (answer, sends) in [("uncertain", 1), ("crash", 1), ("refused", 3), ("unavailable", 3)] {
            for asleep in [false, true] {
                func wait(_ w: World, _ seconds: Int) { if asleep { w.clock += seconds } else { w.awake(seconds) } }
                for note in ["offline", "archived lead", "damaged run", "T3 unreadable"] {
                    let w = await started(answer)
                    switch note {
                    case "archived lead": w.sql("UPDATE \(threads) SET archived_at='x' WHERE thread_id='lead'")
                    case "damaged run": w.sql("UPDATE \(table) SET payload_json=json_set(payload_json,'$.remoteChild.runId',5) WHERE subagent_id='task-r1'")
                    case "T3 unreadable": w.sql("ALTER TABLE \(table) RENAME TO hidden")
                    default: w.linked = [:]
                    }
                    for _ in 0..<3 { wait(w, 50_000); await w.scan([]) }
                    if note == "T3 unreadable" { w.sql("ALTER TABLE hidden RENAME TO \(table)") }
                    w.sql("UPDATE \(threads) SET archived_at=NULL")
                    w.finish("task-r1", "cancelled")
                    await gap(w, "r2")
                    expect(w.alerts.count == sends && w.mac.banners.count <= 1, "\(answer), \(note) for days, asleep \(asleep): \(w.alerts.count) sends, \(w.mac.banners.count) banners")
                }
            }
            // The assignment ends while this Mac sleeps. In the second round, no notification is left to keep the record.
            let w = await started(answer)
            for round in 1...3 {
                w.clock += 108_000
                w.finish("task-r\(round)", "cancelled")
                await gap(w, "r\(round + 1)")
                expect(w.alerts.count == sends && w.mac.banners.count <= 1, "\(answer), sleep \(round) into a gap: \(w.alerts.count) sends, \(w.mac.banners.count) banners")
            }
            // It does not stay for ever. Nights do not count, but days do.
            w.finish("task-r4")
            await w.pass(15) { [] }
            for _ in 0..<2 { w.clock += 57_600; await w.scan([]); w.awake(36_000); await w.scan([]) }
            expect(w.saved.incidents.count == 1, "\(answer), less than a day awake")
            for _ in 0..<2 { w.clock += 57_600; await w.scan([]); w.awake(36_000); await w.scan([]) }
            expect(w.saved.incidents.isEmpty, "\(answer), more than a day awake")
        }
        // The withdrawal alone keeps a record of an earlier version, which aged while the machine was offline.
        var w = await started("uncertain")
        var old = w.saved
        for key in old.incidents.keys { old.incidents[key]?.seen -= 108_000 }
        try! JSONEncoder().encode(old).write(to: w.state)
        w.finish("task-r1", "cancelled")
        await gap(w, "r2")
        expect(w.alerts.count == 1 && w.mac.banners.count == 1, "an aged record: \(w.alerts.count) sends")

        // Once T3 shows that nothing is open there, a record goes after a day, even if the assignment stays open.
        for answer in ["uncertain", "refused", "steered"] {
            for offline in [false, true] {
                w = await started(answer)
                w.linked["wsl/r1"] = [:]
                await w.pass(15) { [] }
                if offline { w.linked = [:] }
                w.awake(80_000)
                await w.scan([])
                expect(w.saved.incidents.count == 1, "\(answer), cleared for less than a day")
                w.awake(10_000)
                await w.scan([])
                expect(w.saved.incidents.isEmpty && w.mac.screen.isEmpty, "\(answer), cleared for a day, offline \(offline)")
            }
        }
        // T3 can leave one of several open approvals out of its answer. That does not prove that it cleared.
        w = await started("uncertain")
        w.linked["wsl/r1"] = ["a2": w.clock]
        for _ in 0..<3 { w.awake(50_000); await w.scan([]) }
        let sends = w.alerts.count
        w.linked["wsl/r1"] = ["a1": w.clock, "a2": w.clock]
        await w.pass(600) { [] }
        expect(sends == 2 && w.alerts.count == 2, "left out for days: \(w.alerts.count) sends")
        // It cleared for a moment only. After that, the record counts as open again.
        w = await started("uncertain")
        w.linked["wsl/r1"] = [:]
        await w.pass(15) { [] }
        w.linked["wsl/r1"] = ["a1": w.clock]
        await w.pass(15) { [] }
        w.linked = [:]
        for _ in 0..<3 { w.awake(50_000); await w.scan([]) }
        w.finish("task-r1", "cancelled")
        await gap(w, "r2")
        expect(w.alerts.count == 1 && w.mac.banners.count == 1, "open again, then offline for days: \(w.alerts.count) sends")
        // An empty answer for another lead proves nothing while the first lead still has its assignment. Here no notification
        // is left to keep the record, because that assignment ended once.
        w = twoLeads()
        w.linkedFor = ["lead": ["a1": w.clock], "lead2": Optional<[String: Int]>.none]
        await w.scan([])
        w.linkedFor["lead"] = Optional<[String: Int]>.none
        w.finish("task-r1")
        await w.pass(15) { [] }
        w.assign("r1", run: "r3", task: "task-r3", at: 0)
        w.linkedFor["lead2"] = [:]
        for _ in 0..<3 { w.awake(50_000); await w.scan([]) }
        w.linkedFor = ["lead": ["a1": w.clock], "lead2": Optional<[String: Int]>.none]
        await w.pass(300) { [] }
        expect(w.alerts.count == 1 && w.mac.banners.count == 1, "an empty answer for the other lead for days: \(w.alerts.count) sends")
        // Once the first lead's assignment has ended, that answer counts.
        for ended in [false, true] {
            w = twoLeads()
            w.linkedFor = ["lead": ["a1": w.clock], "lead2": Optional<[String: Int]>.none]
            await w.scan([])
            w.linkedFor = ["lead": Optional<[String: Int]>.none, "lead2": [:]]
            if ended { w.finish("task-r1") }
            for _ in 0..<3 { w.awake(50_000); await w.scan([]) }
            expect(w.saved.incidents.count == (ended ? 0 : 1), "only the other lead has an answer, ended \(ended): \(w.saved.incidents.count)")
        }
    }

    /// One approval, whose thread belongs to one lead at a time, as in T3, here or on a linked machine. Every order of two
    /// events after each start, every order of three after the limit, and random orders of eight. A quiet end follows in which
    /// everything works. Each rule follows from the requirements alone.
    static func ownerSequences() async {
        enum Step: String, CaseIterable {
            /// The thread goes to a lead. With `Only`, the other lead's assignment ends as well.
            case first, second, firstOnly, secondOnly
            case offline, clear, blocked, failed, refused, uncertain, steered, macSilent, macLate, macCrash, sendCrash
            /// The assignment ends, and a follow-up starts after this sweep. Here, the worker has no lead meanwhile.
            case pause
            /// This Mac sleeps for more than a day. Then the approval is open, or its machine is offline, or the assignment ended.
            case day, dayOffline, dayPause
            /// The worker goes to the other lead just after the scan, which still names the earlier one.
            case moved
            var offline: Bool { [.offline, .dayOffline].contains(self) }
            var pauses: Bool { [.pause, .dayPause].contains(self) }
            var sleeps: Bool { [.day, .dayOffline, .dayPause].contains(self) }
        }
        enum Start: String, CaseIterable { case refused, exhausted, uncertain, steered }
        var paths: [(linked: Bool, start: Start, path: [Step], gap: Int)] = []
        for linked in [true, false] {
            let steps = Step.allCases.filter { linked ? $0 != .moved : !$0.offline }
            for start in Start.allCases {
                for a in steps { for b in steps { for gap in [15, 130] where !linked || gap == 130 || !a.sleeps && !b.sleeps { paths.append((linked, start, [a, b], gap)) } } }
                for seed in seeds {
                    var random = Random(state: seed)
                    for index in 0..<5 { paths.append((linked, start, (0..<8).map { _ in steps.randomElement(using: &random)! }, index % 2 == 0 ? 15 : 130)) }
                }
            }
            // After the limit, T3 gets no more messages about this approval, so its answers change nothing.
            let quiet = steps.filter { ![.refused, .uncertain, .steered, .sendCrash, .failed, .macCrash].contains($0) && (linked || !$0.sleeps) }
            for a in quiet { for b in quiet { for c in quiet { paths.append((linked, .exhausted, [a, b, c], 130)) } } }
        }
        let shards = 12, all = paths
        let wrong = await withTaskGroup(of: [String].self) { group in
            for shard in 0..<shards {
                group.addTask {
                    let real = twoLeads(), twin = twoLeads()
                    var wrong: [String] = []
                    for index in stride(from: shard, to: all.count, by: shards) {
                        let (linked, start, path, gap) = all[index], problems = await play(linked, start, path, gap, real)
                        // The notification never changes what is sent to a thread. After the limit, nothing is sent at all.
                        var same = true
                        if start != .exhausted {
                            _ = await play(linked, start, path, gap, twin, mac: false)
                            same = real.sent.map { [$0.thread, "\($0.time - real.clock)"] } == twin.sent.map { [$0.thread, "\($0.time - twin.clock)"] }
                        }
                        if !problems.isEmpty || !same { wrong.append("linked \(linked), \(start), \(path.map(\.rawValue)), \(gap): \(problems) same sends \(same)") }
                    }
                    return wrong
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
        for note in wrong.sorted().prefix(3) { print("  \(note)") }
        expect(wrong.isEmpty, "\(wrong.count) of \(all.count) wrong sequences with one lead at a time")

        @Sendable func play(_ linked: Bool, _ start: Start, _ path: [Step], _ gap: Int, _ w: World, mac: Bool = true) async -> [String] {
            try? FileManager.default.removeItem(at: w.state)
            w.sent = []; w.mac.calls = []; w.mac.banners = []; w.mac.screen = []
            w.sql("DELETE FROM orchestration_v2_projection_subagents WHERE origin='app_owned'; DELETE FROM orchestration_v2_projection_runtime_requests; DELETE FROM orchestration_v2_projection_turn_items WHERE type='approval_request'")
            w.clock += 1000
            w.sql("UPDATE orchestration_v2_projection_threads SET archived_at=NULL")
            var owner = "lead", tasks = ["lead": "t1", "lead2": "t2"], count = 2, open = true, problems: [String] = []
            if linked { for (lead, task) in tasks { w.assign("r1", to: lead, task: task) } } else { w.move("w1", to: owner); w.request("a1") }
            func follow(_ lead: String) {
                count += 1
                tasks[lead] = "t\(count)"
                w.assign("r1", to: lead, run: "r\(count)", task: "t\(count)", at: 0)
            }
            // What T3 said about each message, and for how many leads a notification can have gone unconfirmed.
            var outcomes: [String] = [], answer = start == .exhausted ? "refused" : start.rawValue, unconfirmed = 0
            let begin: [Step?] = Array(repeating: nil, count: start == .exhausted ? 3 : 1)
            for (index, step) in (begin + path.map(Optional.some) + [nil, nil, nil, nil]).enumerated() {
                let steady = index < begin.count || index >= begin.count + path.count, before = owner
                w.clock += index == 0 ? 0 : step?.sleeps == true ? 90_000 : steady ? 130 : gap
                switch step {
                case .first, .firstOnly: owner = "lead"
                case .second, .secondOnly: owner = "lead2"
                case .moved: owner = owner == "lead" ? "lead2" : "lead"
                case .clear: open = false; if !linked { w.close("a1") }
                case .refused, .uncertain, .steered: answer = step!.rawValue
                case .blocked: w.request("b\(index)-\(w.clock)", in: owner)
                case .failed: w.run(owner, is: "failed")
                default: break
                }
                let other = owner == "lead" ? "lead2" : "lead", only = [.firstOnly, .secondOnly].contains(step), pauses = step?.pauses == true
                let archive = { (lead: String, time: String) in w.sql("UPDATE orchestration_v2_projection_threads SET archived_at=\(time) WHERE thread_id='\(lead)'") }
                if linked {
                    if tasks[owner] == nil { follow(owner) }
                    if only, let task = tasks[other] { w.finish(task); tasks[other] = nil }
                    if pauses { w.finish(tasks[owner]!); tasks[owner] = nil }
                } else {
                    if owner != before { archive(owner, "NULL"); w.move("w1", to: owner) }
                    if only { archive(other, "'x'") }
                    if pauses { w.move("w1", to: nil) }
                }
                let online = step?.offline != true && !pauses && step != .moved
                w.linkedFor = ["lead": Optional<[String: Int]>.none, "lead2": Optional<[String: Int]>.none]
                if online { w.linkedFor[owner] = .some(open ? ["a1": w.clock] : [:]) }
                w.answer = answer
                w.mac.mode = !mac || [.macSilent, .sendCrash].contains(step) ? .silent : [.macLate, .macCrash].contains(step) ? .late : .works
                var saved: Data?
                w.duringSend = { if step == .sendCrash { saved = try! Data(contentsOf: w.state) } }
                w.mac.during = { if step == .macCrash { saved = try! Data(contentsOf: w.state) } }
                let sends = w.sent.count, banners = w.mac.banners.count, screen = w.mac.screen
                let valid = FileManager.default.fileExists(atPath: w.state.path) ? Set(w.saved.incidents.values.compactMap(\.notice?.id)) : []
                await w.scan(linked ? [] : [blocked(w, age: 60, ["parent": pauses ? "" : step == .moved ? before : owner])])
                if let saved { try! saved.write(to: w.state) }
                let name = "Title of \(owner)"
                for message in w.sent.dropFirst(sends) {
                    if message.thread != owner || !open || !online || [.blocked, .failed].contains(step) { problems.append("\(index): sent to \(message.thread)") }
                    if outcomes.last == "uncertain" || outcomes.suffix(3) == ["refused", "refused", "refused"] { problems.append("\(index): sent after \(outcomes)") }
                    outcomes.append(step == .sendCrash ? "uncertain" : answer)
                }
                for banner in w.mac.banners.dropFirst(banners) {
                    if banner.notice.thread != name || !open || !online { problems.append("\(index): a banner for \(banner.notice.thread)") }
                    if outcomes.last == "steered" { problems.append("\(index): a banner although the lead knows") }
                    if w.mac.mode == .late { unconfirmed += 1 }
                }
                // While the approval is this lead's, only the end of its assignment takes a good notification away.
                let good = screen.intersection(valid).filter { id in w.mac.banners.contains { $0.notice.id == id && $0.notice.thread == name } }
                if open, owner == before, !pauses, !w.mac.screen.isSuperset(of: good) { problems.append("\(index): a good one is gone") }
                // A machine that is offline proves nothing about the approval.
                if step?.offline == true, mac, !w.mac.screen.isSuperset(of: screen.intersection(valid)) { problems.append("\(index): gone while offline") }
                if pauses { if linked { follow(owner) } else { w.move("w1", to: owner) } }
                if step == .blocked { w.sql("DELETE FROM orchestration_v2_projection_runtime_requests WHERE thread_id<>'w1'; DELETE FROM orchestration_v2_projection_turn_items WHERE type='approval_request' AND thread_id<>'w1'") }
                if step == .failed { w.run(owner, is: "running") }
            }
            guard mac else { return problems }
            let titles = w.mac.banners.map(\.notice.thread), name = "Title of \(owner)"
            if titles.count > Set(titles).count + unconfirmed { problems.append("repeated: \(titles)") }
            if open {
                let knows = outcomes.last == "steered" && w.sent.last?.thread == owner
                if !knows, !titles.contains(name) { problems.append("nobody was told about \(owner): \(titles)") }
                if !w.mac.titles.allSatisfy({ $0 == name }) { problems.append("on screen: \(w.mac.titles) instead of \(owner)") }
            } else if !w.mac.screen.isEmpty { problems.append("a notification outlived its approval") }
            return problems
        }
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
        enum Step: String, CaseIterable {
            case delivered, refused, unconfirmed, close, second, sendCrash, macSilent, macLate, macCrash, offline
            /// An approval clears, and in the same sweep the app fails, or this process ends, or the machine goes offline.
            case closeSilent, closeLate, closeCrash, closeOffline
            /// The assignment gets another run while its machine is asked.
            case newRun
            var closes: Bool { [.close, .closeSilent, .closeLate, .closeCrash, .closeOffline].contains(self) }
            var offline: Bool { [.offline, .closeOffline].contains(self) }
        }
        /// Where the approvals are. With `both`, the first one is on a linked machine and the second one here, open from the start.
        enum Place: String, CaseIterable { case here, linked, both }
        var paths: [(place: Place, path: [Step])] = []
        for place in Place.allCases {
            let steps = Step.allCases.filter { (place != .here || !$0.offline && $0 != .newRun) && (place != .both || $0 != .second) }
            // Nothing is on screen yet when the first approval clears in the first step.
            for a in steps where !a.closes { for b in steps { for c in steps { paths.append((place, [a, b, c])) } } }
            for seed in seeds {
                var random = Random(state: seed)
                for _ in 0..<20 { paths.append((place, (0..<8).map { _ in steps.randomElement(using: &random)! })) }
            }
        }
        // The history has hashes for linked approvals. One that is alone shows which one is its own.
        var names: [String: String] = [:]
        for id in ["a1", "a2"] {
            let w = World()
            w.assign("r1"); w.linked["wsl/r1"] = [id: w.clock]
            await w.scan([])
            for key in w.saved.incidents.keys { names[key] = id }
        }
        let shards = 8, all = paths, ids = names
        let wrong = await withTaskGroup(of: [String].self) { group in
            for shard in 0..<shards {
                group.addTask {
                    var wrong: [String] = []
                    for place in Place.allCases {
                        let real = World(), twin = World()
                        for w in [real, twin] where place != .here { w.assign("r1") }
                        for index in stride(from: shard, to: all.count, by: shards) where all[index].place == place {
                            let path = all[index].path, problems = await play(path, real, place), sends = real.sent.map { $0.time - real.clock }
                            _ = await play(path, twin, place, mac: false)
                            // The notification never changes what is sent to a thread.
                            let same = sends == twin.sent.map { $0.time - twin.clock }
                            if !problems.isEmpty || !same { wrong.append("\(place), \(path.map(\.rawValue)): \(problems) same sends \(same)") }
                        }
                    }
                    return wrong
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
        for note in wrong.sorted().prefix(3) { print("  \(note)") }
        expect(wrong.isEmpty, "\(wrong.count) of \(all.count) wrong notification sequences")

        @Sendable func play(_ path: [Step], _ w: World, _ place: Place, mac: Bool = true) async -> [String] {
            try? FileManager.default.removeItem(at: w.state)
            w.sent = []; w.mac.calls = []; w.mac.banners = []; w.mac.screen = []
            w.sql("DELETE FROM orchestration_v2_projection_runtime_requests; DELETE FROM orchestration_v2_projection_turn_items WHERE type='approval_request'")
            w.clock += 1000
            // The facts: the open approvals, and for each one whether its latest message is known to have arrived.
            var open: [String: Int] = [:], known: [String: Bool] = [:], problems: [String] = [], all = 1
            // The linked approvals that cleared while their machine was offline. Nobody can know that yet.
            var unseen: Set<String> = []
            func isLinked(_ id: String) -> Bool { place == .linked || place == .both && id == "a1" }
            func begin(_ id: String) { open[id] = w.clock; if !isLinked(id) { w.request(id, in: id == "a1" ? "w1" : "w2") } }
            begin("a1")
            if place == .both { all = 2; begin("a2") }
            for (index, step) in (path.map(Optional.some) + [nil, nil, nil]).enumerated() {
                if step?.closes == true, let id = open.keys.sorted().first {
                    open[id] = nil
                    if isLinked(id) { unseen.insert(id) } else { w.close(id) }
                }
                if step == .second, all == 1 { all = 2; begin("a2") }
                // A machine that goes offline as the last step stays offline.
                let offline = step?.offline == true || step == nil && path.last == .closeOffline
                w.linked["wsl/r1"] = offline ? nil : open.filter { isLinked($0.key) }
                if !offline, step != .newRun { unseen = [] }
                w.duringAsk = { [unowned w] in
                    w.duringAsk = {}
                    guard step == .newRun else { return }
                    w.sql("UPDATE orchestration_v2_projection_subagents SET payload_json=json_set(payload_json,'$.remoteChild.runId','r\(w.clock)') WHERE origin='app_owned'")
                }
                // At the end, a send would be confirmed only if the last step of the path was.
                w.answer = step == .delivered ? "steered" : step == .refused ? "refused" : step == nil && path.last == .delivered ? "steered" : "uncertain"
                w.mac.mode = !mac || [.macSilent, .sendCrash, .closeSilent].contains(step) ? .silent
                    : [.macLate, .macCrash, .closeLate, .closeCrash].contains(step) ? .late : .works
                var saved: Data?
                w.duringSend = { if step == .sendCrash { saved = try! Data(contentsOf: w.state) } }
                w.mac.during = { if [.macCrash, .closeCrash].contains(step) { saved = try! Data(contentsOf: w.state) } }
                let sends = w.sent.count, banners = w.mac.banners.count, before = known
                await w.scan(place == .linked ? [] : [blocked(w), blocked(w, "w2")])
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
            if open.isEmpty, unseen.isEmpty, !w.mac.screen.isEmpty { problems.append("a notification outlived its approval") }
            // Every open approval that its lead may not know about is on screen in the end.
            let unsure = state.filter { known[$0.key] == false }
            let hidden = unsure.filter { key, incident in
                isOpen(key) && !(incident.notice?.id.map(w.mac.screen.contains) ?? false)
            }
            if !hidden.isEmpty { problems.append("hidden: \(hidden.keys)") }
            return problems

            /// Nobody can know that about a machine that is offline to the end.
            func isOpen(_ key: String) -> Bool {
                guard let id = ids[key] else { return open[String(key.dropLast("|approval".count))] != nil }
                return open[id] != nil && path.last != .closeOffline
            }
        }
    }
}
