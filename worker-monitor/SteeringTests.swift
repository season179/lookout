import Foundation
import SQLite3

// Synthetic tests of the delivery policy. A fake sender records messages. No T3 server, login or real database.

var failures = 0, checks = 0
private let counting = NSLock()
func expect(_ ok: Bool, _ note: String = "", line: Int = #line) {
    counting.withLock {
        checks += 1
        if !ok { failures += 1; print("FAIL line \(line): \(note)") }
    }
}

/// `after` is the completed run that a new turn must directly follow. With `workers`, an open assignment does not hold it back.
struct Sent: Equatable { let thread: String, run: String?, after: String?, workers: Bool, text: String, request: String, time: Int }

/// A synthetic T3 database, a scan report and a clock.
final class World {
    let folder = FileManager.default.temporaryDirectory.appending(path: "steering-\(UUID().uuidString)")
    var clock = 1_800_000_000
    var sent: [Sent] = []
    var answer = "steered"
    var duringSend: () -> Void = {}
    /// Shows notifications about approvals that a lead may not know about.
    let mac = Mac()
    /// Runs each time that a delivery reads the clock.
    var onClock: () -> Void = {}
    /// The open approvals that linked machines report, by "machine/thread". A missing entry is a machine that cannot be read.
    var linked: [String: [String: Int]] = [:]
    /// What linked machines show about a worker's progress, by "machine/thread".
    var doing: [String: RemoteActivity] = [:]
    /// The same from further back, for the second look. A missing entry shows no more than `doing`.
    var deeper: [String: RemoteActivity] = [:]
    /// Linked workers whose machine answers the first look, but not the second one.
    var deaf: Set<String> = []
    /// What T3 answers when it is asked for one of these leads, instead of `linked`.
    var linkedFor: [String: [String: Int]?] = [:]
    /// Linked workers whose machine never answers.
    var silent: Set<String> = []
    /// Runs while a linked machine is asked, after T3's assignments were read.
    var duringAsk: () -> Void = {}
    /// The same for the second look before a message about progress.
    var duringConfirm: () -> Void = {}
    var remoteTime = Duration.seconds(6), confirmTime = Duration.seconds(5)
    private(set) var asked: [String] = [], confirmed: [String] = [], askedRuns: [String: [String]] = [:], askedKnown: [String: [String]] = [:], mostAtOnce = 0
    private var asking = 0, watched = false
    private let lock = NSLock()
    private var db: OpaquePointer?, requests = 0

    init() {
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        sqlite3_open(database, &db)
        sql("""
            PRAGMA journal_mode=WAL; PRAGMA synchronous=OFF;
            CREATE TABLE orchestration_v2_projection_threads(thread_id TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_runs(run_id TEXT, thread_id TEXT, ordinal INTEGER, status TEXT, payload_json TEXT DEFAULT '{}', completed_at TEXT);
            CREATE TABLE orchestration_v2_projection_turn_items(thread_id TEXT, run_id TEXT, type TEXT, status TEXT, updated_at TEXT,
              payload_json TEXT NOT NULL DEFAULT '{}', turn_item_id TEXT, ordinal INTEGER);
            CREATE TABLE orchestration_v2_projection_runtime_requests(runtime_request_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, node_id TEXT NOT NULL,
              provider_turn_id TEXT, kind TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL, resolved_at TEXT, payload_json TEXT NOT NULL);
            CREATE TABLE orchestration_v2_projection_messages(thread_id TEXT, role TEXT, created_at TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_subagents(thread_id TEXT, child_thread_id TEXT, status TEXT, started_at TEXT,
              completed_at TEXT, updated_at TEXT, completion_delivery_state TEXT);
            CREATE TABLE orchestration_v2_projection_provider_threads(provider_thread_id TEXT, thread_id TEXT, last_run_ordinal INTEGER,
              payload_json TEXT, updated_at TEXT);
            """)
        thread("lead")
        for worker in ["w1", "w2", "w3"] { thread(worker, under: "lead") }
    }

    deinit { sqlite3_close(db); try? FileManager.default.removeItem(at: folder) }

    var database: String { folder.appending(path: "t3.sqlite").path }
    var latest: URL { folder.appending(path: "latest.json") }
    var state: URL { folder.appending(path: "steering.json") }
    var saved: State { try! JSONDecoder().decode(State.self, from: Data(contentsOf: state)) }
    var report: [[String: Any]] { try! JSONSerialization.jsonObject(with: Data(contentsOf: latest)) as! [[String: Any]] }
    /// Empty when there is no such message, so that a missing send fails a check instead of the process.
    func text(_ index: Int = 0) -> String { sent.indices.contains(index) ? sent[index].text : "" }
    func status(_ index: Int = 0) -> String { report[index]["delivery"] as? String ?? "missing" }
    func advice(_ index: Int = 0) -> String { report[index]["advice"] as! String }

    func sql(_ text: String) {
        let result = sqlite3_exec(db, text, nil, nil, nil)
        precondition(result == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    func iso(_ offset: Int = 0) -> String {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.string(from: Date(timeIntervalSince1970: TimeInterval(clock + offset)))
    }

    /// A thread with one running run, one old open command and, for a worker, an active task.
    func thread(_ id: String, under lead: String? = nil, root: String = "lead") {
        let lineage = lead.map { #"{"lineage":{"parentThreadId":"\#($0)","relationshipToParent":"subagent","rootThreadId":"\#(root)"}}"# } ?? #"{"lineage":{"parentThreadId":null}}"#
        sql("""
            INSERT INTO orchestration_v2_projection_threads VALUES('\(id)',NULL,NULL,'\(lineage)');
            INSERT INTO orchestration_v2_projection_runs VALUES('\(id)-r1','\(id)',1,'running','{"startedAt":"\(iso(-1000))"}',NULL);
            """)
        item(id, "command_execution", "running", at: -900)
        if let lead {
            sql("INSERT INTO orchestration_v2_projection_subagents VALUES('\(lead)','\(id)','running','\(iso(-1000))',NULL,'\(iso(-1000))',NULL)")
        }
    }

    func item(_ thread: String, _ type: String, _ status: String, at offset: Int = 0) {
        sql("INSERT INTO orchestration_v2_projection_turn_items(thread_id,run_id,type,status,updated_at) VALUES('\(thread)','\(thread)-r1','\(type)','\(status)','\(iso(offset))')")
    }

    func say(_ thread: String, _ text: String, by author: String = "user", via source: String = "web", at offset: Int = 0) {
        sql("""
            INSERT INTO orchestration_v2_projection_messages VALUES('\(thread)','user','\(iso(offset))',
              json_object('createdBy','\(author)','creationSource','\(source)','text','\(text)'))
            """)
    }

    /// A pending request as T3 0.1.17 stores it: a request row, and a waiting item that names it. Private text is a canary.
    func request(_ id: String, in thread: String = "w1", kind: String = "command", type: String = "approval_request", run: String? = nil, at offset: Int = 0) {
        requests += 1
        sql("""
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES('\(id)','\(thread)','node-\(id)','turn-\(thread)','\(kind)','pending','\(iso(offset))',NULL,
              json_object('id','\(id)','kind','\(kind)','status','pending','createdAt','\(iso(offset))'));
            INSERT INTO orchestration_v2_projection_turn_items(thread_id,run_id,type,status,updated_at,payload_json,turn_item_id,ordinal)
              VALUES('\(thread)','\(run ?? thread + "-r1")','\(type)','waiting','\(iso(offset))',
              json_object('id','item-\(id)','type','\(type)','status','waiting','title','CANARY title','startedAt','\(iso(offset))','updatedAt','\(iso(offset))',
                'requestId','\(id)','requestKind','\(kind)','prompt','CANARY prompt'),'item-\(id)',\(1000 + requests));
            """)
    }

    func question(_ id: String, in thread: String = "w1", at offset: Int = 0) {
        request(id, in: thread, kind: "user-input", type: "user_input_request", at: offset)
    }

    /// An open assignment on a linked machine as T3 0.1.18 stores it. This Mac has no thread for the worker.
    func assign(_ worker: String, to lead: String = "lead", on machine: String = "wsl", run: String? = "r1", status: String = "running",
                task: String? = nil, at offset: Int = -600) {
        if !watched {
            watched = true
            for column in ["subagent_id TEXT", "origin TEXT", "payload_json TEXT"] {
                sql("ALTER TABLE orchestration_v2_projection_subagents ADD COLUMN \(column)")
            }
        }
        sql("""
            INSERT INTO orchestration_v2_projection_subagents(subagent_id,thread_id,origin,status,started_at,updated_at,payload_json)
              VALUES('\(task ?? "task-\(worker)")','\(lead)','app_owned','\(status)','\(iso(offset))','\(iso(offset))',
              json_object('status','\(status)','result',NULL,'title','CANARY title','prompt','CANARY prompt','remoteChild',
                json_object('environmentId','\(machine)','threadId','\(worker)','label','CANARY label','title','CANARY title','runId',\(run.map { "'\($0)'" } ?? "NULL"))))
            """)
    }

    /// A run with its times, as T3 0.1.18 stores them. A run that never started, or did not end, has null there.
    func turn(_ thread: String, _ ordinal: Int, _ status: String, started: Int? = nil, completed: Int? = nil) {
        let times = [started, completed].map { $0.map { "'\(iso($0))'" } ?? "NULL" }
        sql("""
            DELETE FROM orchestration_v2_projection_runs WHERE run_id='\(thread)-r\(ordinal)';
            INSERT INTO orchestration_v2_projection_runs(run_id,thread_id,ordinal,status,payload_json) VALUES('\(thread)-r\(ordinal)','\(thread)',\(ordinal),'\(status)',
              json_object('status','\(status)','startedAt',\(times[0]),'completedAt',\(times[1])));
            """)
    }

    /// T3 has the result of an assignment, or its lead cancelled it.
    func finish(_ task: String, _ status: String = "completed") {
        sql("""
            UPDATE orchestration_v2_projection_subagents SET status='\(status)',completed_at='\(iso())',
              payload_json=json_set(payload_json,'$.result','CANARY result','$.status','\(status)') WHERE subagent_id='\(task)'
            """)
    }

    private func ask(_ worker: RemoteWorker, again: Bool) async -> RemoteReading? {
        let key = "\(worker.environment)/\(worker.thread)"
        let waits = lock.withLock {
            if again { confirmed.append(key) } else { asked.append(key) }
            askedRuns[key] = worker.runs
            askedKnown[key] = worker.known
            asking += 1
            mostAtOnce = max(mostAtOnce, asking)
            if again { duringConfirm() } else { duringAsk() }
            return silent.contains(key)
        }
        defer { lock.withLock { asking -= 1 } }
        if let answer = linkedFor[worker.lead] { return answer.map { RemoteReading(approvals: $0) } }
        if waits { try? await Task.sleep(for: .seconds(60)); return nil }
        return lock.withLock {
            if again { return deaf.contains(key) ? nil : doing[key].map { RemoteReading(activity: deeper[key] ?? $0) } }
            return linked[key] == nil && doing[key] == nil ? nil : RemoteReading(approvals: linked[key], activity: doing[key])
        }
    }

    /// The user or T3 closes a request.
    func close(_ id: String, _ status: String = "resolved") {
        sql("""
            UPDATE orchestration_v2_projection_runtime_requests SET status='\(status)',resolved_at='\(iso())',
              payload_json=json_set(payload_json,'$.status','\(status)','$.resolvedAt','\(iso())') WHERE runtime_request_id='\(id)';
            UPDATE orchestration_v2_projection_turn_items SET status='\(status == "resolved" ? "completed" : status)',updated_at='\(iso())'
              WHERE turn_item_id='item-\(id)';
            """)
    }

    /// T3 gives a worker on this Mac to another lead, or to none. The earlier lead's task ends.
    func move(_ worker: String, to lead: String?) {
        let lineage = lead.map { #"{"parentThreadId":"\#($0)","relationshipToParent":"subagent","rootThreadId":"\#($0)"}"# } ?? #"{"parentThreadId":null}"#
        sql("""
            UPDATE orchestration_v2_projection_subagents SET status='cancelled',completed_at='\(iso())' WHERE child_thread_id='\(worker)';
            UPDATE orchestration_v2_projection_threads SET payload_json=json_set(payload_json,'$.lineage',json('\(lineage)')) WHERE thread_id='\(worker)'
            """)
        guard let lead else { return }
        sql("INSERT INTO orchestration_v2_projection_subagents(thread_id,child_thread_id,status,started_at,updated_at) VALUES('\(lead)','\(worker)','running','\(iso())','\(iso())')")
    }

    /// Time passes while Lookout runs, without a sweep for each 15 seconds. A plain change of the clock is a long sleep.
    func awake(_ seconds: Int) {
        clock += seconds
        var state = saved
        state.last = clock - 15
        try! JSONEncoder().encode(state).write(to: self.state)
    }

    /// Messages about an approval. No other message holds this word.
    var alerts: [Sent] { sent.filter { $0.text.localizedCaseInsensitiveContains("approval") } }

    func run(_ thread: String, is status: String) {
        sql("UPDATE orchestration_v2_projection_runs SET status='\(status)' WHERE thread_id='\(thread)'")
    }

    func task(_ worker: String, is status: String, _ delivery: String) {
        sql("""
            UPDATE orchestration_v2_projection_subagents SET status='\(status)',completed_at='\(iso(-60))',
              completion_delivery_state='\(delivery)' WHERE child_thread_id='\(worker)'
            """)
    }

    /// A report row for a signal that is due. Its title, advice and unknown text must never reach a message.
    func row(_ code: String, _ thread: String = "w1", _ extra: [String: Any] = [:]) -> [String: Any] {
        let judged = ["risk", "delegation", "review_scope", "enough", "scope", "overbuild", "repeated_overbuild", "investigate"].contains(code)
        var row: [String: Any] = [
            "id": thread, "parent": thread.hasPrefix("lead") ? "" : "lead", "run": "\(thread)-r1", "name": "CANARY title", "code": code,
            "advice": "CANARY advice.", "quiet": 400 + (Int(thread.suffix(1)) ?? 0) * 60, "pending": 1, "signal": judged ? "" : code,
            "observed": clock, "checked": clock - 30, "event": "e1", "revision": "v1", "approval_age": 90, "approvals": 3,
            "command_elapsed": 900, "baseline": 200, "cpu": "CANARY cpu", "source": "drex", "future": 0.1,
            "judgment": ["progress": "CANARY model", "seconds": 45, "confidence": 0.9]]
        row.merge(extra) { $1 }
        return row
    }

    /// One scan and one delivery in a fresh process, as launchd would run them.
    func scan(_ rows: [[String: Any]]) async {
        try! JSONSerialization.data(withJSONObject: rows).write(to: latest)
        do { try await deliver() } catch { expect(false, "delivery threw \(error)") }
    }

    func deliver() async throws {
        try await Steering(folder: folder, database: database, now: { self.onClock(); return self.clock }, send: { thread, run, after, text, request in
            self.sent.append(Sent(thread: thread, run: run, after: after?.run, workers: after?.workers ?? false, text: text, request: request, time: self.clock))
            self.duringSend()
            return self.answer
        }, look: { await self.ask($0, again: $1) }, remoteTime: remoteTime, confirmTime: confirmTime, notify: { self.mac.show($0, $1, at: self.clock) }).deliver()
    }

    /// Repeats a scan every 15 seconds.
    func pass(_ seconds: Int, _ rows: () -> [[String: Any]]) async {
        for _ in 0..<(seconds / 15) { clock += 15; await scan(rows()) }
    }
}

let leadFirst = ["waiting_input", "handoff", "reconcile", "background_missing", "background_slow", "quota", "not_started", "permissions", "duplicate", "risk", "delegation", "review_scope", "repeated_overbuild"]
/// Only an idle lead hears this, about its own open command.
let selfWake = "lead_command"
let workerFirst = ["enough", "scope", "overbuild", "repeat", "investigate", "check_command", "slow", "quiet"]

@main
struct SteeringTests {
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        if CommandLine.arguments.dropFirst().first == "notices" {
            await notices()
            finish()
        }
        if CommandLine.arguments.dropFirst().first == "owners" {
            await leadChanges()
            await localMoves()
            await longWaits()
            await ownerSequences()
            finish()
        }
        if CommandLine.arguments.dropFirst().first == "leads" {
            await idleLeads()
            await idleLeadSequences()
            finish()
        }
        if CommandLine.arguments.dropFirst().first == "approvals" {
            await approvals()
            await approvalRecovery()
            await approvalSequences()
            await linkedApprovals()
            await linkedRecovery()
            await linkedLimits()
            await withdrawnTurns()
            await unwatchedWorkers()
            await approvalSequences(linked: true)
            finish()
        }
        if CommandLine.arguments.dropFirst().first == "stalls" {
            await linkedStalls()
            finish()
        }
        await routes()
        await escalates()
        await backgroundWaits()
        await idleLeads()
        await idleLeadSequences()
        await repeats()
        await vetoes()
        await leads()
        await outcomes()
        await notices()
        await leadChanges()
        await localMoves()
        await longWaits()
        await ownerSequences()
        await approvals()
        await approvalRecovery()
        await approvalSequences()
        await linkedApprovals()
        await linkedRecovery()
        await linkedLimits()
        await withdrawnTurns()
        await unwatchedWorkers()
        await approvalSequences(linked: true)
        await linkedStalls()
        await pauses()
        await files()
        await largeTask()
        for seed in seeds { await simulate(seed) }
        finish()
    }

    /// Each of these has its own worlds, so they run side by side. The last ones measure real time and run alone.
    static func linkedStalls() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await stallReplay() }
            group.addTask { await stallSignals() }
            group.addTask { await stallProgress() }
            group.addTask { await stallWaits() }
            group.addTask { await stallDurations() }
            group.addTask { await stallRaces() }
            group.addTask { await stallRepeats() }
            group.addTask { await stallLimits() }
            group.addTask { await stallPages() }
            group.addTask { await stallEvidence() }
            group.addTask { await stallGaps() }
            group.addTask { await stallTurns() }
            group.addTask { await stallClocks() }
            group.addTask { await stallOldCommands() }
            group.addTask { await stallClockAfterMessage() }
            group.addTask { await stallLeads() }
            group.addTask { await stallsBesideApprovals() }
            group.addTask { await stallTaskList() }
            group.addTask { await stallEndOrder() }
            group.addTask { await stallListOnlyWait() }
            group.addTask { await stallReleaseClock() }
            for seed in seeds { group.addTask { await stallSplits(seed) } }
            for seed in seeds { group.addTask { await stallSequence(seed) } }
        }
        await stallTimeLimit()
    }

    static func finish() -> Never {
        print("\(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    static var seeds: [UInt64] {
        CommandLine.arguments.dropFirst().first.flatMap(UInt64.init).map { [$0] } ?? Array(1...16)
    }

    /// A signal is due: only its request may be open.
    static func world(for code: String) -> World {
        let w = World()
        if code == "waiting_input" { w.question("q1", at: -90) }
        if code == "reconcile" {
            w.sql("DELETE FROM orchestration_v2_projection_turn_items WHERE thread_id='w1'")
            w.run("w1", is: "failed")
        }
        if code == "background_slow" || code == "background_missing" {
            // The worker launched its work and asked T3 to wake it. Both steps are complete, and so is its run.
            w.sql("""
                DELETE FROM orchestration_v2_projection_turn_items WHERE thread_id='w1';
                INSERT INTO orchestration_v2_projection_turn_items(thread_id,run_id,type,status,updated_at,payload_json,turn_item_id,ordinal)
                  VALUES('w1','w1-r1','dynamic_tool','completed','\(w.iso(-3700))',
                  '{"toolName":"mcp__t3-code__t3_background_wait","input":{"taskIds":["b1"],"waiting":true},"completedAt":"\(w.iso(-3700))"}','wait-1',2);
                """)
            w.run("w1", is: "completed")
            w.sql("""
                UPDATE orchestration_v2_projection_runs SET payload_json=json_set(payload_json,'$.providerThreadId','pt-1'),completed_at='\(w.iso(-3700))' WHERE run_id='w1-r1';
                INSERT INTO orchestration_v2_projection_provider_threads VALUES('pt-1','w1',1,
                  '{"pendingBackgroundTasks":\(code == "background_slow" ? #"[{"taskId":"b1","kind":"command","awaited":true}]"# : "[]")}','\(w.iso(-3700))');
                """)
        }
        if code == "quota" || code == "not_started" {
            w.run("w1", is: "starting")
            w.sql("UPDATE orchestration_v2_projection_runs SET payload_json='{\"startedAt\":null}' WHERE thread_id='w1'")
        }
        return w
    }

    static func routes() async {
        expect(rules.map(\.code).sorted() == (leadFirst + workerFirst + [selfWake]).sorted(), "every code has one rule")
        for code in leadFirst + workerFirst {
            let w = world(for: code), target = leadFirst.contains(code) ? "lead" : "w1"
            await w.scan([w.row(code)])
            expect(w.sent.map(\.thread) == [target] && w.sent.first?.run == "\(target)-r1" && w.sent.first?.after == nil, "\(code) goes to \(target)")
            expect(w.status() == "steered", code)
            guard let text = w.sent.first?.text else { continue }
            expect(text.hasPrefix("[Lookout]\n") && text.contains("\nNext: ") && !text.contains("CANARY"), text)
            expect(text.contains(target == "w1" ? "- This run: " : "- Worker w1: "), text)
        }
        // A lead without a parent hears about its own work, unless only a person or its own lead could act.
        for code in leadFirst + workerFirst {
            let w = World(), alone = ["waiting_input", "handoff", "reconcile", "background_missing", "background_slow", "quota", "not_started"].contains(code)
            w.sql("DELETE FROM orchestration_v2_projection_subagents")
            await w.scan([w.row(code, "lead")])
            expect(w.sent.map(\.thread) == (alone ? [] : ["lead"]), "\(code) in a lead")
            expect(w.status() == (alone ? "held" : "steered"), code)
        }
        let w = World()
        await w.scan([w.row("slow", "w1", ["cpu": "active", "command_elapsed": 3725, "quiet": 130])])
        expect(w.text(0).contains("no visible activity for 2m 10s, 1 open command, running for 1h 2m, similar runs take about 3m 20s, the process is using CPU."), w.text(0))
        let asks = World()
        await asks.scan([asks.row("permissions")])
        expect(asks.text().contains("3 permission requests in the last 10 minutes."), asks.text())
        let lead = "thread:delegated-task:command%3Amcp%3A00000000-0000-4000-8000-000000000001%3Adelegate-task%3A01234567-89ab-4cde-8f01-23456789abcd"
        expect(shortID(lead) == "01234567" && shortID("a\nb;$(x) é") == "abx" && shortID("é") == "unknown", "short IDs")
    }

    /// A long background wait gives an idle lead one message, and never starts the worker.
    static func backgroundWaits() async {
        let w = world(for: "background_slow")
        w.run("lead", is: "completed")
        w.answer = "notified"
        var age = 3600 - 60
        let rows = { () -> [[String: Any]] in
            age += 15
            return [w.row(age < 3600 ? "" : "background_slow", "w1", ["background": true, "quiet": age, "pending": 0, "command_elapsed": 0, "source": "rule"])]
        }
        await w.pass(45, rows)
        expect(w.sent.isEmpty, "a healthy wait sends nothing")
        await w.pass(1800, rows)
        expect(w.sent.map(\.thread) == ["lead"] && w.sent.first?.run == nil && w.sent.first?.after == nil, "one check through the lead: \(w.sent)")
        expect(w.text().contains("- Worker w1: ") && !w.text().contains("CANARY"), w.text())
        // The wait clears and then looks lost. It is still the same wait.
        await w.pass(120) { [w.row("", "w1", ["background": true, "pending": 0])] }
        w.sql(#"UPDATE orchestration_v2_projection_provider_threads SET payload_json='{"pendingBackgroundTasks":[]}'"#)
        await w.pass(300) { [w.row("background_missing", "w1", ["background": true, "pending": 0, "event": "e2"])] }
        expect(w.sent.count == 1, "one check for each wait: \(w.sent.count)")
    }

    /// A lead that ended its turn 15 minutes ago and left a command open. Nothing else is due to wake it.
    static func idleLead() -> World {
        let w = World()
        w.sql("DELETE FROM orchestration_v2_projection_subagents")
        w.run("lead", is: "completed")
        w.answer = "notified"
        watched(w)
        return w
    }

    /// An earlier sweep just ran, and nothing suggests a pause since.
    static func watched(_ w: World) { try! JSONEncoder().encode(State(last: w.clock - 15)).write(to: w.state) }

    static func waiting(_ w: World, _ extra: [String: Any] = [:]) -> [String: Any] {
        w.row(selfWake, "lead", ["lead_wait": 1, "quiet": 900, "source": "rule"].merging(extra) { $1 })
    }

    static func idleLeads() async {
        // CPU use proves nothing: the command behind this rule was an endless loop.
        for cpu in ["active", "idle", "unknown"] {
            let w = idleLead()
            await w.scan([waiting(w, ["cpu": cpu, "command_elapsed": 938, "baseline": 0])])
            expect(w.sent.map(\.thread) == ["lead"] && w.sent.first?.run == nil && w.sent.first?.after == "lead-r1" && w.status() == "notified", "\(cpu): \(w.advice())")
            expect(w.text().contains("- This run: turn ended, no visible activity for 15m 0s, 1 open command, running for 15m 38s"), w.text())
            let text = w.text().lowercased()
            for part in ["can be a normal wait", "log, process or result", "leave it alone", "do not start a second copy", "do not stop, retry"] {
                expect(text.contains(part), "the message lacks '\(part)': \(text)")
            }
            expect(!text.contains("canary"), text)
        }

        // T3 changed after the scan, or the scan missed something.
        typealias Case = (note: String, change: (World) -> Void)
        let threads = "orchestration_v2_projection_threads", items = "orchestration_v2_projection_turn_items", lead = "WHERE thread_id='lead'"
        let newer = { (status: String) in { (w: World) in w.sql("INSERT INTO orchestration_v2_projection_runs(run_id,thread_id,ordinal,status) VALUES('lead-r2','lead',2,'\(status)')") } }
        let thread = { (key: String, value: String) in { (w: World) in w.sql("UPDATE \(threads) SET payload_json=json_set(payload_json,'$.\(key)',\(value)) \(lead)") } }
        // T3's list of background tasks for the lead's turn.
        let listed = { (tasks: String) in { (w: World) in w.sql("""
            UPDATE orchestration_v2_projection_runs SET payload_json=json_set(payload_json,'$.providerThreadId','pt-lead'),completed_at='\(w.iso(-900))' WHERE run_id='lead-r1';
            INSERT INTO orchestration_v2_projection_provider_threads VALUES('pt-lead','lead',1,'{"pendingBackgroundTasks":[\(tasks)]}','\(w.iso(-900))');
            """) } }
        let command = #"{"taskId":"b1","kind":"command","awaited":true}"#, signIn = #"{"taskId":"b2","kind":"command","awaited":true,"needsUserAction":true}"#
        let vetoes: [Case] = ["queued", "starting", "running", "waiting", "completed", "failed", "interrupted", "cancelled"].map { ("a newer \($0) run", newer($0)) }
            + ["running", "waiting", "failed", "interrupted", "cancelled", "rolled_back"].map { status in ("the run is \(status)", { $0.run("lead", is: status) }) } + [
            ("the user stopped the turn", { $0.item("lead", "run_interrupt_request", "completed", at: -950) }),
            ("the user stopped the command", { $0.item("lead", "run_interrupt_request", "completed", at: -30) }),
            ("the command finished now", { $0.sql("UPDATE \(items) SET status='completed',updated_at='\($0.iso())' \(lead)") }),
            ("the command finished earlier", { $0.sql("UPDATE \(items) SET status='completed' \(lead)") }),
            ("new output", { $0.sql("UPDATE \(items) SET updated_at='\($0.iso())' \(lead)") }),
            ("output that a slow scan missed", { $0.sql("UPDATE \(items) SET updated_at='\($0.iso(-30))' \(lead)") }),
            ("one of two commands finished", { $0.item("lead", "command_execution", "completed", at: -30) }),
            ("an open approval", { $0.request("a1", in: "lead", at: -950) }),
            ("an open question", { $0.question("q1", in: "lead", at: -950) }),
            ("work that waits for the user", listed(signIn)),
            ("a command beside work that waits for the user", listed("\(command),\(signIn)")),
            ("the user wrote", { $0.say("lead", "wait") }),
            ("another agent wrote", { $0.say("lead", "wait", by: "agent", via: "mcp") }),
            ("an open assignment", { $0.sql("INSERT INTO orchestration_v2_projection_subagents VALUES('lead','w1','running','x',NULL,'x',NULL)") }),
            ("an open assignment on a linked machine", { $0.assign("r1") }),
            ("settled", thread("settledOverride", "'settled'")),
            ("archived", { $0.sql("UPDATE \(threads) SET archived_at='x' \(lead)") }),
            ("deleted", { $0.sql("UPDATE \(threads) SET deleted_at='x' \(lead)") }),
            ("snoozed", { thread("snoozedUntil", "'\($0.iso(60))'")($0) }),
            ("now a worker", thread("lineage", "json('{\"parentThreadId\":\"w1\",\"relationshipToParent\":\"subagent\"}')")),
        ]
        let requests: [Case] = ["secret_request", "link_request"].flatMap { type -> [Case] in [
            ("an open \(type)", { $0.item("lead", type, "waiting", at: -950) }),
            ("a \(type) that closed a second ago", { $0.item("lead", type, "completed", at: -1) }),
            ("a \(type) that closed less than 15 minutes ago", { $0.item("lead", type, "cancelled", at: -890) }),
        ] }
        for (note, change) in vetoes + requests {
            let w = idleLead()
            change(w)
            await w.scan([waiting(w)])
            expect(w.sent.isEmpty && w.status() == "held", "\(note): \(w.advice())")
        }
        let harmless: [Case] = [
            ("kept active", thread("settledOverride", "'active'")),
            ("the snooze is over", { thread("snoozedUntil", "'\($0.iso(-60))'")($0) }),
            ("a finished worker", { $0.sql("INSERT INTO orchestration_v2_projection_subagents VALUES('lead','w1','completed','x','x','x','acknowledged')") }),
            ("Lookout's own message", { $0.say("lead", "[Lookout]\nx", via: "mcp") }),
            ("an ordinary command in T3's list", listed(command)),
            ("a secret request that closed before", { $0.item("lead", "secret_request", "completed", at: -950) }),
            ("a link request that closed before", { $0.item("lead", "link_request", "completed", at: -950) }),
        ]
        for (note, change) in harmless {
            let w = idleLead()
            change(w)
            await w.scan([waiting(w)])
            expect(w.sent.count == 1, "\(note): \(w.advice())")
        }
        // An open request needs the user. Lookout never wakes the lead for it, also if the request closed after the scan.
        for (kind, type) in [("command", "approval_request"), ("user-input", "user_input_request")] {
            for closed in [false, true] {
                let w = idleLead()
                w.request("a1", in: "lead", kind: kind, type: type, at: -950)
                if closed { w.close("a1") }
                for age in [30, 950] {
                    await w.scan([waiting(w, ["code": "waiting_input", "signal": "waiting_input", "approval_age": age])])
                    expect(w.sent.isEmpty && w.advice().hasSuffix("[Delivery: held, \(age < 60 ? "too early" : "needs you")]"), "\(type), closed \(closed): \(w.advice())")
                }
            }
        }
        // None of this changes what an active lead or a worker hears about its own work.
        for thread in ["lead", "w1"] {
            for code in ["quiet", "check_command"] {
                let w = World()
                w.sql("DELETE FROM orchestration_v2_projection_subagents WHERE child_thread_id<>'\(thread)'")
                for type in ["secret_request", "link_request"] { w.item(thread, type, "completed", at: -1) }
                w.sql("""
                    UPDATE orchestration_v2_projection_runs SET payload_json=json_set(payload_json,'$.providerThreadId','pt-1') WHERE run_id='\(thread)-r1';
                    INSERT INTO orchestration_v2_projection_provider_threads VALUES('pt-1','\(thread)',1,'{"pendingBackgroundTasks":[\(signIn)]}','\(w.iso())');
                    """)
                if thread == "lead" { w.sql("DELETE FROM orchestration_v2_projection_subagents") }
                await w.scan([w.row(code, thread)])
                expect(w.sent.map(\.run) == ["\(thread)-r1"], "\(code) in \(thread): \(w.advice())")
            }
        }
        // A worker never gets a turn this way, and neither does its lead.
        var w = idleLead()
        w.run("w1", is: "completed")
        await w.scan([w.row(selfWake, "w1", ["lead_wait": 1, "quiet": 900])])
        expect(w.sent.isEmpty, "a worker row: \(w.sent)")

        // One message for each run: after output, new instructions, a signal that clears, long sleep and restarts.
        for answer in ["notified", "uncertain", "surprise"] {
            w = idleLead()
            w.answer = answer
            await w.scan([waiting(w)])
            for hour in 1...30 {
                await w.pass(75) { [waiting(w, ["code": "", "quiet": 5, "event": "e\(hour)"])] }
                w.clock += 3600
                await w.pass(960) { [waiting(w, ["event": "e\(hour)", "revision": "v\(hour)"])] }
            }
            w.clock += 2 * Limit.keep
            await w.pass(960) { [waiting(w, ["event": "late"])] }
            expect(w.sent.count == 1, "\(answer): \(w.sent.count) messages for one run")
        }
        for answer in ["unavailable", "refused"] {
            w = idleLead()
            w.answer = answer
            await w.scan([waiting(w)])
            await w.pass(1800) { [waiting(w)] }
            expect(w.sent.map { $0.time - (w.sent.first?.time ?? 0) } == [0, 120, 240] && w.status() == answer, "\(answer): \(w.sent.map(\.time))")
        }

        // Time asleep does not count towards the 15 minutes.
        w = idleLead()
        await w.scan([waiting(w, ["code": "", "quiet": 300])])
        w.clock += 7200
        await w.scan([waiting(w, ["quiet": 7500])])
        await w.pass(885) { [waiting(w, ["quiet": 7500])] }
        expect(w.sent.isEmpty && w.advice().hasSuffix("[Delivery: held, after a pause]"), "asleep: \(w.advice())")
        await w.pass(15) { [waiting(w, ["quiet": 8400])] }
        expect(w.sent.count == 1, "awake for 15 minutes")
        // Without a history, a pause could have gone unseen.
        w = idleLead()
        try! FileManager.default.removeItem(at: w.state)
        await w.scan([waiting(w)])
        await w.pass(885) { [waiting(w)] }
        expect(w.sent.isEmpty, "a new history: \(w.sent.map(\.time))")
        await w.pass(15) { [waiting(w)] }
        expect(w.sent.count == 1, "15 minutes of history")

        // The row is no evidence about workers that went quiet at the same moment, whether it is due or not.
        for code in ["", selfWake] {
            w = World()
            w.thread("lead2")
            await w.scan([w.row("quiet", "w1", ["quiet": 401]), w.row("quiet", "w2", ["quiet": 402]), w.row(code, "lead2", ["lead_wait": 1, "quiet": 403])])
            expect(w.sent.map(\.thread) == ["w1", "w2"], "shared pause with '\(code)': \(w.sent.map(\.thread))")
        }
    }

    /// Every order of four events around the scan. Each event falls between a scan and its delivery, so the report is
    /// always one event behind T3. T3 never starts the turn that it confirmed, so only the history prevents a repeat.
    static func idleLeadSequences() async {
        enum Step: String, CaseIterable { case wait, quiet, sleep, output, finish, turn, assign, stop, ask, unconfirmed, refused, crash }
        let steps = Step.allCases, length = 4, shards = 8
        let count = (0..<length).reduce(1) { total, _ in total * steps.count }
        let results = await withTaskGroup(of: (wrong: [String], sent: Int).self) { group in
            for shard in 0..<shards {
                group.addTask {
                    let w = idleLead()
                    defer { try? FileManager.default.removeItem(at: w.folder) }
                    var wrong: [String] = [], sent = 0
                    for number in stride(from: shard, to: count, by: shards) {
                        var path: [Step] = [], rest = number
                        for _ in 0..<length { path.append(steps[rest % steps.count]); rest /= steps.count }
                        if let note = await sequence(path, w) { wrong.append(note) }
                        sent += w.sent.count
                        w.sent = []
                    }
                    return (wrong, sent)
                }
            }
            return await group.reduce(into: (wrong: [String](), sent: 0)) { $0.wrong += $1.wrong; $0.sent += $1.sent }
        }
        for note in results.wrong.sorted().prefix(3) { print("  \(note)") }
        expect(results.wrong.isEmpty && results.sent > 400, "\(results.wrong.count) wrong orders of \(count), \(results.sent) messages")

        /// What went wrong, or nil.
        @Sendable func sequence(_ path: [Step], _ w: World) async -> String? {
            // The requirements alone say when a message is due. Times count from the first scan.
            struct Tick { let time: Int, step: Step, listed: Bool, quiet: Int, asked: Bool }
            var active = -840, awake = -900, open = true, alone = true, asked = false
            var done = false, tries: [Int] = [], expected: [Int] = [], ticks: [Tick] = [], time = 0
            for step in path {
                if step == .sleep { time += 900; awake = time }
                var matters = [.wait, .quiet, .sleep].contains(step)
                for turn in 0...(step == .quiet ? 10 : 0) {
                    if turn > 0 { time += 90 }
                    let quiet = time - active
                    ticks.append(Tick(time: time, step: step, listed: open && alone, quiet: quiet, asked: asked))
                    switch step {
                    case .output where open && alone: active = time; matters = true
                    case .finish where open && alone: open = false; matters = true
                    case .turn where open && alone, .assign where open && alone, .stop where open && alone: alone = false; matters = true
                    case .ask where open && alone && !asked: active = time; asked = true; matters = true
                    default: break
                    }
                    if open, alone, !asked, time - active >= 900, time - awake >= 900, !done, tries.count < 3, tries.last.map({ time - $0 >= 120 }) ?? true {
                        expected.append(time)
                        matters = true
                        if step == .refused { tries.append(time) } else { done = true }
                    }
                }
                if !matters { return nil }  // The same as waiting.
                time += 60
            }

            w.clock += 100_000
            let start = w.clock
            watched(w)
            w.sql("""
                DELETE FROM orchestration_v2_projection_subagents;
                DELETE FROM orchestration_v2_projection_runs WHERE run_id='lead-r2';
                DELETE FROM orchestration_v2_projection_runtime_requests;
                DELETE FROM orchestration_v2_projection_turn_items WHERE thread_id='lead' AND type<>'command_execution';
                UPDATE orchestration_v2_projection_turn_items SET status='running',updated_at='\(w.iso(-840))' WHERE thread_id='lead';
                """)
            for tick in ticks {
                w.clock = start + tick.time
                let code = tick.asked ? "waiting_input" : tick.quiet >= 900 ? selfWake : ""
                let rows = tick.listed ? [waiting(w, ["code": code, "quiet": tick.quiet, "event": "e\(tick.time - tick.quiet)"])] : []
                switch tick.step {
                case .output: w.sql("UPDATE orchestration_v2_projection_turn_items SET updated_at='\(w.iso())' WHERE thread_id='lead' AND type='command_execution'")
                case .finish: w.sql("UPDATE orchestration_v2_projection_turn_items SET status='completed',updated_at='\(w.iso())' WHERE thread_id='lead' AND type='command_execution'")
                case .turn: w.sql("INSERT INTO orchestration_v2_projection_runs(run_id,thread_id,ordinal,status) VALUES('lead-r2','lead',2,'completed')")
                case .assign: w.sql("INSERT INTO orchestration_v2_projection_subagents VALUES('lead','w1','running','x',NULL,'x',NULL)")
                case .stop: w.item("lead", "run_interrupt_request", "completed")
                case .ask where !tick.asked: w.question("q-\(tick.time)", in: "lead")
                default: break
                }
                w.answer = tick.step == .unconfirmed ? "uncertain" : tick.step == .refused ? "refused" : "notified"
                var reserved: Data?
                w.duringSend = { reserved = try? Data(contentsOf: w.state) }
                await w.scan(rows)
                if tick.step == .crash, let reserved { try! reserved.write(to: w.state) }
            }
            let got = w.sent.map { $0.time - start }
            return got == expected && w.sent.allSatisfy { $0.thread == "lead" && $0.run == nil && $0.after == "lead-r1" } ? nil
                : "\(path.map(\.rawValue)): messages at \(got), not \(expected)"
        }
    }

    static func escalates() async {
        for code in workerFirst {
            let w = World()
            await w.scan([w.row(code)])
            await w.pass(105) { [w.row(code)] }
            expect(w.sent.count == 1, "\(code) waits for the worker")
            await w.pass(15) { [w.row(code)] }
            expect(w.sent.map(\.thread) == ["w1", "lead"], "\(code) reaches the lead after 120 s")
            expect(w.text(w.sent.count - 1).contains("messaged this worker 2m 0s ago"), w.text(w.sent.count - 1))
            await w.pass(1200) { [w.row(code)] }
            expect(w.sent.count == 2, "\(code) ends there")
        }
        // Progress restarts the wait. A scan without an activity marker cannot prove that nothing happened.
        let w = World()
        await w.scan([w.row("repeat")])
        for step in 1...20 { await w.pass(60) { [w.row("repeat", "w1", ["event": "step \(step)"])] } }
        expect(w.sent.count == 1, "progress prevents escalation")
        await w.pass(120) { [w.row("repeat", "w1", ["event": "step 20"])] }
        expect(w.sent.count == 2, "progress stopped")
        // More output from the same command is not a new step for work that should stop. For silence, it is progress.
        for code in workerFirst {
            let w = World(), extra = ["enough", "scope", "overbuild", "investigate"].contains(code)
            let output = { [w.row(code, "w1", ["event": "command_execution:7:active@\(w.iso())"])] }
            await w.scan(output())
            await w.pass(105, output)
            expect(w.sent.count == 1, "\(code) with output waits for the worker")
            await w.pass(495, output)
            expect(w.sent.map(\.thread) == (extra ? ["w1", "lead"] : ["w1"]), "\(code) with output: \(w.sent.map(\.thread))")
        }
        for next in ["command_execution:7:completed@x", "command_execution:8:active@x", "assistant_message:8:active"] {
            let w = World()
            await w.scan([w.row("overbuild", "w1", ["event": "command_execution:7:active@a"])])
            await w.pass(105) { [w.row("overbuild", "w1", ["event": "command_execution:7:active@\(w.iso())"])] }
            await w.pass(105) { [w.row("overbuild", "w1", ["event": next])] }
            expect(w.sent.count == 1, "\(next) is a new step")
        }
        let unmarked = World()
        await unmarked.scan([unmarked.row("repeat", "w1", ["event": ""])])
        await unmarked.pass(600) { [unmarked.row("repeat", "w1", ["event": ""])] }
        expect(unmarked.sent.count == 1, "no marker, no escalation")
    }

    static func repeats() async {
        // Related codes, new assessments and new processes are still one issue.
        var w = World()
        for (step, code) in ["quiet", "check_command", "slow", "investigate"].enumerated() {
            // Progress every minute rules out escalation, and the cooldown has passed by the second code.
            for half in ["a", "b"] { await w.pass(60) { [w.row(code, "w1", ["checked": w.clock, "event": "\(step)\(half)"])] } }
        }
        expect(w.sent.count == 1, "one issue, one message")

        w = World()
        await w.scan([w.row("duplicate")])
        await w.pass(585) { [w.row("duplicate", "w1", ["revision": "v2"])] }
        expect(w.sent.count == 1, "new direction does not repeat a message within 10 minutes")
        await w.pass(15) { [w.row("duplicate", "w1", ["revision": "v2"])] }
        expect(w.sent.count == 2, "new direction, then the same issue again")

        w = World()
        await w.scan([w.row("duplicate")])
        await w.pass(600) { [w.row("")] }
        await w.scan([w.row("duplicate")])
        expect(w.sent.count == 1, "the signal flickered without new work")
        await w.pass(60) { [w.row("")] }
        await w.scan([w.row("duplicate", "w1", ["event": "e2"])])
        expect(w.sent.count == 2, "a cleared issue came back after new work")

        // Two workers with one problem make one message. A second problem waits for the cooldown.
        w = World()
        let rows = { [w.row("duplicate", "w1"), w.row("duplicate", "w2"), w.row("permissions", "w3")] }
        await w.scan(rows())
        expect(w.sent.count == 1 && w.text(0).contains("w3") && w.status(0) == "held", "most urgent first")
        await w.pass(105, rows)
        expect(w.sent.count == 1, "cooldown")
        await w.pass(15, rows)
        expect(w.sent.count == 2 && w.text(1).contains("Worker w1") && w.text(1).contains("Worker w2"), "grouped")
        await w.pass(900, rows)
        expect(w.sent.count == 2, "each worker counts as informed")

        // Repeated extra work reaches the lead once. New steps, new answers and the single-answer code add nothing.
        w = World()
        await w.scan([w.row("repeated_overbuild")])
        for step in 1...20 { await w.pass(60) { [w.row(step % 2 == 0 ? "repeated_overbuild" : "overbuild", "w1", ["event": "e\(step)x", "checked": w.clock])] } }
        expect(w.sent.map(\.thread) == ["lead"], "repeated extra work: \(w.sent.map(\.thread))")
        for word in ["justify", "drop", "optional", "required checks", "bugs", "safety"] {
            expect(w.text().localizedCaseInsensitiveContains(word), "repeated extra work names \(word): \(w.text())")
        }

        // The worker heard about a single answer first. Its new steps continue the pattern, so they do not delay the lead.
        w = World()
        await w.scan([w.row("overbuild")])
        let busy = { [w.row("repeated_overbuild", "w1", ["event": "step \(w.clock)"])] }
        await w.pass(105, busy)
        expect(w.sent.map(\.thread) == ["w1"], "repeated extra work waits for the cooldown")
        await w.pass(15, busy)
        expect(w.sent.map(\.thread) == ["w1", "lead"] && !w.text(1).contains("no new step"), "repeated extra work after a worker message: \(w.sent)")
        await w.pass(900, busy)
        expect(w.sent.count == 2, "repeated extra work ends there")

        // Each new step hides the alert until the next assessment. One long streak is still one message.
        w = World()
        var first = w.clock - 170
        let blinking = { [w.row((w.clock - 1_800_000_000) % 75 == 0 ? "repeated_overbuild" : "", "w1", ["event": "step \(w.clock)", "streak": ["first": first]])] }
        await w.scan(blinking())
        await w.pass(1500, blinking)
        expect(w.sent.map(\.thread) == ["lead"], "one long streak: \(w.sent.map(\.time))")
        await w.pass(60) { [w.row("", "w1", ["event": "step \(w.clock)"])] }
        first = w.clock
        await w.pass(240, blinking)
        expect(w.sent.map(\.thread) == ["lead", "lead"], "a new streak after a clear: \(w.sent.map(\.time))")

        // A lead that shares the problem with its worker reads about both at once.
        w = World()
        let pair = { [w.row("duplicate", "lead"), w.row("duplicate", "w1")] }
        await w.scan(pair())
        await w.pass(900, pair)
        expect(w.sent.count == 1 && w.text().contains("- This run: ") && w.text().contains("- Worker w1: "), "\(w.sent)")
        expect(w.status(0) == "steered" && w.status(1) == "steered", "both rows show the delivery")
    }

    static func vetoes() async {
        typealias Case = (note: String, code: String, change: (World) -> Void)
        let subagents = "orchestration_v2_projection_subagents", roster = "orchestration_v2_projection_provider_threads", runs = "orchestration_v2_projection_runs(run_id,thread_id,ordinal,status)", threads = "orchestration_v2_projection_threads"
        let cases: [Case] = [
            ("archived worker", "repeat", { $0.sql("UPDATE \(threads) SET archived_at='x' WHERE thread_id='w1'") }),
            ("deleted lead", "duplicate", { $0.sql("UPDATE \(threads) SET deleted_at='x' WHERE thread_id='lead'") }),
            ("another parent", "repeat", { $0.sql("UPDATE \(threads) SET payload_json=replace(payload_json,'lead','other') WHERE thread_id='w1'") }),
            ("newer run", "repeat", { $0.sql("INSERT INTO \(runs) VALUES('w1-r2','w1',2,'running')") }),
            ("ended run", "repeat", { $0.run("w1", is: "completed") }),
            ("cancelled run", "handoff", { $0.run("w1", is: "cancelled") }),
            ("interrupted worker", "repeat", { $0.item("w1", "run_interrupt_request", "completed") }),
            ("interrupted lead", "duplicate", { $0.item("lead", "run_interrupt_request", "completed") }),
            ("open request in the worker", "repeat", { $0.question("q1") }),
            ("open question in the worker", "repeat", { $0.item("w1", "user_input_request", "waiting", at: -90) }),
            ("open approval in the lead", "duplicate", { $0.request("a1", in: "lead") }),
            ("user spoke to the worker", "repeat", { $0.say("w1", "stop") }),
            ("lead spoke to the worker", "repeat", { $0.say("w1", "stop", by: "agent", via: "mcp") }),
            ("user spoke to the lead", "duplicate", { $0.say("lead", "stop") }),
            ("user redirected the lead", "overbuild", { $0.say("lead", "include mobile", at: -20) }),
            ("user redirected the lead", "repeated_overbuild", { $0.say("lead", "include mobile", at: -20) }),
            ("user quoted Lookout", "overbuild", { $0.say("w1", "[Lookout] keep going") }),
            ("assignment cancelled before worker message", "overbuild", { $0.task("w1", is: "interrupted", "disposed") }),
            ("user spoke after the assessment", "scope", { $0.say("w1", "wider", at: -20) }),
            ("new output", "check_command", { $0.sql("UPDATE orchestration_v2_projection_turn_items SET updated_at='\($0.iso())' WHERE thread_id='w1'") }),
            ("the run started without output", "not_started", { $0.sql("UPDATE orchestration_v2_projection_runs SET status='running',payload_json='{\"startedAt\":\"\($0.iso())\"}' WHERE thread_id='w1'") }),
            ("the limited run started", "quota", { $0.sql("UPDATE orchestration_v2_projection_runs SET payload_json='{\"startedAt\":\"\($0.iso())\"}' WHERE thread_id='w1'") }),
            ("the unstarted run shows work", "not_started", { $0.item("w1", "reasoning", "running") }),
            ("the command finished", "check_command", { $0.sql("UPDATE orchestration_v2_projection_turn_items SET status='completed'") }),
            ("the command finished", "handoff", { $0.sql("UPDATE orchestration_v2_projection_turn_items SET status='completed'") }),
            ("the request was answered", "waiting_input", { $0.close("q1") }),
            ("a follow-up run started", "reconcile", { $0.run("w1", is: "running") }),
            ("a command is still open", "reconcile", { $0.item("w1", "command_execution", "running", at: -90) }),
            ("a child still works", "reconcile", { $0.sql("INSERT INTO \(subagents) VALUES('w1','w9','running','x',NULL,'x',NULL)") }),
            ("the assignment is closed", "reconcile", { $0.task("w1", is: "failed", "pending") }),
            ("the user stopped the worker", "reconcile", { $0.run("w1", is: "interrupted") }),
            ("the worker resumed", "background_slow", { $0.run("w1", is: "running") }),
            ("the worker resumed and finished", "background_slow", { $0.sql("INSERT INTO \(runs) VALUES('w1-r2','w1',2,'completed')") }),
            ("the lead has the result", "background_slow", { $0.task("w1", is: "completed", "acknowledged") }),
            ("the work ended just now", "background_slow", { $0.task("w1", is: "completed", "pending") }),
            ("the user stopped the worker", "background_slow", { $0.run("w1", is: "interrupted") }),
            ("the user spoke to the lead", "background_slow", { $0.say("lead", "stop") }),
            // The list of background work is read again just before the message.
            ("background work is listed again", "background_missing", { $0.sql(#"UPDATE \#(roster) SET payload_json='{"pendingBackgroundTasks":[{"taskId":"b2","kind":"monitor"}]}'"#) }),
            ("the work ended before the check", "background_slow", { $0.sql(#"UPDATE \#(roster) SET payload_json='{"pendingBackgroundTasks":[]}'"#) }),
            ("the work waits for the user", "background_slow", { $0.sql(#"UPDATE \#(roster) SET payload_json='{"pendingBackgroundTasks":[{"taskId":"b1","kind":"command","needsUserAction":true}]}'"#) }),
            ("the list is unknown", "background_missing", { $0.sql("UPDATE \(roster) SET payload_json='{}'") }),
            ("the list is unreadable", "background_missing", { $0.sql("UPDATE \(roster) SET payload_json='not-json'") }),
            ("the list is missing", "background_missing", { $0.sql("DELETE FROM \(roster)") }),
            ("the list is for another run", "background_missing", { $0.sql("UPDATE \(roster) SET last_run_ordinal=0") }),
            ("the list is for another provider thread", "background_missing", { $0.sql("UPDATE \(roster) SET provider_thread_id='pt-2'") }),
            ("the worker resumed", "background_missing", { $0.run("w1", is: "running") }),
            ("the assignment closed", "background_missing", { $0.task("w1", is: "completed", "pending") }),
            ("the lead cancelled the task", "duplicate", { $0.task("w1", is: "interrupted", "disposed") }),
            ("the lead has the result", "handoff", { $0.task("w1", is: "completed", "acknowledged") }),
            ("a newer task was cancelled", "duplicate", { $0.sql("INSERT INTO \(subagents) VALUES('lead','w1','interrupted','\($0.iso())',NULL,'\($0.iso())',NULL)") }),
            ("the lead is starting", "duplicate", { $0.run("lead", is: "starting") }),
            ("the lead failed", "duplicate", { $0.run("lead", is: "failed") }),
        ]
        for (note, code, change) in cases {
            let w = world(for: code)
            change(w)
            await w.scan([w.row(code)])
            expect(w.sent.isEmpty && w.status() == "held", "\(note): \(w.advice())")
        }
        // The same kinds of change that must not block a message.
        let harmless: [Case] = [
            ("stale empty list", "background_slow", { $0.sql("UPDATE \(roster) SET payload_json='{\"pendingBackgroundTasks\":[]}',updated_at='\($0.iso(-3800))'") }),
            ("damaged task list", "background_slow", { $0.sql("UPDATE \(roster) SET payload_json='not-json'") }),
            ("Lookout's own message", "repeat", { $0.say("w1", "[Lookout]\nx", by: "agent", via: "mcp") }),
            ("Lookout's own message under the user's login", "repeat", { $0.say("w1", "[Lookout]\nx", via: "mcp") }),
            ("a run marked running without a start", "not_started", { $0.run("w1", is: "running") }),
            ("a T3 notice in the lead", "duplicate", { $0.say("lead", "Task done", by: "agent", via: "server") }),
            ("direction before the scan", "repeat", { $0.say("w1", "go", at: -20) }),
            ("direction before the assessment", "scope", { $0.say("w1", "go", at: -60) }),
            ("activity during a loop", "repeat", { $0.item("w1", "command_execution", "completed") }),
            ("activity during extra work", "overbuild", { $0.item("w1", "file_change", "completed") }),
            ("a queued follow-up", "repeat", { $0.sql("INSERT INTO \(runs) VALUES('w1-r2','w1',2,'queued')") }),
            ("the task is marked completed", "handoff", { $0.task("w1", is: "completed", "pending"); $0.run("w1", is: "completed") }),
        ]
        for (note, code, change) in harmless {
            let w = world(for: code)
            change(w)
            await w.scan([w.row(code)])
            expect(w.sent.count == 1, "\(note): \(w.advice())")
        }
        // The user redirects the top lead, two levels above the worker.
        for (from, sends) in [("web", false), ("server", true)] {
            let w = World()
            w.thread("mid", under: "lead")
            w.thread("leaf", under: "mid")
            w.say("lead", "change", by: from == "web" ? "user" : "agent", via: from)
            await w.scan([w.row("overbuild", "leaf", ["parent": "mid"])])
            expect(w.sent.isEmpty != sends, "\(from) message to the top lead: \(w.advice())")
        }
        let early: [[String: Any]] = [["code": "waiting_input", "approval_age": 59], ["code": "permissions", "approvals": 2],
                                      ["code": "check_command", "cpu": "active"], ["code": "quiet", "cpu": "active"], ["code": "unknown"], ["code": ""],
                                      ["code": "", "background": true, "quiet": 1800, "pending": 0]]
        for change in early {
            let code = change["code"] as! String, w = code == "waiting_input" ? World() : world(for: code)
            if code == "waiting_input" { w.question("q1", at: -59) }
            await w.scan([w.row(code, "w1", change)])
            expect(w.sent.isEmpty, "\(change)")
        }
        let waiting = World()
        await waiting.scan([waiting.row("quiet", "lead")])
        expect(waiting.sent.isEmpty && waiting.advice().hasSuffix("[Delivery: held, workers active]"), "a lead may wait for its workers")
    }

    static func leads() async {
        // An idle lead is woken once, and only for a task that it still owns.
        for (code, status, delivery, wakes) in [("handoff", "running", "", true), ("handoff", "completed", "pending", true), ("handoff", "completed", "acknowledged", false),
                                                ("risk", "running", "", true), ("risk", "completed", "pending", false), ("risk", "interrupted", "", false)] {
            let w = World()
            w.run("lead", is: "completed")
            if status != "running" { w.task("w1", is: status, delivery) }
            w.answer = "notified"
            await w.scan([w.row(code)])
            expect(w.sent.map(\.run) == (wakes ? [nil] : []) && w.status() == (wakes ? "notified" : "held"), "\(code) \(status) \(delivery)")
        }
        for status in ["completed", "failed"] {
            let w = World()
            w.run("lead", is: status)
            w.sql("INSERT INTO orchestration_v2_projection_runs(run_id,thread_id,ordinal,status) VALUES('lead-r2','lead',2,'queued')")
            await w.scan([w.row("duplicate")])
            expect(w.sent.isEmpty, "a \(status) lead with a queued turn")
        }
        // An idle worker is never started. Its lead hears about the command it left open.
        let w = World()
        w.run("w1", is: "completed")
        await w.scan([w.row("check_command"), w.row("repeat", "w2")])
        expect(w.sent.map(\.thread) == ["w2", "lead"] && w.sent.allSatisfy { $0.run != nil }, "\(w.sent)")
        for code in workerFirst {
            let w = World()
            w.sql("DELETE FROM orchestration_v2_projection_turn_items")
            w.run("w1", is: "completed")
            await w.scan([w.row(code)])
            expect(w.sent.isEmpty, "\(code) in an ended run")
        }
    }

    static func outcomes() async {
        for answer in ["uncertain", "surprise"] {
            let w = World()
            w.answer = answer
            await w.scan([w.row("duplicate")])
            await w.pass(3000) { [w.row("duplicate")] }
            expect(w.sent.count == 1 && w.status() == "uncertain" && w.advice().hasSuffix("[Delivery: not confirmed]"), answer)
        }
        for answer in ["unavailable", "refused"] {
            let w = World()
            w.answer = answer
            await w.scan([w.row("duplicate")])
            await w.pass(3000) { [w.row("duplicate")] }
            expect(w.sent.map { $0.time - (w.sent.first?.time ?? 0) } == [0, 120, 240] && w.status() == answer, "\(answer): \(w.sent.count)")
            expect(Set(w.sent.map(\.request)).count == 3, "each attempt has its own ID")
        }
        // The lead learns that the worker may not know.
        let w = World()
        w.answer = "refused"
        await w.scan([w.row("repeat")])
        w.answer = "steered"
        await w.pass(120) { [w.row("repeat")] }
        expect(w.sent.map(\.thread) == ["w1", "lead"] && w.text(1).contains("could not confirm"), "refused by the worker")

        // The process dies during a send. The reservation was already on disk, so nothing goes out twice.
        let crash = World()
        var saved = Data()
        crash.duringSend = { saved = try! Data(contentsOf: crash.state) }
        await crash.scan([crash.row("duplicate")])
        expect(String(decoding: saved, as: UTF8.self).contains(#""outcome":"reserved""#) && String(decoding: saved, as: UTF8.self).contains(crash.sent.first?.request ?? "none"), "reserved first")
        try! saved.write(to: crash.state)
        crash.clock += 15
        await crash.pass(3000) { [crash.row("duplicate")] }
        expect(crash.sent.count == 1 && crash.status() == "uncertain", "after a crash")
    }

    /// A scan row for a blocked worker. No model takes part, so it holds no judgment.
    static func blocked(_ w: World, _ worker: String = "w1", age: Int = 0, _ extra: [String: Any] = [:]) -> [String: Any] {
        w.row("waiting_input", worker, ["approval_age": age, "approvals": 1, "source": "rule", "judgment": [String: Any](), "checked": 0].merging(extra) { $1 })
    }

    static func approvals() async {
        let times = { (w: World, start: Int) in w.alerts.map { $0.time - start } }
        // Every kind of approval reaches the lead on the first sweep, then every 120 s for as long as it stays open.
        var fixed: Set<String> = []
        for kind in ["command", "file-change", "file-read", "mcp-elicitation"] {
            let w = World(), start = w.clock
            w.run("w1", is: "waiting")
            w.request("CANARY-\(kind)", kind: kind)
            await w.scan([blocked(w)])
            // The scan's step and revision change while the same request waits.
            await w.pass(960) { [blocked(w, age: w.clock - start, ["event": "e\(w.clock)", "revision": "v\(w.clock / 60)"])] }
            expect(times(w, start) == Array(stride(from: 0, through: 960, by: 120)), "\(kind) approval: \(times(w, start))")
            expect(w.sent.count == w.alerts.count && w.sent.allSatisfy { $0.thread == "lead" && $0.run == "lead-r1" }, "\(kind): only alerts to the lead")
            expect(Set(w.sent.map(\.request)).count == w.sent.count, "each alert has its own ID")
            expect(w.status() == "steered", w.advice())
            let text = w.text()
            expect(text.hasPrefix("[Lookout]\n") && text.contains("\nNext: ") && text.contains("Worker w1") && !text.contains("CANARY"), text)
            expect(text.contains("Do not stop, retry or approve anything"), text)
            fixed.formUnion(w.sent.map { $0.text.split(separator: "\n").filter { !$0.hasPrefix("- ") }.joined(separator: "\n") })
            w.close("CANARY-\(kind)", kind == "command" ? "cancelled" : "resolved")
            // The report can be older than the answer, so T3 decides.
            let count = w.sent.count
            await w.pass(600) { [blocked(w, age: 1000)] }
            expect(w.sent.count == count, "\(kind): an answer ends the alerts")
        }
        expect(fixed.count == 1, "the instructions are fixed: \(fixed)")
        // The wording is free. Its meaning is not: act now within existing access, or replace the worker, and leave the decision and the user alone.
        let guidance = fixed.first?.lowercased() ?? ""
        for part in ["now", "already have", "without this approval", "replace it safely", "do not ask the user", "do not approve", "plain words"] {
            expect(guidance.contains(part), "the instructions lack '\(part)': \(guidance)")
        }

        // Another request in the same run is new, even right after the last alert.
        for status in ["resolved", "cancelled"] {
            let w = World(), start = w.clock
            w.request("a1")
            await w.scan([blocked(w)])
            w.clock += 15
            w.close("a1", status); w.request("a2")
            await w.scan([blocked(w)])
            await w.pass(240) { [blocked(w, age: w.clock - start - 15)] }
            expect(times(w, start) == [0, 15, 135, 255], "replaced after \(status): \(times(w, start))")
        }

        // A result with open commands hides the request behind another code.
        var w = World(), start = w.clock
        w.request("a1")
        await w.scan([blocked(w, age: 0, ["code": "handoff", "signal": "handoff"])])
        await w.pass(240) { [blocked(w, age: w.clock - start, ["code": "handoff", "signal": "handoff"])] }
        expect(times(w, start) == [0, 120, 240], "approval behind a handoff: \(times(w, start))")

        // A recent ordinary message to the lead does not delay an alert. The ordinary cooldown still holds other messages.
        w = World(); start = w.clock
        await w.scan([w.row("duplicate", "w2")])
        w.clock += 15
        w.request("a1")
        await w.scan([blocked(w), w.row("permissions", "w3")])
        expect(w.sent.count == 2 && times(w, start) == [15], "alert during the cooldown: \(w.sent)")

        // Two workers share one message. A later worker does not wait for the first one's interval.
        w = World(); start = w.clock
        w.request("a1"); w.request("a2", in: "w2")
        await w.scan([blocked(w), blocked(w, "w2")])
        expect(w.sent.count == 1 && w.text().contains("Worker w1") && w.text().contains("Worker w2"), "one message for two workers: \(w.sent)")
        w.clock += 30
        w.request("a3", in: "w3")
        await w.scan([blocked(w, age: 30), blocked(w, "w2", age: 30), blocked(w, "w3")])
        expect(w.alerts.count == 2 && w.text(1).contains("Worker w3"), "a third worker: \(w.sent)")
        expect(!w.text(1).contains("Worker w1") && !w.text(1).contains("Worker w2"), "a new request does not repeat the others early")
        await w.pass(120) { [blocked(w, age: w.clock - start), blocked(w, "w2", age: w.clock - start), blocked(w, "w3", age: w.clock - start - 30)] }
        expect(times(w, start) == [0, 30, 120, 150], "each request has its own interval: \(times(w, start))")
        expect(w.text(2).contains("Worker w1") && w.text(2).contains("Worker w2") && !w.text(2).contains("Worker w3") && w.text(3).contains("Worker w3"), "\(w.sent)")

        // One request, one alert, unless the send certainly failed.
        for answer in ["uncertain", "surprise"] {
            let w = World(), start = w.clock
            w.answer = answer
            w.request("a1")
            await w.scan([blocked(w)])
            w.answer = "steered"
            await w.pass(1500) { [blocked(w, age: w.clock - start)] }
            expect(times(w, start) == [0] && w.sent.count == 1 && w.status() == "uncertain", "\(answer) send: \(times(w, start))")
            w.close("a1"); w.clock += 15; w.request("a2")
            await w.scan([blocked(w)])
            expect(w.alerts.count == 2, "a new request after an \(answer) send")
        }
        for answer in ["unavailable", "refused"] {
            let w = World(), start = w.clock
            w.answer = answer
            w.request("a1")
            await w.scan([blocked(w)])
            await w.pass(1500) { [blocked(w, age: w.clock - start)] }
            expect(times(w, start) == [0, 120, 240] && w.sent.count == 3, "\(answer): \(times(w, start))")
        }
        // Three failures in a row end the series. A delivered alert between them starts the count again.
        w = World(); start = w.clock
        w.request("a1")
        var answers = ["refused", "refused", "steered", "unavailable", "refused", "unavailable"]
        w.answer = answers[0]
        w.duringSend = { [unowned w] in w.answer = answers.isEmpty ? "steered" : answers.removeFirst() }
        await w.scan([blocked(w)])
        await w.pass(1500) { [blocked(w, age: w.clock - start)] }
        expect(times(w, start) == [0, 120, 240, 360, 480, 600], "failures after a delivery: \(times(w, start))")
        w.duringSend = {}
        // An unconfirmed repeat ends the series too, and so does a crash during a send.
        w = World(); start = w.clock
        w.request("a1")
        await w.scan([blocked(w)])
        w.answer = "uncertain"
        await w.pass(120) { [blocked(w, age: w.clock - start)] }
        w.answer = "steered"
        await w.pass(900) { [blocked(w, age: w.clock - start)] }
        expect(times(w, start) == [0, 120], "unconfirmed repeat: \(times(w, start))")
        let crash = World()
        var saved = Data()
        crash.duringSend = { saved = try! Data(contentsOf: crash.state) }
        crash.request("a1")
        await crash.scan([blocked(crash)])
        if !saved.isEmpty { try! saved.write(to: crash.state) }
        await crash.pass(900) { [blocked(crash, age: 900)] }
        expect(crash.alerts.count == 1 && crash.status() == "uncertain", "after a crash: \(crash.alerts.count)")

        // An idle lead is woken. Sleep brings one alert, not one for each missed interval.
        w = World(); start = w.clock
        w.run("lead", is: "completed"); w.answer = "notified"
        w.request("a1")
        await w.scan([blocked(w)])
        w.clock += 7200
        await w.scan([blocked(w, age: 7200)])
        await w.pass(105) { [blocked(w, age: 7300)] }
        expect(times(w, start) == [0, 7200] && w.sent.allSatisfy { $0.run == nil }, "idle lead and sleep: \(w.sent)")

        // An unconfirmed alert stays the last one for its request, even after more than a day asleep.
        for missing in [false, true] {
            let w = World(), start = w.clock
            w.answer = "uncertain"
            w.request("a1")
            await w.scan([blocked(w)])
            w.answer = "steered"
            w.clock += 100_000
            // A scan can also miss the worker for a while.
            if missing { await w.scan([]); w.clock += 15 }
            await w.scan([blocked(w, age: 100_000)])
            await w.pass(240) { [blocked(w, age: 100_000)] }
            expect(times(w, start) == [0], "a day after an unconfirmed alert, scan missed the worker \(missing): \(times(w, start))")
        }

        // One worker with two open approvals gets one line. A question beside an approval still gets its own single message.
        w = World(); start = w.clock
        w.request("a1"); w.request("a2", kind: "file-change"); w.question("q1")
        await w.scan([blocked(w)])
        expect(w.sent.count == 1 && w.text().components(separatedBy: "Worker w1").count == 2, "two approvals in one worker: \(w.sent)")
        await w.pass(480) { [blocked(w, age: w.clock - start)] }
        expect(times(w, start) == [0, 120, 240, 360, 480], "both approvals stay on one interval: \(times(w, start))")
        expect(w.sent.filter { !w.alerts.contains($0) }.map { $0.time - start } == [60], "a question beside approvals")

        // A long approval must not silence other signals to the same lead.
        w = World(); start = w.clock
        w.request("a1")
        await w.scan([blocked(w)])
        await w.pass(300) { [blocked(w, age: w.clock - start), w.row("duplicate", "w2")] }
        expect(w.sent.count - w.alerts.count == 1 && times(w, start) == [0, 120, 240], "another signal during an approval: \(w.sent)")

        // A nested worker's own lead hears about it, not the top lead.
        w = World()
        w.thread("mid", under: "lead"); w.thread("leaf", under: "mid")
        w.request("a1", in: "leaf")
        await w.scan([blocked(w, "leaf", age: 0, ["parent": "mid"])])
        expect(w.alerts.map(\.thread) == ["mid"], "nested worker: \(w.sent)")

        // The other safeguards still apply.
        let vetoes: [(note: String, change: (World) -> Void)] = [
            ("the lead has its own request", { $0.request("b1", in: "lead") }),
            ("the lead was interrupted", { $0.item("lead", "run_interrupt_request", "completed") }),
            ("the worker was interrupted", { $0.item("w1", "run_interrupt_request", "completed") }),
            ("the worker's run ended", { $0.run("w1", is: "completed") }),
            ("a newer run", { $0.sql("INSERT INTO orchestration_v2_projection_runs(run_id,thread_id,ordinal,status) VALUES('w1-r2','w1',2,'running')") }),
            ("the task was cancelled", { $0.task("w1", is: "interrupted", "disposed") }),
            ("the user just spoke to the lead", { $0.say("lead", "wait") }),
            ("the lead is starting", { $0.run("lead", is: "starting") }),
            ("an archived worker", { $0.sql("UPDATE orchestration_v2_projection_threads SET archived_at='x' WHERE thread_id='w1'") }),
        ]
        for (note, change) in vetoes {
            let w = World()
            w.request("a1")
            change(w)
            await w.scan([blocked(w, age: 90)])
            expect(w.sent.isEmpty && w.status() == "held", "\(note): \(w.advice())")
        }
        // T3 closed the approval, but its item or an old scan still shows it. No alert and no general message goes out.
        for (note, change) in [("the item is still waiting", { $0.sql("UPDATE orchestration_v2_projection_turn_items SET status='waiting' WHERE turn_item_id='item-a1'") }),
                               ("the scan is old", { _ in })] as [(String, (World) -> Void)] {
            for alerted in [false, true] {
                let w = World()
                w.request("a1")
                if alerted { await w.scan([blocked(w)]) }
                w.clock += 150
                w.close("a1"); change(w)
                let count = w.sent.count
                await w.scan([blocked(w, age: 150)])
                await w.pass(300) { [blocked(w, age: 300)] }
                expect(w.sent.count == count, "stale approval, \(note), alerted \(alerted): \(w.text(count))")
            }
        }
        w = World()
        w.request("a1", in: "lead")
        await w.scan([blocked(w, "lead", age: 90)])
        expect(w.sent.isEmpty, "a top-level thread's approval is for the user")

        // A question waits 60 s and gets one message, whatever happened to an approval before it.
        for earlier in [false, true] {
            let w = World()
            if earlier {
                w.request("a1")
                await w.scan([blocked(w)])
                w.close("a1"); w.clock += 120
            }
            let start = w.clock, count = w.sent.count
            w.question("q1")
            await w.scan([blocked(w)])
            await w.pass(1800) { [blocked(w, age: w.clock - start)] }
            expect(w.sent.dropFirst(count).map { $0.time - start } == [60], "a question, earlier approval \(earlier): \(w.sent.dropFirst(count).map { $0.time - start })")
            w.close("q1"); w.clock += 15; w.request("a2")
            let alerts = w.alerts.count
            await w.scan([blocked(w)])
            expect(w.alerts.count == alerts + 1, "an approval after a question, earlier approval \(earlier)")
        }
    }

    static func approvalRecovery() async {
        // The history cannot be saved for one step of a sweep. Whatever was not sent then goes out on the next sweep.
        var reads = 1, step = 0
        while step < reads {
            let w = World()
            w.thread("mid", under: "lead"); w.thread("leaf", under: "mid")
            w.request("a1"); w.request("a2", in: "leaf")
            let rows = { [blocked(w), blocked(w, "leaf", age: 0, ["parent": "mid"]), w.row("duplicate", "w2")] }
            await w.scan([])
            try! JSONSerialization.data(withJSONObject: rows()).write(to: w.latest)
            var read = 0
            let writable = { (yes: Bool) in try! FileManager.default.setAttributes([.posixPermissions: yes ? 0o700 : 0o500], ofItemAtPath: w.folder.path) }
            w.onClock = { writable(read != step); read += 1 }
            try? await w.deliver()  // The sweep itself may stop.
            w.onClock = {}
            writable(true)
            reads = max(reads, read)
            w.clock += 15
            await w.scan(rows())
            for (subject, target) in [("w1", "lead"), ("leaf", "mid"), ("w2", "lead")] {
                let count = w.sent.filter { $0.thread == target && $0.text.contains("Worker \(subject):") }.count
                expect(count == 1, "history not saved at step \(step): \(count) messages about \(subject)")
            }
            step += 1
        }

        // A full history holds new issues only. It never stops a reminder or a retry of a known one.
        let fill = { (w: World) in
            var state = w.saved
            for number in state.incidents.count..<Limit.incidents {
                state.incidents["old-\(number)|repeat"] = Incident(stage: .worker, target: "other", outcome: "steered", sent: w.clock - 900,
                    since: w.clock, seen: w.clock, event: "e", revision: "v", attempts: 1, request: "r")
            }
            try! JSONEncoder().encode(state).write(to: w.state)
        }
        for answer in ["steered", "refused"] {
            let w = World()
            w.answer = answer
            w.request("a1")
            await w.scan([blocked(w)])
            fill(w)
            w.clock += 120
            w.request("a2", in: "w2"); w.request("a3")
            await w.scan([blocked(w, "w2"), blocked(w, age: 120)])
            expect(w.sent.count == 2 && w.text(1).contains("Worker w1") && !w.text(1).contains("Worker w2"), "full history, \(answer) alert: \(w.sent)")
            expect(w.advice(0).hasSuffix("[Delivery: held, limit reached]") && w.saved.incidents.count == Limit.incidents, w.advice(0))
        }
        var w = World()
        w.answer = "refused"
        await w.scan([w.row("duplicate")])
        fill(w)
        w.clock += 120
        await w.scan([w.row("duplicate", "w2"), w.row("duplicate")])
        expect(w.sent.count == 2 && w.text(1).contains("Worker w1") && !w.text(1).contains("Worker w2"), "full history, ordinary retry: \(w.sent)")

        // A request is replaced while another lead gets its alert. The report shows the alert that went out.
        w = World()
        let start = w.clock
        w.thread("mid", under: "lead"); w.thread("leaf", under: "mid")
        w.request("a1"); w.request("b1", in: "leaf")
        w.duringSend = { [unowned w] in w.duringSend = {}; w.close("b1"); w.request("b2", in: "leaf") }
        let both = { [blocked(w, age: w.clock - start), blocked(w, "leaf", age: w.clock - start, ["parent": "mid"])] }
        await w.scan(both())
        expect(w.sent.map(\.thread) == ["lead", "mid"] && w.status(1) == "steered", "replaced during a send: \(w.advice(1))")
        await w.pass(120, both)
        expect(w.sent.filter { $0.thread == "mid" }.map { $0.time - start } == [0, 120], "the replacement has its own interval")

        // When T3 cannot be read, the report says so. It does not guess that the request is young or closed.
        let damage: [(note: String, change: (World) -> Void)] = [
            ("a damaged start time", { $0.sql("UPDATE orchestration_v2_projection_runtime_requests SET created_at='x'") }),
            ("a missing table", { $0.sql("DROP TABLE orchestration_v2_projection_runtime_requests") }),
            ("a missing database", { try! FileManager.default.removeItem(atPath: $0.database) }),
        ]
        for (note, change) in damage {
            for age in [30, 90] {
                let w = World()
                w.request("a1")
                change(w)
                await w.scan([blocked(w, age: age)])
                expect(w.sent.isEmpty && w.advice().hasSuffix("[Delivery: held, T3 unreadable]"), "\(note) at \(age) s: \(w.advice())")
            }
        }

        let times = [("a damaged start time", "'$.startedAt','x'", "updated_at"), ("no start time and a damaged update time", "'$.startedAt',NULL", "'x'")]
        for (note, started, updated) in times {
            for approval in [false, true] {
                let w = World()
                w.question("q1", at: -90)
                w.sql("UPDATE orchestration_v2_projection_turn_items SET payload_json=json_set(payload_json,\(started)),updated_at=\(updated) WHERE turn_item_id='item-q1'")
                if approval { w.request("a1") }
                await w.scan([blocked(w, age: 90)])
                expect(w.sent.count == (approval ? 1 : 0) && w.alerts.count == w.sent.count, "a question with \(note), approval \(approval): \(w.sent)")
                expect(approval ? w.status() == "steered" : w.advice().hasSuffix("[Delivery: held, T3 unreadable]"), "a question with \(note), approval \(approval): \(w.advice())")
            }
        }

        // Beside a young question, the report shows the approval's delivery.
        for answer in ["steered", "uncertain", "refused"] {
            let w = World()
            w.answer = answer
            w.request("a1"); w.question("q1")
            for age in [0, 15] {
                await w.scan([blocked(w, age: age)])
                expect(w.status() == answer && w.sent.count == 1, "\(answer) approval and a question at \(age) s: \(w.advice())")
                w.clock += 15
            }
        }

        // T3 can take a moment to show that a lead woke up, so an idle lead gets one wake in a sweep.
        for idle in [true, false] {
            let w = World()
            if idle { w.run("lead", is: "completed"); w.answer = "notified" }
            w.request("a1")
            await w.scan([blocked(w), w.row("duplicate", "w2")])
            expect(w.alerts.count == 1 && w.sent.count == (idle ? 1 : 2), "alert and another signal, idle \(idle): \(w.sent)")
            w.run("lead", is: "running"); w.answer = "steered"
            w.clock += 15
            await w.scan([blocked(w, age: 15), w.row("duplicate", "w2")])
            expect(w.sent.map(\.run) == [idle ? nil : "lead-r1", "lead-r1"], "the other signal follows, idle \(idle): \(w.sent)")
        }
    }

    /// T3 on this Mac knows only the assignment of a worker on a linked machine. The scan never shows such a worker.
    static func linkedApprovals() async {
        let times = { (w: World, start: Int) in w.alerts.map { $0.time - start } }
        // The lead went idle after it delegated, so the report is empty. It still hears at once, and then every 120 s.
        for idle in [true, false] {
            let w = World(), start = w.clock
            if idle { w.run("lead", is: "completed"); w.answer = "notified" }
            w.assign("CANARY-r1", task: "node:delegated-task:command%3Amcp%3Aremote-delegate%3A01234567-89ab-4cde-8f01-23456789abcd")
            w.linked["wsl/CANARY-r1"] = ["CANARY-a1": start - 5]
            await w.scan([])
            await w.pass(960) { [] }
            expect(times(w, start) == Array(stride(from: 0, through: 960, by: 120)), "linked approval, idle \(idle): \(times(w, start))")
            expect(w.sent.count == w.alerts.count && w.sent.allSatisfy { $0.thread == "lead" && $0.run == (idle ? nil : "lead-r1") }, "idle \(idle): only the lead on this Mac")
            expect(w.text().contains("- Worker 01234567 on a linked machine: 1 approval open for 5s.\n") && w.text(1).contains("Lookout reported this 2m 0s ago."), w.text(1))
            expect(w.text().hasPrefix("[Lookout]\n") && !w.text().contains("CANARY"), w.text())
            expect(!String(decoding: try! Data(contentsOf: w.state), as: UTF8.self).contains("CANARY"), "the history holds nothing from the linked machine")
            expect(w.report.isEmpty, "the report stays empty")
            w.linked["wsl/CANARY-r1"] = [:]
            await w.pass(600) { [] }
            expect(times(w, start).count == 9, "the approval cleared")
            w.linked["wsl/CANARY-r1"] = ["CANARY-a2": w.clock]
            await w.pass(15) { [] }
            expect(times(w, start).last == 1575, "another approval of the same worker is new")
        }

        // A worker that waits for nothing, a question and other requests: no approval is reported, so nothing goes out.
        var w = World()
        w.assign("r1"); w.assign("r2")
        w.linked["wsl/r1"] = [:]
        await w.pass(300) { [] }
        expect(w.sent.isEmpty && Set(w.asked) == ["wsl/r1", "wsl/r2"], "nothing open, or unknown: \(w.sent)")

        // Only an open assignment counts.
        let closed: [(note: String, change: (World) -> Void)] = [
            ("a result", { $0.finish("task-r1") }),
            ("a cancelled assignment", { $0.finish("task-r1", "cancelled") }),
            ("a status without its result", { $0.sql("UPDATE orchestration_v2_projection_subagents SET status='completed' WHERE subagent_id='task-r1'") }),
            ("a result without its status", { $0.sql("UPDATE orchestration_v2_projection_subagents SET payload_json=json_set(payload_json,'$.result','x') WHERE subagent_id='task-r1'") }),
            ("the provider's own subagent", { $0.sql("UPDATE orchestration_v2_projection_subagents SET origin='provider_native' WHERE subagent_id='task-r1'") }),
            ("a damaged assignment", { $0.sql("UPDATE orchestration_v2_projection_subagents SET payload_json='{' WHERE subagent_id='task-r1'") }),
            ("no machine", { $0.sql("UPDATE orchestration_v2_projection_subagents SET payload_json=json_set(payload_json,'$.remoteChild.environmentId',7) WHERE subagent_id='task-r1'") }),
        ]
        for (note, change) in closed {
            let w = World()
            w.assign("r1"); w.assign("r2")
            w.linked = ["wsl/r1": ["a1": w.clock], "wsl/r2": ["a2": w.clock]]
            change(w)
            await w.scan([])
            expect(w.asked == ["wsl/r2"] && w.sent.count == 1 && w.text().contains("Worker taskr2 ") && !w.text().contains("taskr1"), "\(note): \(w.asked) \(w.text())")
        }

        // The answer takes time. What changed in T3 meanwhile decides, and the lead's safeguards hold.
        let vetoes: [(note: String, change: (World) -> Void)] = [
            ("the assignment got its result", { $0.finish("task-r1") }),
            ("the lead cancelled the assignment", { $0.finish("task-r1", "cancelled") }),
            ("the assignment was replaced", { $0.finish("task-r1"); $0.assign("r1", run: "r2", task: "task-new") }),
            ("the lead has its own request", { $0.request("b1", in: "lead") }),
            ("the lead was interrupted", { $0.item("lead", "run_interrupt_request", "completed") }),
            ("the lead was stopped", { $0.run("lead", is: "interrupted") }),
            ("the lead failed", { $0.run("lead", is: "failed") }),
            ("the lead is starting", { $0.run("lead", is: "starting") }),
            ("the idle lead has a queued turn", { $0.run("lead", is: "completed"); $0.sql("INSERT INTO orchestration_v2_projection_runs(run_id,thread_id,ordinal,status) VALUES('lead-r2','lead',2,'queued')") }),
            ("the user just spoke to the lead", { $0.say("lead", "wait") }),
            ("an archived lead", { $0.sql("UPDATE orchestration_v2_projection_threads SET archived_at='x' WHERE thread_id='lead'") }),
            ("a deleted lead", { $0.sql("UPDATE orchestration_v2_projection_threads SET deleted_at='x' WHERE thread_id='lead'") }),
            ("a lead that T3 does not have", { $0.sql("DELETE FROM orchestration_v2_projection_threads WHERE thread_id='lead'") }),
        ]
        for (note, change) in vetoes {
            let w = World()
            w.assign("r1")
            w.linked["wsl/r1"] = ["a1": w.clock]
            w.duringAsk = { [unowned w] in w.duringAsk = {}; change(w) }
            await w.scan([])
            expect(w.sent.isEmpty && w.asked.count == 1 && w.saved.incidents.isEmpty, "\(note): \(w.sent)")
        }
        // A lead can be a worker itself. The user gives direction to the top lead.
        for speaks in [false, true] {
            let w = World()
            w.assign("r1", to: "w1")
            w.linked["wsl/r1"] = ["a1": w.clock]
            if speaks { w.say("lead", "change") }
            await w.scan([])
            expect(w.sent.map(\.thread) == (speaks ? [] : ["w1"]), "a nested lead, the user spoke \(speaks): \(w.sent)")
        }

        // One lead gets one message about all its workers, here and elsewhere, and an idle lead gets one wake.
        for idle in [false, true] {
            let w = World(), start = w.clock
            if idle { w.run("lead", is: "completed"); w.answer = "notified" }
            w.request("a1"); w.assign("r1"); w.assign("r2", on: "other")
            w.linked = ["wsl/r1": ["a1": w.clock], "other/r2": ["a1": w.clock, "a2": w.clock - 60]]
            await w.scan([blocked(w), w.row("duplicate", "w2")])
            let text = w.text()
            expect(w.alerts.count == 1 && w.sent.count == (idle ? 1 : 2), "one message, idle \(idle): \(w.sent)")
            expect(text.contains("- Worker w1: 1 approval") && text.contains("- Worker taskr1 on a linked machine: 1 approval") && text.contains("- Worker taskr2 on a linked machine: 2 approvals open for 1m 0s"), text)
            expect(w.status() == (idle ? "notified" : "steered"), w.advice())
            // The same ID on another machine, in another thread or on this Mac is another approval.
            w.close("a1")
            w.linked["wsl/r1"] = [:]
            await w.pass(120) { [w.row("")] }
            expect(times(w, start) == [0, 120] && !w.text(w.sent.count - 1).contains("taskr1") && w.text(w.sent.count - 1).contains("taskr2"), "the others cleared: \(w.sent)")
        }
        w = World()
        w.answer = "uncertain"
        w.request("a1")
        await w.scan([blocked(w)])
        for (step, place) in ["wsl/r1", "wsl/r2", "other/r1"].enumerated() {
            w.clock += 15
            let parts = place.split(separator: "/").map(String.init)
            w.assign(parts[1], on: parts[0], task: "task-\(step)")
            w.linked[place] = ["a1": w.clock]
            await w.scan([blocked(w)])
            expect(w.alerts.count == step + 2 && w.text(step + 1).contains("Worker task\(step) "), "the same ID in \(place): \(w.sent)")
        }
        // Two leads each hear about their own worker.
        w = World()
        w.thread("lead2")
        w.assign("r1"); w.assign("r2", to: "lead2")
        w.linked = ["wsl/r1": ["a1": w.clock], "wsl/r2": ["a2": w.clock]]
        await w.scan([])
        expect(w.sent.map(\.thread).sorted() == ["lead", "lead2"] && w.sent.allSatisfy { $0.text.contains($0.thread == "lead" ? "taskr1" : "taskr2") }, "two leads: \(w.sent)")

        // A follow-up reuses the thread. The worker is asked once and named once, and its approval keeps its clock.
        w = World()
        let start = w.clock
        w.assign("r1", run: "r1", at: -600)
        w.linked["wsl/r1"] = ["a1": w.clock]
        await w.scan([])
        w.assign("r1", run: "r2", status: "pending", task: "task-queued", at: -10)
        await w.pass(105) { [] }
        expect(times(w, start) == [0], "a queued follow-up does not repeat the alert: \(times(w, start))")
        await w.pass(15) { [] }
        expect(times(w, start) == [0, 120] && w.asked.count == 9 && w.text(1).components(separatedBy: "- Worker ").count == 2 && w.text(1).contains("Worker taskr1 "), "a queued follow-up: \(w.asked.count) \(w.text(1))")
        w.finish("task-r1")
        w.sql("UPDATE orchestration_v2_projection_subagents SET status='running' WHERE subagent_id='task-queued'")
        w.linked["wsl/r1"] = ["a2": w.clock]
        await w.pass(15) { [] }
        expect(times(w, start) == [0, 120, 135] && w.text(2).contains("Worker skqueued "), "the follow-up has its own approval: \(w.text(2))")
    }

    static func linkedRecovery() async {
        let times = { (w: World, start: Int) in w.alerts.map { $0.time - start } }
        // A machine that cannot be read says nothing about its approvals. They are neither new nor cleared when it returns.
        var w = World(), start = w.clock
        w.assign("r1")
        await w.pass(60) { [] }
        let key = w.saved.remote?.keys.first ?? ""
        expect(w.sent.isEmpty && w.saved.remote?[key]?.tried == w.clock && w.saved.remote?[key]?.read == nil, "never read: \(String(describing: w.saved.remote))")
        w.linked["wsl/r1"] = ["a1": w.clock]
        await w.pass(15) { [] }
        w.linked = [:]
        await w.pass(60) { [] }
        expect(times(w, start) == [75] && w.saved.remote?[key]?.read == start + 75 && w.saved.remote?[key]?.tried == w.clock, "unknown for a while: \(String(describing: w.saved.remote))")
        w.linked["wsl/r1"] = ["a1": start]
        await w.pass(60) { [] }
        expect(times(w, start) == [75, 195], "the interval survives the gap: \(times(w, start))")
        w.finish("task-r1")
        await w.pass(15) { [] }
        expect(w.saved.remote?.isEmpty == true, "a closed assignment is not watched")

        // An alert that may have arrived stays the last one for as long as the assignment is open, whatever happens between.
        for answer in ["uncertain", "surprise", "refused", "unavailable", "crash"] {
            for between in ["open", "offline", "T3 unreadable", "clear"] {
                let w = World(), start = w.clock
                var reserved = Data()
                w.assign("r1")
                w.linked["wsl/r1"] = ["a1": start]
                w.answer = answer
                if answer == "crash" { w.duringSend = { reserved = try! Data(contentsOf: w.state) } }
                await w.scan([])
                if answer == "crash", !reserved.isEmpty { try! reserved.write(to: w.state) }
                w.duringSend = {}
                await w.pass(600) { [] }
                let failed = ["refused", "unavailable"].contains(answer)
                expect(times(w, start) == (failed ? [0, 120, 240] : [0]), "\(answer): \(times(w, start))")
                w.answer = "steered"
                let count = w.sent.count, table = "orchestration_v2_projection_subagents"
                for _ in 0..<3 {
                    w.clock += 100_000
                    if between == "offline" { w.linked = [:] }
                    if between == "clear" { w.linked["wsl/r1"] = [:] }
                    if between == "T3 unreadable" { w.sql("ALTER TABLE \(table) RENAME TO hidden") }
                    await w.scan([])
                    if between == "T3 unreadable" { w.sql("ALTER TABLE hidden RENAME TO \(table)") }
                    w.linked["wsl/r1"] = ["a1": start]
                    await w.pass(240) { [] }
                }
                expect(w.sent.count == count, "days after \(answer), \(between) between: \(times(w, start))")
                // A new approval is not affected, and the record goes a day after the assignment closed.
                w.linked["wsl/r1"] = ["a1": start, "a2": w.clock]
                await w.pass(15) { [] }
                expect(w.sent.count == count + 1 && w.text(count).contains("1 approval open"), "a new approval after \(answer)")
                w.finish("task-r1")
                await w.pass(15) { [] }
                w.awake(100_000)
                await w.scan([])
                expect(w.saved.incidents.isEmpty, "the history forgets a closed assignment")
            }
        }

        // The history of a version that did not watch linked machines stays readable.
        w = World(); start = w.clock
        w.assign("r1")
        w.linked["wsl/r1"] = ["a1": w.clock]
        try! Data(#"{"last":\#(w.clock - 15),"resumed":0,"incidents":{"a1|approval":{"stage":"lead","target":"lead","outcome":"uncertain","sent":\#(w.clock - 15),"since":\#(w.clock - 15),"seen":\#(w.clock - 15),"event":"","revision":"","attempts":1,"request":"r"}}}"#.utf8).write(to: w.state)
        await w.scan([])
        expect(times(w, start) == [0] && w.saved.incidents.count == 2, "history of an earlier version")

        // The history cannot be saved, so nothing goes out until it can.
        w = World()
        w.assign("r1")
        w.linked["wsl/r1"] = ["a1": w.clock]
        await w.scan([])
        try! FileManager.default.removeItem(at: w.state)
        let folder = w.folder.path
        let writable = { (yes: Bool) in try! FileManager.default.setAttributes([.posixPermissions: yes ? 0o700 : 0o500], ofItemAtPath: folder) }
        writable(false)
        try? await w.deliver()
        writable(true)
        expect(w.sent.count == 1, "no record, no message")

        // Each kind of approval has its own room in the history.
        for remote in [false, true] {
            let w = World(), start = w.clock
            w.assign("r1"); w.assign("r2")
            w.linked = ["wsl/r1": ["a1": w.clock], "wsl/r2": [:]]
            w.request("b1")
            await w.scan([blocked(w)])
            var state = w.saved
            for number in 0..<Limit.incidents - 1 {
                state.incidents[remote ? "remote:x:\(number)|approval" : "old-\(number)|repeat"] = Incident(stage: .lead, target: "other", outcome: "steered",
                    sent: w.clock, since: w.clock, seen: w.clock, event: "", revision: "", attempts: 1, request: "r")
            }
            try! JSONEncoder().encode(state).write(to: w.state)
            w.clock += 120
            w.linked["wsl/r2"] = ["a2": w.clock]
            w.request("b2", in: "w2")
            await w.scan([blocked(w, age: 120), blocked(w, "w2")])
            let text = w.text(1)
            expect(times(w, start) == [0, 120] && text.contains("Worker w1:") && text.contains("Worker taskr1 "), "a full history repeats known approvals: \(text)")
            expect(text.contains("Worker w2:") == remote && text.contains("Worker taskr2 ") != remote, "a full history, linked \(remote): \(text)")
        }
    }

    /// Linked machines can be slow, absent or many. They cost little time, and nobody else's alert.
    static func linkedLimits() async {
        let clock = ContinuousClock()
        // One machine never answers. Its lead still hears about its other workers, and another lead does not even wait.
        var w = World()
        w.remoteTime = .seconds(1)
        w.thread("lead2"); w.thread("x1", under: "lead2", root: "lead2")
        w.request("a1"); w.request("a2", in: "x1")
        w.assign("r1"); w.assign("r2", on: "gone")
        w.linked["wsl/r1"] = ["a3": w.clock]
        w.silent = ["gone/r2"]
        var sentAfter: [String: Duration] = [:]
        let begin = clock.now
        w.duringSend = { [unowned w] in sentAfter[w.sent.last!.thread] = clock.now - begin }
        await w.scan([blocked(w), blocked(w, "x1", age: 0, ["parent": "lead2"])])
        let took = clock.now - begin
        expect(w.sent.count == 2 && took < .seconds(4), "a silent machine: \(w.sent.count) messages in \(took)")
        expect(sentAfter["lead2"].map { $0 < .milliseconds(900) } == true, "a lead without linked workers does not wait: \(sentAfter)")
        let text = w.sent.first { $0.thread == "lead" }?.text ?? ""
        expect(text.contains("Worker w1:") && text.contains("Worker taskr1 ") && !text.contains("taskr2"), text)

        // Most machines never answer. Every worker still gets its turn, and no sweep asks too many or too many at once.
        w = World()
        w.remoteTime = .milliseconds(150)
        for number in 0..<40 {
            w.assign("r\(number)", on: number % 4 == 0 ? "wsl" : "gone")
            if number % 4 == 0 { w.linked["wsl/r\(number)"] = ["a\(number)": w.clock] } else { w.silent.insert("gone/r\(number)") }
        }
        var most = 0
        for _ in 0..<14 {
            let before = w.asked.count
            w.clock += 1
            await w.scan([])
            most = max(most, w.asked.count - before)
        }
        expect(Set(w.asked).count == 40, "every worker is asked within 14 sweeps: \(Set(w.asked).count)")
        expect(most <= Limit.remoteReads && w.mostAtOnce <= Limit.remoteLanes, "\(most) in one sweep, \(w.mostAtOnce) at once")
        for number in stride(from: 0, to: 40, by: 4) {
            expect(w.sent.filter { $0.text.contains("Worker taskr\(number) ") }.count == 1, "worker \(number) beside silent machines")
        }
        // Machines that answer: each sweep asks its limit, and no worker waits longer than three sweeps for its next turn.
        w = World()
        for number in 0..<30 { w.assign("r\(number)"); w.linked["wsl/r\(number)"] = [:] }
        for _ in 0..<9 { w.clock += 15; await w.scan([]) }
        for first in 0..<7 {
            expect(Set(w.asked.dropFirst(first * Limit.remoteReads).prefix(3 * Limit.remoteReads)).count == 30, "turns from sweep \(first)")
        }
        expect(w.asked.count == 9 * Limit.remoteReads, "each sweep uses its limit: \(w.asked.count)")
    }

    /// T3 queues a turn for the lead when a worker asks a question, and cancels it when the question is answered first.
    static func withdrawnTurns() async {
        // The lead's first run, the turns after it, and how an alert reaches the lead. Nil means that it must not.
        typealias Turn = (status: String, started: Int?, completed: Int?)
        let withdrawn: Turn = ("cancelled", nil, -20)
        let cases: [(note: String, run: Turn, later: [Turn], outcome: String?)] = [
            ("a busy lead", ("running", -900, nil), [withdrawn], "steered"),
            ("an idle lead", ("completed", -900, -10), [withdrawn], "notified"),
            ("a run that ended in the same moment", ("completed", -900, -20), [withdrawn], "notified"),
            ("two withdrawn turns", ("completed", -900, -10), [("cancelled", nil, -30), withdrawn], "notified"),
            ("a turn that was cancelled after the run ended", ("completed", -900, -30), [withdrawn], nil),
            ("a turn that started", ("completed", -900, -10), [("cancelled", -25, -20)], nil),
            ("a turn that has no end", ("completed", -900, -10), [("cancelled", nil, nil)], nil),
            ("a run that was stopped with its queue", ("interrupted", -900, -20), [withdrawn], nil),
            ("a run that was cancelled", ("cancelled", -900, -10), [withdrawn], nil),
            ("a run that failed", ("failed", -900, -10), [withdrawn], nil),
            ("another queued turn", ("completed", -900, -10), [withdrawn, ("queued", nil, nil)], nil),
            ("a newer run that was stopped", ("completed", -900, -10), [withdrawn, ("interrupted", -5, -1)], nil),
        ]
        for (note, run, later, outcome) in cases {
            for linked in [true, false] {
                let w = World()
                w.answer = outcome ?? "steered"
                for (index, turn) in ([run] + later).enumerated() { w.turn("lead", index + 1, turn.status, started: turn.started, completed: turn.completed) }
                if linked { w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock] } else { w.request("a1") }
                await w.scan(linked ? [] : [blocked(w)])
                expect(w.sent.map(\.run) == (outcome.map { [$0 == "steered" ? "lead-r1" : nil] } ?? []), "\(note), linked \(linked): \(w.sent)")
                // Only an alert looks past the turn. Other guidance stays held as before.
                let other = World()
                for (index, turn) in ([run] + later).enumerated() { other.turn("lead", index + 1, turn.status, started: turn.started, completed: turn.completed) }
                await other.scan([other.row("duplicate")])
                expect(other.sent.isEmpty, "\(note), other guidance: \(other.sent)")
            }
        }
        // A lead that was interrupted stays so, also when T3 marks its run completed.
        var w = World()
        w.turn("lead", 1, "completed", started: -900, completed: -10); w.turn("lead", 2, "cancelled", completed: -20)
        w.item("lead", "run_interrupt_request", "completed")
        w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
        await w.scan([])
        expect(w.sent.isEmpty, "an interrupted lead: \(w.sent)")
        for change in ["json_remove(payload_json,'$.startedAt')", "json_set(payload_json,'$.completedAt','x')"] {
            let w = World()
            w.turn("lead", 1, "completed", started: -900, completed: -10); w.turn("lead", 2, "cancelled", completed: -20)
            w.sql("UPDATE orchestration_v2_projection_runs SET payload_json=\(change) WHERE run_id='lead-r2'")
            w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
            await w.scan([])
            expect(w.sent.isEmpty, "unclear times, \(change): \(w.sent)")
        }
        // The same turn above a worker on this Mac hides neither its approval nor a real stop.
        for (completed, alerts) in [(nil, 1), (-30, 0)] as [(Int?, Int)] {
            w = World()
            w.turn("w1", 1, completed == nil ? "waiting" : "completed", started: -900, completed: completed); w.turn("w1", 2, "cancelled", completed: -20)
            w.request("a1")
            await w.scan([blocked(w)])
            expect(w.alerts.count == alerts && w.sent.count == alerts, "a worker's withdrawn turn: \(w.sent)")
        }
        w = World()
        w.turn("w1", 1, "running", started: -900); w.turn("w1", 2, "cancelled", completed: -20)
        await w.scan([w.row("overbuild")])
        expect(w.sent.isEmpty && w.advice().hasSuffix("[Delivery: held, newer run]"), "other guidance for the worker: \(w.advice())")
    }

    /// Workers that no lead can hear about, and records that are damaged, cost nobody else an alert.
    static func unwatchedWorkers() async {
        let threads = "orchestration_v2_projection_threads", subagents = "orchestration_v2_projection_subagents"
        let closings = [("archived", "UPDATE \(threads) SET archived_at='x' WHERE thread_id LIKE 'old%'", "UPDATE \(threads) SET archived_at=NULL"),
                        ("deleted", "UPDATE \(threads) SET deleted_at='x' WHERE thread_id LIKE 'old%'", "UPDATE \(threads) SET deleted_at=NULL")]
        for (note, close, reopen) in closings {
            // More old workers than one sweep can ask about, on a machine that is off.
            let w = World()
            w.remoteTime = .milliseconds(150)
            for number in 0..<20 {
                w.thread("old\(number)")
                w.assign("o\(number)", to: "old\(number)", on: "gone")
                w.silent.insert("gone/o\(number)")
            }
            w.sql(close)
            w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
            await w.scan([])
            expect(w.asked == ["wsl/r1"] && w.sent.map(\.thread) == ["lead"], "\(note) leads take no turns: \(w.asked) \(w.sent)")
            w.sql(reopen)
            await w.pass(30) { [] }
            expect(w.asked.contains { $0.hasPrefix("gone/") }, "\(note), then open again")
        }
        // An alert that may have arrived stays the last one, however long its lead was closed.
        for (note, close, reopen) in closings {
            for answer in ["uncertain", "refused"] {
                let w = World()
                w.thread("old")
                w.assign("r1", to: "old"); w.linked["wsl/r1"] = ["a1": w.clock]
                w.answer = answer
                await w.pass(600) { [] }
                let count = w.sent.count, asked = w.asked.count
                expect(count == (answer == "refused" ? 3 : 1), "\(answer): \(w.sent)")
                w.answer = "steered"
                w.sql(close)
                for _ in 0..<3 { w.clock += 100_000; await w.scan([]) }
                expect(w.asked.count == asked, "\(note): nobody is asked")
                w.sql(reopen)
                await w.pass(240) { [] }
                expect(w.asked.count > asked && w.sent.count == count, "\(note) for days after \(answer): \(w.sent)")
                w.linked["wsl/r1"] = ["a1": w.clock, "a2": w.clock]
                await w.pass(15) { [] }
                expect(w.sent.count == count + 1 && w.text(count).contains("1 approval open"), "\(note), then a new approval")
            }
        }
        // A damaged run ID disables its own assignment only. An absent one is normal: T3 did not record the run yet.
        for (value, usable) in [("7", false), ("json('true')", false), ("json('[\"r1\"]')", false), ("json('{\"id\":\"r1\"}')", false), ("''", false),
                                ("NULL", true), (nil, true)] as [(String?, Bool)] {
            let note = "run ID \(value ?? "absent")", w = World()
            w.thread("lead2")
            w.assign("r1"); w.assign("r2", to: "lead2")
            w.linked = ["wsl/r1": ["a1": w.clock], "wsl/r2": ["a2": w.clock]]
            let change = value.map { "json_set(payload_json,'$.remoteChild.runId',\($0))" } ?? "json_remove(payload_json,'$.remoteChild.runId')"
            let damage = "UPDATE \(subagents) SET payload_json=\(change) WHERE subagent_id="
            w.sql(damage + "'task-r1'")
            await w.scan([])
            expect(Set(w.sent.map(\.thread)) == (usable ? ["lead", "lead2"] : ["lead2"]), "\(note): \(w.sent)")
            expect(w.askedRuns == (usable ? ["wsl/r1": [], "wsl/r2": ["r1"]] : ["wsl/r2": ["r1"]]), "\(note): \(w.askedRuns)")
            // Beside a healthy assignment of the same worker, only the healthy one counts.
            let both = World()
            both.assign("r1"); both.assign("r1", run: "r2", task: "task-next", at: -10)
            both.linked["wsl/r1"] = ["a1": both.clock]
            both.sql(damage + "'task-next'")
            await both.scan([])
            expect(both.sent.count == 1 && both.text().contains("Worker \(usable ? "tasknext" : "taskr1") "), "\(note) beside a healthy one: \(both.text())")
            expect(both.askedRuns == ["wsl/r1": usable ? [] : ["r1"]], "\(note) beside a healthy one: \(both.askedRuns)")
        }
        // Damage does not make Lookout forget an alert that may have arrived.
        let w = World()
        w.assign("r1"); w.linked["wsl/r1"] = ["a1": w.clock]
        w.answer = "uncertain"
        await w.scan([])
        w.sql("UPDATE \(subagents) SET payload_json=json_set(payload_json,'$.remoteChild.runId',7)")
        w.clock += 100_000
        await w.scan([])
        w.sql("UPDATE \(subagents) SET payload_json=json_set(payload_json,'$.remoteChild.runId','r1')")
        await w.pass(240) { [] }
        expect(w.sent.count == 1, "damaged for a day: \(w.sent)")
    }

    /// Every sequence of five steps, 60 s apart, against a model that knows only the requirements.
    static func approvalSequences(linked: Bool = false) async {
        enum Step: String { case wait, close, replace, busyLead, offline, unconfirmed }
        let steps: [Step] = [.wait, .close, .replace, linked ? .offline : .busyLead, .unconfirmed], length = 5, shards = 4
        var total = 1
        for _ in 0..<length { total *= steps.count }
        let count = total
        // Each shard has its own database and folder, so the shards share nothing.
        let wrong = await withTaskGroup(of: [String].self) { group in
            for shard in 0..<shards {
                group.addTask {
                    var wrong: [String] = []
                    let w = World()
                    defer { try? FileManager.default.removeItem(at: w.folder) }
                    for number in stride(from: shard, to: count, by: shards) {
                        if let note = await sequence(number, w) { wrong.append(note) }
                    }
                    return wrong
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
        for note in wrong.sorted().prefix(3) { print("  \(note)") }
        expect(wrong.isEmpty, "\(wrong.count) wrong approval sequences")

        /// What went wrong, or nil.
        @Sendable func sequence(_ number: Int, _ w: World) async -> String? {
            var path: [Step] = [], rest = number
            for _ in 0..<length { path.append(steps[rest % steps.count]); rest /= steps.count }

            // The requirements alone say when an alert is due.
            var open = true, last: Int?, confirmed = true, expected: [Int] = []
            for (index, step) in path.enumerated() {
                if step == .close {
                    if !open { return nil }  // The same as waiting.
                    open = false
                }
                if step == .replace { open = true; last = nil; confirmed = true }
                let time = index * 60, due = open && confirmed && step != .offline && (last.map { time - $0 >= 120 } ?? true)
                if step == .unconfirmed, !due { return nil }  // The same as waiting: nothing goes out.
                if due { expected.append(time); last = time; confirmed = step != .unconfirmed }
            }

            // A new database for each sequence costs more than the checks do.
            try? FileManager.default.removeItem(at: w.state)
            w.sent = []
            w.sql("DELETE FROM orchestration_v2_projection_runtime_requests; DELETE FROM orchestration_v2_projection_turn_items WHERE type='approval_request'")
            w.clock += 1000
            let start = w.clock
            var id = 1, opened = start, isOpen = true
            if linked { if number < shards { w.assign("r1") } } else { w.request("a1") }
            for step in path {
                w.answer = step == .unconfirmed ? "uncertain" : "steered"
                if linked {
                    if step == .close || step == .replace { isOpen = step == .replace }
                    if step == .replace { id += 1 }
                    w.linked["wsl/r1"] = step == .offline ? nil : isOpen ? ["a\(id)": start] : [:]
                    await w.scan([])
                    w.clock += 60
                    continue
                }
                if step == .close || step == .replace { w.close("a\(id)") }
                if step == .replace { id += 1; opened = w.clock; w.request("a\(id)") }
                var rows = [blocked(w, age: w.clock - opened, ["event": "e\(w.clock)"])]
                if step == .busyLead { rows.append(w.row("duplicate", "w2")) }
                await w.scan(rows)
                w.clock += 60
            }
            let got = w.alerts.map { $0.time - start }
            return got == expected ? nil : "sequence \(path.map(\.rawValue)): alerts at \(got), not \(expected)"
        }
    }

    static func pauses() async {
        // After sleep, silence proves nothing until a run has had time to continue. A finished result still counts.
        for (code, waits) in [("quiet", true), ("check_command", true), ("not_started", true), ("reconcile", true), ("scope", true), ("repeated_overbuild", true), ("handoff", false), ("duplicate", false)] {
            let w = world(for: code)
            await w.scan([])
            w.clock += 7200
            await w.scan([w.row(code)])
            expect(w.sent.isEmpty == waits, "\(code) after sleep")
            await w.pass(165) { [w.row(code)] }
            expect(w.sent.isEmpty == waits, "\(code) is still settling")
            await w.pass(15) { [w.row(code)] }
            expect(w.sent.count == 1, "\(code) has settled")
        }
        // Repeated extra work waits too, also when the worker already had a message.
        var w = World()
        await w.scan([w.row("overbuild")])
        w.clock += 300
        let busy = { [w.row("repeated_overbuild", "w1", ["event": "step \(w.clock)"])] }
        await w.scan(busy())
        await w.pass(165, busy)
        expect(w.sent.map(\.thread) == ["w1"], "repeated extra work is still settling: \(w.sent.map(\.thread))")
        await w.pass(15, busy)
        expect(w.sent.map(\.thread) == ["w1", "lead"], "repeated extra work has settled: \(w.sent.map(\.thread))")
        // Sleep is not time that a worker ignored a message.
        w = World()
        await w.scan([w.row("repeat")])
        w.clock += 7200
        await w.scan([w.row("repeat")])
        await w.pass(165) { [w.row("repeat")] }
        expect(w.sent.count == 1, "no escalation because of sleep")
        await w.pass(15) { [w.row("repeat")] }
        expect(w.sent.count == 2, "no progress after sleep either")

        for (count, quiet, sends) in [(3, 400, false), (2, 400, true), (3, 700, true)] {
            let w = World()
            await w.scan((1...count).map { w.row("quiet", "w\($0)", ["quiet": quiet + $0]) })
            expect(w.sent.isEmpty != sends, "\(count) runs quiet since the same moment, \(quiet) s")
        }
    }

    static func files() async {
        // Old, future and overlapping deliveries change nothing.
        for offset in [-46, 1] {
            let w = World()
            try! JSONSerialization.data(withJSONObject: [w.row("duplicate", "w1", ["observed": w.clock + offset])]).write(to: w.latest)
            let before = try! Data(contentsOf: w.latest)
            try! await w.deliver()
            expect(w.sent.isEmpty, "scan at \(offset)")
            expect(try! Data(contentsOf: w.latest) == before, "a stale report keeps its bytes")
        }
        var w = World()
        let lock = open(w.folder.appending(path: "steering.lock").path, O_RDWR | O_CREAT, 0o600)
        flock(lock, LOCK_EX)
        await w.scan([w.row("duplicate")])
        expect(w.sent.isEmpty && w.status() == "missing", "another delivery holds the lock")
        close(lock)
        await w.scan([w.row("duplicate")])
        expect(w.sent.count == 1, "the lock is free")

        // The status replaces the one that a cached row carries, and every other field survives.
        await w.pass(60) { [w.row("duplicate", "w1", ["advice": w.advice(), "delivery": "held"]), w.row("", "w2", ["advice": "", "delivery": "steered"])] }
        expect(w.advice() == "CANARY advice. [Delivery: lead steered]", w.advice())
        expect(w.status(1) == "" && w.advice(1) == "", "no signal, no status")
        var plain = w.report[0], source = w.row("duplicate")
        for key in ["advice", "delivery"] { plain[key] = nil; source[key] = nil }
        expect(NSDictionary(dictionary: plain) == NSDictionary(dictionary: source), "other fields")

        // A newer scan wins over the status.
        w = World()
        let newer = Data("[]".utf8), file = w.latest
        w.duringSend = { try! newer.write(to: file) }
        await w.scan([w.row("duplicate")])
        expect(w.sent.count == 1, "sent")
        expect(try! Data(contentsOf: file) == newer, "newer scan kept")

        // Without readable history or T3 state, nothing goes out.
        w = World()
        try! Data("{".utf8).write(to: w.state)
        try! JSONSerialization.data(withJSONObject: [w.row("duplicate")]).write(to: w.latest)
        do { try await w.deliver(); expect(false, "damaged history") } catch { expect(w.sent.isEmpty, "damaged history") }
        w = World()
        w.sql("DROP TABLE orchestration_v2_projection_subagents")
        await w.scan([w.row("duplicate")])
        expect(w.sent.isEmpty && w.advice().hasSuffix("[Delivery: held, T3 unreadable]"), w.advice())
    }

    /// The size of a task is not a signal. Five review and fix rounds send nothing, and other guidance still goes out.
    static func largeTask() async {
        let w = World()
        w.sql("""
            ALTER TABLE orchestration_v2_projection_subagents ADD COLUMN payload_json TEXT DEFAULT '{}';
            CREATE TABLE orchestration_v2_projection_checkpoints(thread_id TEXT, ordinal_within_scope INTEGER, app_run_ordinal INTEGER,
              status TEXT, captured_at TEXT, payload_json TEXT);
            INSERT INTO orchestration_v2_projection_turn_items(thread_id,run_id,type,status,updated_at,payload_json)
              VALUES('lead','lead-r1','user_message','completed','\(w.iso(-1000))','{"createdBy":"user","inputIntent":"turn_start"}');
            """)
        for round in 0..<5 {
            let start = -900 + round * 100
            w.sql("""
                INSERT INTO orchestration_v2_projection_subagents(thread_id,child_thread_id,status,started_at,completed_at,updated_at,payload_json)
                  VALUES('lead','r\(round)','completed','\(w.iso(start))','\(w.iso(start + 30))','\(w.iso(start + 30))',
                  '{"prompt":"Act as the review sub-agent for this task. Read the diff."}');
                """)
            w.item("w1", "file_change", "completed", at: start + 60)
        }
        await w.scan([w.row("", "lead"), w.row("", "w1")])
        expect(w.sent.isEmpty, "a large task sends nothing: \(w.sent)")
        // History from a version that sent size reminders stays readable.
        var old = w.saved
        old.incidents["lead-r1|limits"] = Incident(stage: .solo, target: "lead", outcome: "steered", sent: w.clock - 300, since: w.clock - 300,
                                                   seen: w.clock, event: "e1", revision: "v1", attempts: 1, request: "lookout-old")
        try! JSONEncoder().encode(old).write(to: w.state)
        await w.scan([w.row("risk", "lead"), w.row("scope", "w1")])
        expect(w.sent.map(\.thread) == ["lead", "w1"], "other guidance in a large task: \(w.sent)")
    }

    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Random scans, outcomes, pauses and changes in T3. Checks every message against the requirements.
    static func simulate(_ seed: UInt64) async {
        var random = Random(state: seed)
        let w = World(), threads = ["lead", "w1", "w2", "w3"]
        var pending: Set<String> = [], idle: Set<String> = [], stopped: Set<String> = [], event = 0
        var last: [String: Int] = [:], issues: [String: [(time: Int, stage: String, outcome: String)]] = [:]
        let family = { (code: String) in
            ["enough", "scope", "overbuild", "repeated_overbuild"].contains(code) ? "scope" : ["investigate", "check_command", "slow", "quiet"].contains(code) ? "stall" : code
        }
        for _ in 0..<250 {
            w.clock += Int.random(in: 0..<40, using: &random) == 0 ? 1000 : 15
            for thread in threads {
                // Blocking states start rarely and end soon, so that most scans can still send.
                let dice = Int.random(in: 0..<30, using: &random)
                if dice == 0 { pending.insert(thread) } else if dice > 24 { pending.remove(thread) }
                if dice == 1 { idle.insert(thread) } else if dice > 24 { idle.remove(thread) }
                if dice == 2 { stopped.insert(thread) } else if dice > 24 { stopped.remove(thread) }
                if dice == 3 { event += 1 }
                w.run(thread, is: stopped.contains(thread) ? "interrupted" : idle.contains(thread) ? "completed" : "running")
            }
            w.sql("DELETE FROM orchestration_v2_projection_runtime_requests; DELETE FROM orchestration_v2_projection_turn_items WHERE type='user_input_request'")
            for thread in pending { w.question("q-\(thread)", in: thread, at: -90) }
            w.answer = ["steered", "steered", "steered", "uncertain", "unavailable", "refused"].randomElement(using: &random)!
            var codes: [String: String] = [:]
            for thread in threads { codes[thread] = Bool.random(using: &random) ? (leadFirst + workerFirst).randomElement(using: &random)! : "" }
            let count = w.sent.count
            await w.scan(threads.map { w.row(codes[$0]!, $0, ["event": "e\(event)", "revision": "v\(event / 9)"]) })

            for message in w.sent[count...] {
                let to = message.thread, note = "seed \(seed): \(message)"
                expect(!pending.contains(to), "open request, \(note)")
                expect(!stopped.contains(to), "interrupted, \(note)")
                expect((idle.contains(to) ? to == "lead" && message.run == nil : message.run == "\(to)-r1") && message.after == nil, "run, \(note)")
                expect(message.time - last[to, default: 0] >= 120, "cooldown, \(note)")
                expect(!message.text.contains("CANARY") && message.text.hasPrefix("[Lookout]\n"), "text, \(note)")
                last[to] = message.time
                let about = threads.filter { message.text.contains($0 == to ? "- This run:" : "- Worker \($0):") }
                expect(!about.isEmpty, "subject, \(note)")
                for thread in about {
                    let code = codes[thread]!, key = "\(thread) \(family(code))", stage = to == thread ? "self" : "lead"
                    expect(!stopped.contains(thread), "interrupted subject, \(note)")
                    let earlier = issues[key, default: []].last
                    if let earlier, message.time - earlier.time < 600 {
                        let failed = ["unavailable", "refused"].contains(earlier.outcome)
                        expect(failed || earlier.stage == "self" && stage == "lead", "repeated, \(note)")
                    }
                    if stage == "lead", workerFirst.contains(code), !idle.contains(thread) {
                        expect(earlier?.stage == "self" || earlier?.stage == "lead", "lead before worker, \(note)")
                    }
                    issues[key, default: []].append((message.time, stage, w.answer))
                }
            }
        }
        expect(w.sent.count > 10, "seed \(seed) sent only \(w.sent.count)")
    }
}

// MARK: - Workers on linked machines that show no progress

/// A worker on a linked machine, as its T3 shows it. That machine's clock is 37 minutes slow. Text is a canary.
final class Remote {
    unowned let w: World
    let key: String
    var run = "r1", phase = RemoteActivity.Phase.active, waits: Hold?, complete = true, project = "CANARY-p"
    var items: [RemoteActivity.Item] = [], tasks: [RemoteActivity.Task] = [], next = 0
    /// How many of the latest items the first look and the second one show. Nil is all of them.
    var first: Int?, second: Int?

    /// With an open assignment of `lead`, and one finished step.
    init(_ w: World, _ worker: String = "x1", to lead: String = "lead", on machine: String = "wsl", run: String = "r1") {
        (self.w, key, self.run) = (w, "\(machine)/\(worker)", run)
        w.assign(worker, to: lead, on: machine, run: run)
        w.linked[key] = [:]
        step("start", .work)
    }

    /// Adds an item of the current run, or changes it.
    func step(_ id: String, _ kind: RemoteActivity.Kind, _ status: String = "completed", command: String? = nil, ago: Int = 0) {
        put("CANARY%3Aitem%3A\(id)", kind, status, command: command, at: w.clock - 2220 - ago)
    }

    /// The same with the whole ID and the other machine's time, in seconds.
    func put(_ id: String, _ kind: RemoteActivity.Kind, _ status: String = "completed", command: String? = nil, at time: Int) {
        let index = items.firstIndex { $0.id == id }
        if index == nil { next += 1 }
        let item = RemoteActivity.Item(id: id, run: run, position: index.map { items[$0].position } ?? next, kind: kind, status: status, updated: time * 1000, command: command)
        if let index { items[index] = item } else { items.append(item) }
        show()
    }

    /// The turn ends normally. With `waiting`, T3 wakes the worker when this background command ends.
    func end(_ phase: RemoteActivity.Phase = .completed, waiting: String? = nil) {
        self.phase = phase
        tasks = waiting.map { [.init(id: $0, run: run, awaited: true)] } ?? []
        show()
    }

    func turn(_ run: String, _ phase: RemoteActivity.Phase = .active) {
        (self.run, self.phase) = (run, phase)
        show()
    }

    /// Adds items that say nothing about the work, such as checkpoints. They fill the page too.
    func ignored(_ count: Int) { next += count; show() }

    func show() {
        func page(_ count: Int?) -> RemoteActivity {
            let first = next - (count ?? next) + 1, shown = items.filter { $0.position >= first }, whole = shown.count == items.count
            return RemoteActivity(project: project, run: run, phase: phase, waits: waits, items: shown, complete: complete && whole,
                                  first: whole ? 0 : first, last: next, tasks: tasks)
        }
        w.doing[key] = page(first)
        w.deeper[key] = page(second)
    }

    var watch: RemoteWatch? { w.saved.remote?.values.compactMap(\.watch).max { $0.checked < $1.checked } }
}

extension World {
    /// Messages about a worker that shows no progress.
    var stalls: [Sent] { sent.filter { $0.text.contains("no new progress from a worker") } }
    /// Seconds from `start` to each of them.
    func stalls(since start: Int) -> [Int] { stalls.map { $0.time - start } }
    var savedText: String { String(decoding: try! Data(contentsOf: state), as: UTF8.self) }
    func idle() { run("lead", is: "completed"); answer = "notified" }
}

extension SteeringTests {
    /// The states in which a worker can be stuck, and what the lead reads.
    static let stuck: [(signal: Diagnosis, fact: String, enter: (Remote) -> Void)] = [
        (.silent, "run active, no new step seen for 5m", { $0.step("s1", .talk) }),
        (.command, "a command open, no new output or step seen for 5m", { $0.step("c1", .command, "running") }),
        (.background, "turn ended to wait for a command in the background, no change seen for 5m", { $0.step("c1", .command, "running"); $0.end(waiting: "c1") }),
        (.notStarted, "task accepted, no start seen for 5m", { $0.items = []; $0.turn("r1", .unstarted) }),
        (.unclosed, "run ended with nothing pending, but its assignment is still open after 5m", { $0.end() }),
        (.failed, "run failed with nothing pending, but its assignment is still open after 5m", { $0.end(.failed) }),
        (.repeated, "the same command failed at least 3 times in a row, nothing else new for 5m", { r in (1...3).forEach { r.step("c\($0)", .command, "failed", command: "CANARY make") } }),
    ]

    /// 2 January 2027, a worker on WSL. Its command hung, its turn ended to wait for it, and its idle lead heard nothing.
    static func stallReplay() async {
        func at(_ time: String) -> Int { Int(try! Date("2027-01-02T\(time)Z", strategy: .iso8601).timeIntervalSince1970) }
        for offset in [0, 3, 7, 11, 14] {
            let w = World()
            w.clock = at("07:30:00")
            w.turn("lead", 1, "completed", started: -9000, completed: -8000)
            w.turn("lead", 46, "completed", started: -600, completed: -300)
            w.turn("lead", 47, "completed", started: -200, completed: -100)
            w.answer = "notified"
            let r = Remote(w, "CANARY-worker", run: "run-1")
            var events: [(Int, () -> Void)] = [
                (at("07:38:20"), { r.step("f65", .work) }),
                (at("07:38:26"), { r.step("call_66", .command, "running") }), // Cut short, so its text is unknown.
                (at("07:38:50"), { r.step("m67", .talk); r.end(waiting: "call_66") }),
                (at("07:44:41"), { w.turn("lead", 48, "running", started: 0) }),
                (at("07:50:21"), { w.assign("CANARY-worker", run: "run-2", task: "task-follow-up", at: 0); r.turn("run-2"); r.step("m70", .direction) }),
                (at("07:50:32"), { r.run = "run-1"; r.step("call_66", .command, "failed"); r.tasks = []; r.turn("run-2"); r.step("f71", .work) }),
                (at("07:51:10"), { r.step("m72", .talk); r.end(); w.finish("task-CANARY-worker"); w.finish("task-follow-up") }),
            ]
            var diagnosed: Int?
            w.clock = at("07:36:00") + offset
            while w.clock < at("08:05:00") {
                while let next = events.first, next.0 <= w.clock { next.1(); events.removeFirst() }
                await w.scan([])
                if diagnosed == nil, r.watch?.signal == .background { diagnosed = w.clock }
                w.clock += 15
            }
            let wake = w.sent.first
            expect(w.sent.count == 1 && w.stalls.count == 1, "the incident, scans at +\(offset): one message, not \(w.sent)")
            expect((at("07:43:50")...at("07:44:05")).contains(wake?.time ?? 0), "the lead hears at 07:43:50, not \((wake?.time ?? 0) - at("07:43:50")) s later")
            expect(wake?.thread == "lead" && wake?.run == nil && wake?.after == "lead-r47" && wake?.workers == true, "one new turn of the idle lead after its latest run: \(String(describing: wake))")
            expect((at("07:40:50")...at("07:41:20")).contains(diagnosed ?? 0), "the cause is in the history after 120 s")
            expect(w.text().contains("turn ended to wait for a command in the background, no change seen for 5m") && !w.text().contains("CANARY") && !w.savedText.contains("CANARY"), w.text())
            expect(w.confirmed.count == 1, "one second look: \(w.confirmed.count)")
        }
    }

    static func stallSignals() async {
        for (signal, fact, enter) in stuck {
            for idle in [true, false] {
                let w = World()
                if idle { w.idle() }
                let r = Remote(w)
                await w.scan([])
                w.clock += 15
                let start = w.clock
                enter(r)
                await w.scan([])
                await w.pass(105) { [] }
                expect(r.watch?.signal == nil && w.sent.isEmpty, "\(signal), nothing before 120 s: \(w.sent)")
                await w.pass(15) { [] }
                expect(r.watch?.signal == signal && r.watch?.hold == "too early" && w.sent.isEmpty, "\(signal), diagnosis at 120 s: \(String(describing: r.watch))")
                await w.pass(165) { [] }
                expect(w.sent.isEmpty && w.confirmed.isEmpty, "\(signal), no message and no second look before 300 s: \(w.sent)")
                await w.pass(15) { [] }
                expect(w.stalls(since: start) == [300] && w.sent[0].thread == "lead" && w.sent[0].run == (idle ? nil : "lead-r1"), "\(signal), idle \(idle): \(w.sent)")
                expect(w.sent.first?.after == (idle ? "lead-r1" : nil) && w.sent.first?.workers == idle, "\(signal), idle \(idle): the new turn is pinned")
                let text = w.text()
                expect(text.hasPrefix("[Lookout]\n") && text.contains("- Worker taskx1 on a linked machine: \(fact)") && text.contains("\nNext: Check the log, process or result"), text)
                expect(text.contains("output can be buffered") && text.contains("Do not start a second copy, and do not stop the work because of the time alone"), text)
                expect(!text.contains("CANARY") && !w.savedText.contains("CANARY") && !text.localizedCaseInsensitiveContains("approval"), text)
                expect(r.watch?.hold == "already reported" && w.report.isEmpty, "\(signal): \(String(describing: r.watch))")
                await w.pass(3600) { [] }
                expect(w.sent.count == 1 && w.confirmed.count == 1, "\(signal), one message for one state: \(w.stalls(since: start))")
            }
        }
        // Two days later, the history still knows the message.
        let w = World(), r = Remote(w)
        r.step("c1", .command, "running")
        await w.scan([])
        await w.pass(300) { [] }
        for _ in 0..<50 { w.clock += 3600; await w.scan([]) }
        await w.pass(900) { [] }
        expect(w.stalls.count == 1, "a command that stays open for two days: \(w.stalls.count)")
        w.finish("task-x1")
        await w.scan([])
        expect(w.saved.remote?.isEmpty == true && w.saved.incidents.isEmpty, "a closed assignment takes its old history with it")
    }

    static func stallProgress() async {
        /// Starts with an open command or none, and changes something every 60 s. Returns the messages in 20 minutes.
        func drive(command: Bool, _ change: (Remote, Int) -> Void) async -> Int {
            let w = World(), r = Remote(w)
            if command { r.step("c1", .command, "running") }
            await w.scan([])
            for minute in 1...20 { change(r, minute); await w.pass(60) { [] } }
            return w.stalls.count
        }
        let changes: [(note: String, command: Bool, sends: Int, change: (Remote, Int) -> Void)] = [
            ("new output of the command", true, 0, { r, _ in r.step("c1", .command, "running") }),
            ("new steps beside the command", true, 0, { r, n in r.step("f\(n)", .work) }),
            ("one command after the other", false, 0, { r, n in r.step("c\(n - 1)", .command); r.step("c\(n)", .command, "running") }),
            ("messages without a command", false, 0, { r, n in r.step("m\(n)", .talk) }),
            ("messages while a command is open", true, 1, { r, n in r.step("m\(n)", .talk) }),
            ("new instructions", true, 0, { r, n in r.step("u\(n)", .direction) }),
            ("other failures", false, 0, { r, n in r.step("c\(n)", .command, "failed", command: "CANARY \(n)") }),
            ("one failure again and again", false, 1, { r, n in r.step("m\(n)", .talk); r.step("c\(n)", .command, "failed", command: "CANARY make") }),
            ("a failure with an edit before each try", false, 0, { r, n in r.step("f\(n)", .work); r.step("c\(n)", .command, "failed", command: "CANARY make") }),
            ("a failure that is unknown, because T3 cut the command", false, 0, { r, n in r.step("c\(n)", .command, "failed") }),
            ("nothing", true, 1, { _, _ in }),
        ]
        for (note, command, sends, change) in changes {
            let count = await drive(command: command, change)
            expect(count == sends, "\(note): \(count) messages")
        }
        // A retry that is open at the time of the scan is the same loop.
        var w = World(), r = Remote(w)
        for n in 1...20 {
            r.step("c\(n)", .command, "running", command: "CANARY make")
            await w.pass(30) { [] }
            r.step("c\(n)", .command, "failed", command: "CANARY make")
            await w.pass(30) { [] }
        }
        expect(w.stalls.count == 1 && w.text().contains("failed at least 3 times"), "a loop of retries: \(w.stalls.map(\.text))")

        // The linked machine's clock does not count, and neither does the time before Lookout first looked.
        for skew in [-86400, -3000, 0, 3000, 86400] {
            w = World(); r = Remote(w)
            r.items = []
            r.put("c1", .command, "running", at: w.clock + skew)
            let start = w.clock
            await w.scan([])
            await w.pass(600) { [] }
            expect(w.stalls(since: start) == [300], "a clock that differs by \(skew) s: \(w.stalls(since: start))")
        }

    }

    static func stallWaits() async {
        // Whatever explains the silence stops the clock. Afterwards it starts again.
        var w: World, r: Remote
        for reason in [Hold.request, .needsUser, .delegates, .monitor, .otherWork, .closed, .interrupted, .newerRun, .unclear] {
            w = World(); r = Remote(w)
            r.step("c1", .command, "running")
            await w.scan([])
            await w.pass(240) { [] }
            r.waits = reason; r.show()
            await w.pass(1200) { [] }
            expect(w.sent.isEmpty && r.watch?.hold == reason.rawValue && r.watch?.signal == nil, "\(reason) explains it: \(String(describing: r.watch))")
            r.waits = nil; r.show()
            let clear = w.clock + 15
            await w.pass(900) { [] }
            expect(w.stalls(since: clear) == [300], "after \(reason): \(w.stalls(since: clear))")
        }
        // Background work that is not certainly the wait of this run.
        for (note, tasks) in [("nobody waits for it", [.init(id: "c1", run: "r1", awaited: false)]), ("an earlier run's", [.init(id: "c1", run: "r0", awaited: true)]),
                              ("no run", [.init(id: "c1", run: nil, awaited: true)]), ("one without a run", [.init(id: "c1", run: "r1", awaited: true), .init(id: "c2", run: nil, awaited: true)]),
        ] as [(String, [RemoteActivity.Task])] {
            for phase in [RemoteActivity.Phase.completed, .failed] {
                w = World(); r = Remote(w)
                r.end(phase)
                r.tasks = tasks; r.show()
                await w.pass(1200) { [] }
                expect(w.sent.isEmpty && r.watch?.signal == nil, "background work, \(note), \(phase): \(w.sent)")
            }
        }

        // Time without an answer is no evidence. A short gap is normal when many workers share the turns.
        for (note, seconds, restarts) in [("a short gap", 60, false), ("a long gap", 120, true)] {
            w = World(); r = Remote(w)
            r.step("c1", .command, "running")
            let start = w.clock
            await w.scan([])
            await w.pass(150) { [] }
            let page = w.doing[r.key]
            w.doing[r.key] = nil
            await w.pass(seconds) { [] }
            expect(r.watch?.hold == "T3 unreadable", "\(note): \(String(describing: r.watch))")
            w.doing[r.key] = page
            let back = w.clock + 15
            await w.pass(900) { [] }
            expect(w.stalls(since: restarts ? back : start) == [300], "\(note): \(w.stalls(since: start))")
        }
        w = World(); r = Remote(w)
        r.step("c1", .command, "running")
        await w.scan([])
        await w.pass(240) { [] }
        w.clock += 3600
        let awake = w.clock
        await w.scan([])
        await w.pass(900) { [] }
        expect(w.stalls(since: awake) == [300], "after this Mac slept: \(w.stalls(since: awake))")

        // A provider outage quiets several workers at the same moment.
        for apart in [0, 60] {
            w = World()
            var all: [Remote] = []
            for n in 1...3 { all.append(Remote(w, "y\(n)")) }
            await w.scan([])
            for r in all { await w.pass(apart) { [] }; r.step("s", .work) }
            let start = w.clock
            await w.pass(1500) { [] }
            let first = w.stalls.first.map { $0.time - start } ?? 0
            expect(apart == 0 ? first == 615 : first == 195, "three workers \(apart) s apart: \(w.stalls(since: start))")
        }
    }

    static func stallDurations() async {
        /// Runs a command to its end. Returns the messages meanwhile.
        func drive(_ r: Remote, _ id: String, _ seconds: Int, _ command: String?, ends status: String = "completed") async -> [Int] {
            let w = r.w, count = w.stalls.count, start = w.clock + 15
            r.step(id, .command, "running", command: command)
            await w.pass(seconds) { [] }
            r.step(id, .command, status, command: command)
            await w.scan([])
            return Array(w.stalls(since: start).dropFirst(count))
        }
        var w = World(), r = Remote(w)
        for (n, seconds) in [30, 120, 240, 285].enumerated() {
            let sent = await drive(r, "h\(n)", seconds, nil)
            expect(sent.isEmpty, "a healthy command of \(seconds) s: \(sent)")
        }
        // A command that passed before may take three times as long. Then the message names the usual time.
        for usual in [150, 240] {
            w = World(); r = Remote(w)
            for n in 0..<3 { _ = await drive(r, "p\(n)", usual, "CANARY test") }
            expect(w.sent.isEmpty && w.saved.passes?.count == 1 && !w.savedText.contains("CANARY"), "\(usual): \(w.savedText)")
            let sent = await drive(r, "slow", 1500, "CANARY test")
            expect(sent == [usual * 3], "a command that takes \(usual) s: \(sent)")
            expect(w.text().contains("earlier passes took about \(usual / 60)m"), w.text())
        }
        // Only the exact command in the same project on the same machine counts, and only when it passed.
        let others: [(note: String, change: (Remote) -> Void, command: String?, ends: String)] = [
            ("another command", { _ in }, "CANARY test 2", "completed"), ("a command that T3 cut short", { _ in }, nil, "completed"),
            ("another project", { $0.project = "q" }, "CANARY test", "completed"), ("an unknown project", { $0.project = "" }, "CANARY test", "completed"),
            ("a failure", { _ in }, "CANARY test", "failed"), ("a cancelled command", { _ in }, "CANARY test", "cancelled"),
        ]
        for (note, change, command, status) in others {
            w = World(); r = Remote(w)
            _ = await drive(r, "p1", 240, "CANARY test", ends: status)
            change(r)
            let sent = await drive(r, "slow", 900, command)
            expect(sent == [300], "\(note): \(sent)")
        }
        w = World()
        var first = Remote(w, "y1", on: "m1")
        await w.scan([])
        _ = await drive(first, "p1", 240, "CANARY test")
        first.end(); w.finish("task-y1")
        first = Remote(w, "y2", on: "m2")
        let elsewhere = await drive(first, "slow", 600, "CANARY test")
        first.end(); w.finish("task-y2")
        let again = Remote(w, "y3", on: "m1"), here = await drive(again, "slow", 900, "CANARY test")
        expect(elsewhere == [300] && here == [720], "another machine, and another worker on the same one: \(elsewhere) \(here)")

        // One odd pass does not count, a gap hides the duration, and the history is bounded.
        w = World(); r = Remote(w)
        for (n, seconds) in [120, 120, 120, 120, 1200].enumerated() { _ = await drive(r, "p\(n)", seconds, "CANARY test") }
        let count = w.stalls.count, sent = await drive(r, "slow", 900, "CANARY test")
        expect(count == 1 && sent == [360], "one odd pass: \(count) \(sent)")
        w = World(); r = Remote(w)
        r.step("c1", .command, "running", command: "CANARY test")
        await w.pass(60) { [] }
        w.clock += 600
        await w.scan([])
        r.step("c1", .command, command: "CANARY test")
        await w.pass(30) { [] }
        expect(w.saved.passes == nil, "a pass that Lookout did not see is unknown: \(w.savedText)")
        var state = w.saved
        state.passes = Dictionary(uniqueKeysWithValues: (0..<500).map { ("old\($0)", Passes(times: [200], seen: w.clock - 1000 + $0)) })
        state.passes?["ancient"] = Passes(times: [200], seen: w.clock - 31 * 86400)
        try! JSONEncoder().encode(state).write(to: w.state)
        for n in 0..<7 { _ = await drive(r, "q\(n)", 105 + 15 * n, "CANARY test") }
        let passes = w.saved.passes ?? [:]
        expect(passes.count == 500 && passes["ancient"] == nil && passes["old0"] == nil && passes["old1"] != nil && passes.values.map(\.times.count).max() == 5, "the history of passes is bounded: \(passes.count)")
    }

    /// What changed between the first look and the message decides.
    static func stallRaces() async {
        func world() async -> (World, Remote) {
            let w = World(), r = Remote(w)
            w.idle()
            r.step("c1", .command, "running"); r.end(waiting: "c1")
            await w.scan([])
            await w.pass(285) { [] }
            expect(w.sent.isEmpty && w.confirmed.isEmpty, "not due yet")
            return (w, r)
        }
        let changes: [(note: String, change: (World, Remote) -> Void)] = [
            ("the command passed", { $1.run = "r1"; $1.step("c1", .command); $1.end() }), ("the command has new output", { $1.step("c1", .command, "running") }),
            ("the worker went on", { $1.turn("r2") }), ("the worker got a message", { $1.step("u1", .direction) }), ("the run was stopped", { $1.waits = .interrupted; $1.show() }),
            ("a request opened", { $1.waits = .request; $1.show() }), ("a subagent started", { $1.waits = .delegates; $1.show() }),
            ("nobody waits for the command now", { $1.tasks = []; $1.show() }), ("the machine went offline", { w, r in w.doing[r.key] = nil }),
            ("the assignment got its result", { w, _ in w.finish("task-x1") }), ("the lead cancelled it", { w, _ in w.finish("task-x1", "cancelled") }),
            ("the lead gave the worker more work", { w, _ in w.assign("x1", run: "r2", task: "task-new") }),
            ("the user spoke to the lead", { w, _ in w.say("lead", "wait") }), ("the lead has its own request", { w, _ in w.request("b1", in: "lead") }),
            ("the lead was stopped", { w, _ in w.run("lead", is: "interrupted") }), ("the lead failed", { w, _ in w.run("lead", is: "failed") }),
            ("the lead is starting", { w, _ in w.turn("lead", 2, "starting", started: 0) }), ("the lead has a queued turn", { w, _ in w.turn("lead", 2, "queued") }),
            ("the lead waits for the user", { w, _ in w.sql("""
                UPDATE orchestration_v2_projection_runs SET payload_json=json_set(payload_json,'$.providerThreadId','pt-lead') WHERE run_id='lead-r1';
                INSERT INTO orchestration_v2_projection_provider_threads VALUES('pt-lead','lead',1,
                  '{"pendingBackgroundTasks":[{"taskId":"b1","kind":"command","awaited":true,"needsUserAction":true}]}','\(w.iso())')
                """) }),
            ("the lead was archived", { w, _ in w.sql("UPDATE orchestration_v2_projection_threads SET archived_at='x' WHERE thread_id='lead'") }),
            ("the lead was settled", { w, _ in w.sql("UPDATE orchestration_v2_projection_threads SET payload_json=json_set(payload_json,'$.settledOverride','settled') WHERE thread_id='lead'") }),
            ("the lead was snoozed", { w, _ in w.sql("UPDATE orchestration_v2_projection_threads SET payload_json=json_set(payload_json,'$.snoozedUntil','\(w.iso(600))') WHERE thread_id='lead'") }),
        ]
        for (note, change) in changes {
            let (w, r) = await world()
            w.duringConfirm = { [unowned w] in w.duringConfirm = {}; change(w, r) }
            await w.pass(15) { [] }
            expect(w.confirmed.count == 1 && w.sent.isEmpty && w.saved.incidents.isEmpty, "\(note): \(w.sent)")
            expect(r.watch == nil || r.watch?.hold != nil, "\(note): the history has the reason")
            if note.hasPrefix("the worker ") || note.hasPrefix("the command ") { expect(r.watch?.hold == "new activity", "\(note): \(String(describing: r.watch))") }
        }
        // A newer turn of the idle lead that ended too: the message follows that one.
        var (w, r) = await world()
        w.duringConfirm = { [unowned w] in w.turn("lead", 2, "completed", started: -5, completed: -1) }
        await w.pass(15) { [] }
        expect(w.sent.map(\.after) == ["lead-r2"], "the lead's latest turn: \(w.sent)")
        // The lead started to work, so the message goes into that turn.
        (w, r) = await world()
        w.duringConfirm = { [unowned w] in w.turn("lead", 2, "running", started: -1) }
        w.answer = "steered"
        await w.pass(15) { [] }
        expect(w.sent.map(\.run) == ["lead-r2"] && w.sent.first?.after == nil, "the lead's active turn: \(w.sent)")

        // A command that newer steps pushed off the page counts only if the second look finds it.
        for found in [true, false] {
            let w = World(), r = Remote(w)
            r.step("c1", .command, "running")
            await w.scan([])
            (r.first, r.second) = (1, found ? 2 : 1)
            r.step("f2", .work)
            let start = w.clock + 15
            await w.pass(345) { [] }
            let fact = found ? "a command open, no new output or step seen" : "run active, no new step seen"
            expect(w.stalls(since: start) == [300] && w.text().contains(fact) && w.confirmed.count == 1, "found \(found): \(w.sent) \(String(describing: r.watch))")
        }
        _ = r
    }

    /// One wait gets one message, whatever it looks like later.
    static func stallRepeats() async {
        func told() async -> (World, Remote) {
            let w = World(), r = Remote(w)
            r.step("c1", .command, "running")
            await w.scan([])
            await w.pass(300) { [] }
            expect(w.stalls.count == 1, "the first message: \(w.sent)")
            return (w, r)
        }
        let same: [(note: String, change: (World, Remote) -> Void)] = [
            ("the turn ended to wait for it", { $1.end(waiting: "c1") }), ("and the command has another ID there", { $1.end(waiting: "bash_9") }),
            ("a follow-up waits for it too", { w, r in
                w.assign("x1", run: "r2", task: "task-new"); r.end(waiting: "c1"); r.turn("r2"); r.step("u2", .direction); r.step("m2", .talk) }),
            ("the lead went idle", { w, _ in w.idle() }), ("the worker talks", { $1.step("m9", .talk) }), ("the worker got a message", { $1.step("u9", .direction) }),
            ("this Mac slept", { w, _ in w.clock += 7200 }), ("the machine was offline", { w, r in let page = w.doing[r.key]; w.doing[r.key] = nil; w.clock += 400; w.doing[r.key] = page }),
        ]
        for (note, change) in same {
            let (w, r) = await told()
            change(w, r)
            await w.pass(1800) { [] }
            expect(w.stalls.count == 1, "\(note): \(w.stalls.map(\.text))")
        }
        let other: [(note: String, change: (World, Remote) -> Void)] = [
            ("another command", { $1.step("c1", .command); $1.step("c2", .command, "running") }), ("a second open command", { $1.step("c2", .command, "running") }),
            ("the command ended and the worker is silent", { $1.step("c1", .command) }), ("the run failed", { $1.step("c1", .command, "failed"); $1.end(.failed) }),
        ]
        for (note, change) in other {
            let (w, r) = await told()
            await w.pass(60) { [] }
            change(w, r)
            await w.pass(1800) { [] }
            expect(w.stalls.count == 2, "\(note): \(w.stalls.map(\.text))")
        }
        // Silence can come back after real work, but not too often.
        var w = World(), r = Remote(w)
        await w.scan([])
        let start = w.clock
        for n in 0..<12 { await w.pass(330) { [] }; r.step("f\(n)", .work) }
        let times = w.stalls(since: start), gaps = zip(times.dropFirst(), times).map(-)
        expect(times.first == 300 && (3...6).contains(times.count) && gaps.allSatisfy { $0 >= 600 }, "a worker that is often silent: \(times)")

        // Outcomes. Only a certain failure is tried again, at most three times in all.
        for (answer, sends, hold, outcome) in [
            ("steered", 1, "already reported", "steered"), ("uncertain", 1, "already reported", "uncertain"), ("CANARY", 1, "already reported", "uncertain"),
            ("unavailable", 3, "target not ready", "unavailable"), ("refused", 3, "target not ready", "refused"), ("denied", 3, "access denied", "denied"),
        ] {
            w = World(); r = Remote(w)
            w.answer = answer
            r.step("c1", .command, "running")
            let start = w.clock
            await w.scan([])
            await w.pass(3600) { [] }
            expect(w.stalls(since: start) == [300, 420, 540].prefix(sends).map { $0 } && Set(w.sent.map(\.request)).count == sends, "\(answer): \(w.stalls(since: start))")
            expect(r.watch?.hold == hold && w.saved.incidents.values.map(\.outcome) == [outcome], "\(answer): \(String(describing: r.watch))")
            if ["unavailable", "refused", "denied"].contains(answer) {
                w.answer = "steered"
                r.step("c1", .command); r.step("c2", .command, "running")
                await w.pass(330) { [] }
                expect(w.stalls.count == sends + 1 && r.watch?.hold == "already reported", "a new command after \(answer): \(w.stalls(since: start))")
            }
        }
        // Killed between the reservation and the outcome: the message may have arrived.
        (w, r) = await told()
        var state = w.saved
        for key in state.incidents.keys { state.incidents[key]?.outcome = "reserved" }
        try! JSONEncoder().encode(state).write(to: w.state)
        await w.pass(1800) { [] }
        expect(w.stalls.count == 1, "after a crash: \(w.stalls.count)")
    }

    /// Approvals come first and keep their own room. Healthy workers cost nothing, and a slow machine holds up nobody.
    static func stallLimits() async {
        var w = World()
        w.idle()
        let r = Remote(w, "y1")
        r.step("c1", .command, "running"); r.end(waiting: "c1")
        w.assign("y2")
        w.linked["wsl/y2"] = [:]
        await w.scan([])
        await w.pass(285) { [] }
        w.linked["wsl/y2"] = ["a1": w.clock + 15]
        let due = w.clock + 15
        await w.pass(15) { [] }
        expect(w.sent.count == 1 && w.alerts.count == 1, "the approval wakes the lead, and the other message waits: \(w.sent)")
        w.linked["wsl/y2"] = [:]
        await w.pass(60) { [] }
        expect(w.stalls.count == 1 && w.alerts.count == 1, "then the lead hears about the other worker: \(w.stalls(since: due))")

        // A full history of one kind has no effect on the others.
        for (full, stall, alert) in [("remote:x:n|stall", 0, 1), ("remote:x:n|approval", 1, 0), ("n|repeat", 1, 1)] {
            w = World()
            let r = Remote(w, "y1")
            r.step("c1", .command, "running")
            await w.scan([])
            await w.pass(285) { [] }
            var state = w.saved
            for n in 0..<Limit.incidents {
                state.incidents[full.replacing("n", with: "\(n)")] = Incident(stage: .lead, target: "other", outcome: "steered", sent: w.clock, since: w.clock, seen: w.clock, event: "", revision: "", attempts: 1, request: "")
            }
            try! JSONEncoder().encode(state).write(to: w.state)
            w.linked["wsl/y1"] = ["a1": w.clock]
            await w.pass(30) { [] }
            expect(w.stalls.count == stall && w.alerts.count == alert, "a full history of \(full): \(w.sent)")
            if stall == 0 { expect(r.watch?.hold == "limit reached", "\(String(describing: r.watch))") }
        }

        // Ordinary messages go first and share the lead's cooldown with these.
        w = World()
        let q = Remote(w, "y1")
        q.step("c1", .command, "running")
        await w.scan([])
        await w.pass(285) { [] }
        w.clock += 15
        await w.scan([w.row("duplicate", "w2")])
        expect(w.sent.count == 1 && w.stalls.isEmpty && q.watch?.hold == "cooldown", "the ordinary message: \(w.sent)")
        await w.pass(120) { [] }
        expect(w.stalls.count == 1 && w.stalls[0].time - w.sent[0].time == 120, "after the cooldown: \(w.sent.map(\.time))")

        // Healthy workers: one look at each, 12 in a sweep and 3 at a time, and never a second one.
        w = World()
        var all = (1...30).map { Remote(w, "z\($0)") }
        for n in 1...60 {
            for (index, r) in all.enumerated() where (n + index) % 8 == 0 { r.step("f\(n)", .work) }
            let before = w.asked.count
            await w.pass(15) { [] }
            expect(w.asked.count - before == 12, "a sweep asks 12 workers: \(w.asked.count - before)")
        }
        expect(w.sent.isEmpty && w.confirmed.isEmpty && w.mostAtOnce <= 3, "healthy workers: \(w.sent.count) \(w.confirmed.count) \(w.mostAtOnce)")
        // Then eight of them hang, at different times. At most three get a second look in a sweep, and the lead hears about each once.
        for (n, r) in all.prefix(8).enumerated() { w.clock += n % 2 * 11; r.step("c", .command, "running") }
        for _ in 1...80 {
            for r in all.dropFirst(8) { r.step("f", .work) }
            let before = w.confirmed.count
            await w.pass(15) { [] }
            expect(w.confirmed.count - before <= 3, "a sweep looks again at 3 workers at most: \(w.confirmed.count - before)")
        }
        let named = w.stalls.flatMap { $0.text.components(separatedBy: "\n").filter { $0.hasPrefix("- Worker ") }.map { String($0.prefix(18)) } }
        expect(named.count == 8 && Set(named).count == 8 && w.confirmed.count <= 24, "each worker that hangs is named once: \(named) \(w.confirmed.count)")
        expect(w.stalls.count < 8 && zip(w.stalls.dropFirst(), w.stalls).allSatisfy { $0.time - $1.time >= 120 }, "and they share messages: \(w.stalls.map(\.time))")

        // Eight workers of one lead are due in the same sweep.
        w = World()
        all = (1...8).map { n in
            let r = Remote(w, "y\(n)")
            r.items = []
            r.put("c1", .command, "running", at: w.clock - 60 * n)
            return r
        }
        await w.pass(315) { [] }
        for (looks, messages) in [(3, 1), (6, 2), (8, 3)] {
            expect(w.confirmed.count == looks && w.stalls.count == messages, "\(looks) second looks: \(w.confirmed) \(w.stalls.count)")
            await w.pass(120) { [] }
        }
        expect((1...8).allSatisfy { n in w.stalls.count { $0.text.contains("Worker tasky\(n) ") } == 1 }, "each of them is named once: \(w.stalls.map(\.text))")

        // Two leads each hear about their own worker, and one lead about both of its workers in one message.
        w = World()
        w.thread("lead2")
        all = [Remote(w, "y1"), Remote(w, "y2", on: "other"), Remote(w, "y3", to: "lead2")]
        all.forEach { $0.step("c\($0.key)", .command, "running"); w.clock += 11 }
        await w.pass(330) { [] }
        expect(w.stalls.map(\.thread).sorted() == ["lead", "lead2"], "two leads: \(w.sent)")
        expect(w.stalls.filter { $0.thread == "lead" }.allSatisfy { $0.text.contains("Worker tasky1 ") && !$0.text.contains("tasky3") }, "their own workers: \(w.sent)")

        // The history of the version before this one.
        w = World()
        let old = Remote(w)
        old.step("c1", .command, "running")
        try! Data(#"{"last":\#(w.clock - 15),"resumed":0,"since":1,"incidents":{},"remote":{"k":{"tried":1}}}"#.utf8).write(to: w.state)
        let first = w.clock
        await w.scan([])
        await w.pass(300) { [] }
        expect(w.stalls(since: first) == [300], "an older history: \(w.sent)")
        // Approvals alone: the activity is unknown, for example with another version of T3.
        w = World()
        w.assign("y1")
        w.linked["wsl/y1"] = [:]
        await w.pass(900) { [] }
        expect(w.sent.isEmpty && w.confirmed.isEmpty && w.saved.remote?.values.allSatisfy { $0.watch == nil && $0.read != nil } == true, "an unknown activity: \(w.sent)")
        // A lead whose login was refused access is told apart in the report too.
        w = World()
        w.answer = "denied"
        await w.scan([w.row("duplicate")])
        expect(w.status() == "denied" && w.advice().hasSuffix("[Delivery: access denied]"), w.advice())
        await w.pass(1800) { [w.row("duplicate")] }
        expect(w.sent.count == 3, "a refused login is tried three times: \(w.sent.count)")
    }

    /// The first look shows the latest items only. What the second one finds further back is older, so it starts no new wait.
    static func stallPages() async {
        func world(_ first: Int?, _ second: Int? = nil, _ enter: (World, Remote) -> Void) -> (World, Remote) {
            let w = World(), r = Remote(w)
            (r.items, r.first, r.second) = ([], first, second)
            enter(w, r)
            r.show()
            return (w, r)
        }
        func talk(_ r: Remote) { for n in 1...39 { r.step("t\(n)", .talk, ago: 10) } }
        // What one page of 40 items hides. A hidden change can be newer than all that the page shows. It then counts for as
        // many seconds more, because nobody knows whether it came after the first look.
        let splits: [(note: String, fact: String, after: Int, enter: (World, Remote) -> Void)] = [
            ("an open command", "a command open", 300, { _, r in r.step("c1", .command, "running", ago: 20); r.step("f1", .work, ago: 30); talk(r) }),
            ("an open command with the latest change", "a command open", 315, { _, r in r.step("c1", .command, "running"); r.step("f1", .work, ago: 30); talk(r) }),
            ("two of three failures", "the same command failed at least 3 times", 300, { _, r in
                for n in 1...3 { r.step("c\(n)", .command, "failed", command: "CANARY make", ago: 30 - n) }; talk(r) }),
            ("the first instructions", "run active, no new step", 300, { _, r in
                r.step("u0", .direction, ago: 80); for n in 1...28 { r.step("f\(n)", .work, ago: 70 - n) }; talk(r) }),
        ]
        for (note, fact, after, enter) in splits {
            let (w, r) = world(40, nil, enter), start = w.clock
            await w.scan([])
            await w.pass(1200) { [] }
            if note.hasSuffix("failures") { // Another try of the same command is the same case, although the page shows only two of them.
                r.step("c4", .command, "failed", command: "CANARY make")
                await w.pass(1200) { [] }
            }
            expect(w.stalls(since: start) == [after] && w.text().contains(fact) && w.confirmed.count <= (after == 300 ? 1 : 2) + (fact.hasPrefix("a command") ? 3 : 0), "\(note) on the next page: \(w.stalls(since: start)) \(w.text()) \(String(describing: r.watch))")
        }

        // Real changes that only the second look can see. For a command that Lookout knows, the change can be a moment ago. For
        // one that it finds only now, the linked machine's own times tell.
        let changes: [(note: String, fact: String, change: (Remote) -> Void)] = [
            ("new output", "a command open", { $0.step("c1", .command, "running") }), ("its end", "run active, no new step", { $0.step("c1", .command) }),
            ("its failure", "run active, no new step", { $0.step("c1", .command, "failed") }),
        ]
        for (note, fact, change) in changes {
            for known in [true, false] {
                let (w, r) = world(known ? nil : 40) { _, r in r.step("c1", .command, "running", ago: 20); talk(r); if !known { r.step("f1", .work) } }, start = w.clock
                await w.scan([])
                r.first = 40
                if known { r.step("f1", .work) }
                await w.pass(210) { [] }
                change(r)
                await w.pass(1200) { [] }
                expect(w.stalls(since: start) == [known ? 615 : 510] && w.text().contains(fact) && w.confirmed.count <= 2 + (fact.hasPrefix("a command") ? 3 : 0), "\(note) on the next page, known \(known): \(w.stalls(since: start)) \(w.confirmed.count) \(w.text())")
            }
        }
        var (w, r) = world(40) { _, r in r.step("c1", .command, "running"); talk(r); r.step("f1", .work) }
        for _ in 1...30 { r.step("c1", .command, "running"); await w.pass(60) { [] } }
        expect(w.sent.isEmpty && (3...7).contains(w.confirmed.count), "a command that prints every minute on the next page: \(w.sent) \(w.confirmed.count)")
        // The same for how long a command took.
        (w, r) = world(nil) { _, _ in }
        await w.scan([])
        r.step("c1", .command, "running", command: "CANARY test"); r.step("f1", .work)
        await w.scan([])
        r.first = 1; r.step("f2", .work)
        await w.pass(180) { [] }
        r.step("c1", .command, command: "CANARY test")
        await w.pass(600) { [] }
        expect(w.saved.passes?.values.map(\.times) == [[180]], "a command of 180 s that ended on the next page: \(String(describing: w.saved.passes))")
        // Between the two looks.
        for (note, change) in [("a new step", { $0.step("f9", .work) }), ("the end of the turn", { $0.end() }), ("the end of the command", { $0.step("c1", .command) })] as [(String, (Remote) -> Void)] {
            (w, r) = world(40) { _, r in r.step("c1", .command, "running", ago: 20); talk(r) }
            let start = w.clock
            await w.scan([])
            await w.pass(285) { [] }
            w.duringConfirm = { [unowned w, r] in w.duringConfirm = {}; change(r) }
            await w.pass(15) { [] }
            expect(w.sent.isEmpty && w.confirmed.count == 1 && r.watch?.hold == "new activity", "\(note) between the looks: \(w.sent) \(String(describing: r.watch))")
            await w.pass(900) { [] }
            expect(w.stalls(since: start) == [600], "\(note) between the looks, then silence: \(w.stalls(since: start))")
        }

        // A command that ended too far back for any look does not hide the one that is stuck now.
        for ended in [true, false] {
            (w, r) = world(nil) { _, r in r.step("c1", .command, "running") }
            await w.scan([])
            (r.first, r.second) = (5, 15)
            for n in 1...30 { r.step("f\(n)", .work) }
            if ended { r.step("c1", .command) }
            r.step("c2", .command, "running")
            let start = w.clock + 15
            await w.pass(1200) { [] }
            expect(w.stalls(since: start) == [300] && w.text().contains(": a command open") && w.confirmed.count == 1, "c1 ended \(ended), c2 is stuck: \(w.stalls(since: start)) \(w.confirmed.count) \(w.text())")
        }

        // A second look without an answer is not repeated in each sweep.
        (w, r) = world(nil) { _, r in r.step("c1", .command, "running") }
        w.deaf = [r.key]
        await w.scan([])
        await w.pass(285) { [] }
        await w.pass(600) { [] }
        expect(w.sent.isEmpty && (2...4).contains(w.confirmed.count) && r.watch?.hold == "T3 unreadable", "no answer for 10 minutes: \(w.confirmed.count) looks, \(String(describing: r.watch))")
        await w.pass(3600) { [] }
        expect(w.confirmed.count <= 17, "no answer for 70 minutes: \(w.confirmed.count)")
        w.deaf = []
        let back = w.clock
        await w.pass(600) { [] }
        expect(w.stalls.count == 1 && w.stalls(since: back)[0] <= Limit.longestWait + 15, "the machine answers again: \(w.stalls(since: back))")
        // New work starts a new series.
        (w, r) = world(nil) { _, r in r.step("c1", .command, "running") }
        w.deaf = [r.key]
        await w.scan([])
        await w.pass(1800) { [] }
        w.deaf = []
        r.step("c1", .command); r.step("c2", .command, "running")
        let fresh = w.clock + 15
        await w.pass(600) { [] }
        expect(w.stalls(since: fresh) == [300], "new work after that: \(w.stalls(since: fresh))")

        // Only a command's own whole ID names it. Many items end with the same number, and other items can share the provider's ID.
        (w, r) = world(nil) { w, r in r.put("n:a:call_9", .command, "running", at: w.clock - 2220) }
        await w.scan([])
        r.first = 1; r.put("n:b:call_9", .work, at: w.clock - 2220)
        await w.pass(315) { [] }
        expect(w.stalls.count == 1 && w.text().contains(": a command open"), "a file change with the command's ID: \(w.text())")
        (w, r) = world(nil) { w, r in r.put("n:a:1", .command, "running", at: w.clock - 2220) }
        await w.scan([])
        await w.pass(300) { [] }
        r.put("n:a:1", .command, at: w.clock - 2220); r.put("n:b:1", .command, "running", at: w.clock - 2219)
        await w.pass(315) { [] }
        expect(w.stalls.count == 2, "two commands that end with the same number: \(w.stalls.map(\.text))")
        (w, r) = world(nil) { w, r in
            for n in ["a", "b"] { r.put("n:\(n):1", .command, "running", at: w.clock - 2220) }
        }
        await w.scan([])
        await w.pass(300) { [] }
        expect(w.stalls.count == 1 && w.text().contains("2 commands open"), "both are open: \(w.text())")

        // So the usual time of a command counts for a background command with its ID, but not for one with the same number.
        for (id, after) in [("call_9", 765), ("9", 315)] {
            (w, r) = world(nil) { _, _ in }
            await w.scan([])
            r.step("p1", .command, "running", command: "CANARY test")
            await w.pass(240) { [] }
            r.step("p1", .command, command: "CANARY test")
            r.put("n:a:\(id)", .command, "running", command: "CANARY test", at: w.clock - 2220)
            let start = w.clock + 15
            await w.pass(15) { [] }
            r.end(waiting: id)
            await w.pass(1200) { [] }
            expect(w.stalls(since: start) == [after], "a background command \(id): \(w.stalls(since: start))")
        }

        // The item can end while the command goes on in the background with the same ID.
        (w, r) = world(nil) { w, r in r.put("n:a:call_9", .command, "running", at: w.clock - 2220) }
        await w.scan([])
        r.put("n:a:call_9", .command, at: w.clock - 2200); r.end(waiting: "call_9")
        let ended = w.clock + 15
        await w.pass(1200) { [] }
        expect(w.stalls(since: ended) == [300], "an item that ended before its background command: \(w.stalls(since: ended))")
        // The first look knows only the background command, and the second one finds its item.
        (w, r) = world(1) { w, r in r.put("n:a:call_9", .command, "running", at: w.clock - 2220); r.put("m", .talk, at: w.clock - 2200); r.end(waiting: "call_9") }
        let found = w.clock
        await w.scan([])
        await w.pass(1200) { [] }
        expect(w.stalls(since: found) == [300] && w.confirmed.count == 1, "an item that only the second look finds: \(w.stalls(since: found)) \(w.confirmed.count)")
    }

    /// Each of these once made Lookout speak too early, too often or never, because of items that no page showed.
    static func stallGaps() async {
        func page(_ r: Remote, _ count: Int? = 40) { r.first = count; r.show() }
        func talk(_ r: Remote, _ count: Int = 40) { for _ in 1...count { r.step("t\(r.next)", .talk) } }

        // The reported command of an earlier run is off the page, and the next run is silent. That is the same wait.
        for (note, run) in [("the same run", "r1"), ("the next run", "r2")] {
            let w = World(), r = Remote(w)
            r.step("c1", .command, "running")
            await w.scan([])
            await w.pass(300) { [] }
            expect(w.stalls.count == 1, "the first message: \(w.sent)")
            if run == "r2" { w.assign("x1", run: "r2", task: "task-new"); r.turn("r2"); r.step("u2", .direction) }
            r.step("f2", .work)
            page(r, 1)
            await w.pass(300) { [] }
            for minutes in [5, 60] {
                let before = w.confirmed.count
                await w.pass(minutes * 60) { [] }
                expect(w.stalls.count == 1 && (1...(minutes / 5 + 2)).contains(w.confirmed.count - before), "\(note), hidden for \(minutes) minutes: \(w.stalls.count) \(w.confirmed.count - before)")
            }
            // Then it ends where no page shows it. The silence after that is a new case.
            if run == "r2" { r.run = "r1"; r.step("c1", .command); r.turn("r2") } else { r.step("c1", .command) }
            let ended = w.clock
            await w.pass(3600) { [] }
            expect(w.stalls.count == 2 && (300...615).contains(w.stalls[1].time - ended) && w.text(1).contains("run active, no new step"), "\(note), after its end: \(w.stalls(since: ended)) \(w.text(1))")
        }
        // The same with new work at the end, which the page shows. The end counts from the second look that finds it.
        var w = World(), r = Remote(w)
        r.step("c1", .command, "running")
        await w.scan([])
        await w.pass(300) { [] }
        w.assign("x1", run: "r2", task: "task-new"); r.turn("r2"); r.step("f2", .work); page(r, 1)
        await w.pass(1200) { [] }
        r.run = "r1"; r.step("c1", .command); r.turn("r2"); r.step("f3", .work)
        var start = w.clock + 15
        await w.pass(900) { [] }
        expect(w.stalls.count == 2 && w.stalls(since: start)[1] == 600, "new work after the end of the old command: \(w.stalls(since: start))")

        // A known command changes off the page, but its time does not show that: it stays, or that machine's clock went back.
        for (note, status, time) in [("ended with the same time", "completed", -285), ("ended, clock set back", "completed", -600), ("failed, clock set back", "failed", -600),
                                     ("printed, clock set back", "running", -600)] {
            for background in [false, true] where !background || status == "running" {
                w = World(); r = Remote(w)
                r.step("c1", .command, "running")
                if background { r.end(waiting: "c1") }
                start = w.clock
                await w.scan([])
                r.step("m1", .talk); page(r, 1)
                await w.pass(285) { [] }
                r.put("CANARY%3Aitem%3Ac1", .command, status, at: w.clock - 2220 + time)
                await w.pass(300) { [] }
                expect(w.sent.isEmpty, "\(note), background \(background): \(w.stalls(since: start))")
                await w.pass(60) { [] }
                expect(w.stalls.count == 1, "\(note), background \(background), then silence: \(w.stalls(since: start))")
            }
        }

        // More items at once than a page shows. Whatever the page hides may be work.
        let bursts: [(note: String, step: (Remote) -> Void)] = [
            ("an edit", { $0.step("f2", .work) }), ("instructions", { $0.step("u2", .direction) }), ("a finished command", { $0.step("c2", .command) }), ("only talk", { $0.step("m1", .talk) }),
        ]
        for (note, step) in bursts {
            for open in [true, false] {
                w = World(); r = Remote(w)
                if open { r.step("c0", .command, "running") }
                page(r)
                start = w.clock
                await w.scan([])
                await w.pass(270) { [] }
                step(r); talk(r)
                await w.pass(300) { [] }
                expect(w.sent.isEmpty, "\(note) before 40 messages, command \(open): \(w.stalls(since: start))")
                await w.pass(900) { [] }
                expect(w.stalls(since: start) == [585], "\(note) before 40 messages, command \(open), then silence: \(w.stalls(since: start))")
            }
        }
        // Forty messages that the page shows completely hide no work.
        w = World(); r = Remote(w)
        r.step("c0", .command, "running"); page(r)
        start = w.clock
        await w.scan([])
        await w.pass(270) { [] }
        talk(r)
        await w.pass(600) { [] }
        expect(w.stalls(since: start) == [300], "40 messages with no gap: \(w.stalls(since: start))")
        // A command that starts there has its usual time from then on, and not from the last work before it.
        w = World(); r = Remote(w)
        page(r)
        await w.scan([])
        r.step("p1", .command, "running", command: "CANARY test")
        await w.pass(420) { [] }
        r.step("p1", .command, command: "CANARY test")
        await w.pass(15) { [] }
        expect(w.saved.passes?.values.map(\.times) == [[435]], "the usual time: \(String(describing: w.saved.passes))")
        for _ in 1...15 { await w.pass(60) { [] }; r.step("m\(r.next)", .talk) }
        let count = w.stalls.count
        r.step("c1", .command, "running", command: "CANARY test"); talk(r)
        start = w.clock
        await w.pass(435 * 3) { [] }
        expect(w.stalls.count == count, "within three times the usual time: \(w.stalls(since: start))")
        await w.pass(300) { [] }
        expect(w.stalls.count == count + 1 && w.text(count).contains("a command open, no new output or step seen for 21m") && w.text(count).contains("earlier passes took about 7m"), "after it: \(w.stalls(since: start)) \(w.text(count))")
        // The reported command still hangs, and another one that hangs too came with the burst.
        w = World(); r = Remote(w)
        r.step("c0", .command, "running"); page(r)
        await w.scan([])
        await w.pass(300) { [] }
        r.step("c1", .command, "running"); talk(r)
        start = w.clock + 15
        await w.pass(1200) { [] }
        expect(w.stalls.count == 2 && w.stalls(since: start)[1] == 300 && w.text(1).contains("2 commands open"), "a second command behind the page: \(w.stalls(since: start)) \(w.text(1))")
        // The same when T3 still lists the reported command, or when the page shows only messages to the worker after it.
        for (note, listed, next, text) in [("the next run", true, true, "a command open"), ("the same run", true, false, "2 commands open"), ("only instructions", false, false, "a command open")] {
            w = World(); r = Remote(w)
            if listed { r.step("c0", .command, "running"); r.end(next ? .completed : .active, waiting: "c0") }
            page(r)
            await w.scan([])
            await w.pass(300) { [] }
            if next { w.assign("x1", run: "r2", task: "task-new"); r.turn("r2") }
            r.step("c1", .command, "running")
            for _ in 1...41 { r.step("u\(r.next)", listed ? .talk : .direction) }
            start = w.clock + 15
            await w.pass(1200) { [] }
            expect(w.stalls.count == 2 && w.stalls(since: start)[1] == 300 && w.text(1).contains(text), "a hidden command after another message, \(note): \(w.stalls(since: start)) \(w.text(1))")
        }
        // Items that T3 removed, such as a turn that the user took back.
        w = World(); r = Remote(w)
        r.step("f1", .work); r.step("f2", .work)
        await w.scan([])
        await w.pass(270) { [] }
        r.items.removeLast(); r.next -= 1; r.show()
        start = w.clock + 15
        await w.pass(600) { [] }
        expect(w.stalls(since: start) == [300], "a removed item: \(w.stalls(since: start))")

        // A command that the first look could not show printed something later, and then the worker talked.
        for quiet in [0, 3600] { // How long the worker was silent before the first look.
            w = World(); r = Remote(w)
            r.items = []; r.step("c1", .command, "running", ago: quiet + 20); r.step("f1", .work, ago: quiet + 10); page(r, 1)
            start = w.clock
            await w.scan([])
            await w.pass(195) { [] }
            r.step("c1", .command, "running"); r.step("m1", .talk, ago: -5)
            await w.pass(1200) { [] }
            expect(w.stalls.count == 1 && (495...615).contains(w.stalls(since: start)[0]), "hidden output before a message, \(quiet) s: \(w.stalls(since: start))")
        }

        // The Mac's clock can go back too. An old wait for a second look then ends, and so does one for new work.
        w = World(); r = Remote(w)
        r.step("c1", .command, "running")
        w.deaf = [r.key]
        await w.scan([])
        await w.pass(1500) { [] }
        w.deaf = []
        w.clock -= 600
        start = w.clock + 15
        await w.pass(600) { [] }
        expect(w.stalls(since: start) == [300], "this Mac's clock went back: \(w.stalls(since: start))")
        w = World(); r = Remote(w)
        r.step("c1", .command, "running")
        await w.scan([])
        await w.pass(300) { [] }
        w.clock -= 600
        r.step("c1", .command); r.step("c2", .command, "running")
        start = w.clock + 15
        await w.pass(600) { [] }
        expect(w.stalls.count == 2 && w.stalls(since: start)[1] == 300, "this Mac's clock went back after a message: \(w.stalls(since: start))")

        // The history stays small, however many commands newer items hide.
        w = World(); r = Remote(w)
        page(r, 5)
        for n in 1...120 { r.step("c\(n)", .command, "running"); if n % 4 == 0 { await w.pass(15) { [] } } }
        let kept = r.watch?.commands.values.compactMap(\.position) ?? []
        expect(kept.sorted() == Array((r.next - 44)...r.next), "many open commands: \(kept.sorted())")
    }

    /// A command of an earlier run is still open, and the worker is silent in its next run.
    static func stallTurns() async {
        func turn(_ w: World, _ r: Remote, _ run: String) { w.assign("x1", run: run, task: "task-\(run)"); r.turn(run); r.step("u-\(run)", .direction) }
        /// The command as T3 shows it after the change. The time is that machine's, in seconds from now.
        func put(_ r: Remote, _ status: String, _ time: Int) {
            let run = r.run
            r.run = "r1"
            r.put("CANARY%3Aitem%3Ac1", .command, status, at: r.w.clock - 2220 + time)
            r.turn(run)
        }

        // The lead knows about the command. Then it ends, on the page or behind it, with any time of that machine. The silent
        // run has five minutes from when Lookout sees that, and then the silence is a new case. Output alone ends no wait.
        for (status, time) in [("completed", 0), ("completed", -900), ("completed", -300), ("failed", 0), ("failed", -900), ("running", 0), ("running", -900)] {
            for shown in [nil, 1, 41] as [Int?] {
                let w = World(), r = Remote(w), note = "\(status) at \(time), page \(shown ?? 0)"
                r.step("c1", .command, "running")
                await w.scan([])
                await w.pass(300) { [] }
                turn(w, r, "r2")
                if shown == 41 { for n in 1...60 { r.step("m\(n)", .talk) } }
                r.first = shown; r.show()
                await w.pass(600) { [] }
                expect(w.stalls.count == 1, "\(note), before: \(w.sent)")
                put(r, status, time)
                let changed = w.clock
                await w.pass(1800) { [] }
                let after = w.stalls(since: changed).dropFirst()
                expect(status == "running" ? after.isEmpty : after.count == 1 && (shown == nil ? 315...315 : 300...615).contains(after.first!) && w.text(1).contains("run active, no new step"), "\(note): \(after)")
            }
        }
        // The lead does not know about it yet. T3's list can also be all that shows the command.
        for (note, change) in [("its end", { put($0, "completed", 0) }), ("its end, clock set back", { put($0, "completed", -900) }), ("its output, clock set back", { put($0, "running", -900) }),
                               ("the end of its task", { $0.tasks = []; $0.show() })] as [(String, (Remote) -> Void)] {
            for shown in [nil, 1] as [Int?] where shown == nil || !note.hasSuffix("task") {
                let w = World(), r = Remote(w), task = note.hasSuffix("task")
                if task { r.tasks = [.init(id: "b1", run: "r1", awaited: true)]; r.show() } else { r.step("c1", .command, "running") }
                await w.scan([])
                turn(w, r, "r2")
                r.first = shown; r.show()
                let start = w.clock + 15
                await w.pass(300) { [] }
                change(r)
                await w.pass(300) { [] }
                expect(w.sent.isEmpty, "\(note) in the silence, page \(shown ?? 0): \(w.stalls(since: start))")
                await w.pass(60) { [] }
                expect(w.stalls.count == 1, "\(note), then silence, page \(shown ?? 0): \(w.stalls(since: start))")
            }
        }

        // Whatever the old command does says nothing about a command or a loop of this run, or about a run that ended.
        for (note, enter) in stuck.map({ ("\($0.signal)", $0.enter) }) where !["silent", "notStarted"].contains(note) {
            for status in ["running", "completed"] {
                let w = World(), r = Remote(w)
                r.step("c1", .command, "running")
                await w.scan([])
                turn(w, r, "r2")
                r.run = "r2"
                let old = r.items.firstIndex { $0.id.hasSuffix("c1") }!
                r.items[old] = .init(id: "CANARY%3Aitem%3Aold", run: "r1", position: r.items[old].position, kind: .command, status: "running", updated: r.items[old].updated)
                await w.scan([])
                enter(r)
                let start = w.clock + 15
                for n in 1...40 {
                    let item = r.items[old]
                    r.items[old] = .init(id: item.id, run: "r1", position: item.position, kind: .command, status: n < 10 ? "running" : status, updated: item.updated + 1000)
                    r.show()
                    await w.pass(15) { [] }
                }
                expect(w.stalls(since: start) == [300], "\(note) while an old command is \(status): \(w.stalls(since: start))")
            }
        }

        // The command that the lead knows is further back than any look reaches. Nobody knows whether it is still open. Until the
        // worker's next step, that is the same wait. After a step, silence and another command are new cases.
        for (note, kind, count) in [("messages", .talk, 150), ("instructions", .direction, 150), ("work", .work, 150), ("a last edit of the earlier run, then messages", .talk, 150),
                                    ("work in reach", .work, 45)] as [(String, RemoteActivity.Kind, Int)] {
            let w = World(), r = Remote(w)
            (r.first, r.second) = (40, 100)
            r.step("c1", .command, "running")
            await w.scan([])
            await w.pass(300) { [] }
            if note.hasPrefix("a last edit") { r.step("e1", .work) }
            turn(w, r, "r2")
            for n in 1...count { r.step("n\(n)", kind); if n % 20 == 0 { await w.pass(15) { [] } } }
            var start = w.clock
            let looks = w.confirmed.count
            await w.pass(3600) { [] }
            let fresh = note == "work" || note.hasPrefix("a last edit")
            expect(w.stalls.count == (fresh ? 2 : 1) && w.confirmed.count - looks <= 13, "\(note) after a reported command: \(w.stalls(since: start)) \(w.confirmed.count - looks)")
            guard count == 150, !fresh else { continue }
            // Another turn without a step is no new case. A step is one, although newer messages hide it.
            turn(w, r, "r3")
            await w.pass(1800) { [] }
            expect(w.stalls.count == 1, "\(note), then another turn: \(w.stalls(since: start))")
            r.step("f1", .work)
            for n in 1...45 { r.step("z\(n)", .talk) }
            start = w.clock + 15
            await w.pass(1200) { [] }
            expect(w.stalls.count == 2 && (300...315).contains(w.stalls(since: start)[1]), "\(note), then a step: \(w.stalls(since: start))")
            r.step("c2", .command, "running")
            start = w.clock + 15
            await w.pass(1200) { [] }
            expect(w.stalls.count == 3 && w.stalls(since: start)[2] == 300 && w.text(2).contains("a command open"), "\(note), then another command: \(w.stalls(since: start)) \(w.text(2))")
        }
        // One that the lead does not know explains nothing. If T3's list still names it, it is open. All steps come at once then, so
        // only a second look can tell.
        for listed in [false, true] {
            let w = World(), r = Remote(w)
            (r.first, r.second) = (40, 100)
            r.step("c1", .command, "running")
            if listed { r.tasks = [.init(id: "c1", run: "r1", awaited: true)]; r.show() }
            await w.scan([])
            if listed { await w.pass(300) { [] } }
            turn(w, r, "r2")
            for n in 1...150 { r.step("n\(n)", .work); if n % 20 == 0, !listed { await w.pass(15) { [] } } }
            await w.pass(1800) { [] }
            expect(w.stalls.count == 1, "150 steps after a command, listed \(listed): \(w.sent)")
        }
    }

    /// The worker is silent in its next run, and only T3's list, or only the second look, shows what its older command does.
    static func stallOldCommands() async {
        func turn(_ w: World, _ r: Remote, ago: Int = 0) { w.assign("x1", run: "r2", task: "task-r2"); r.turn("r2"); r.step("u-r2", .direction, ago: ago) }
        func old(_ r: Remote, _ status: String, ago: Int = 0) { r.run = "r1"; r.step("c1", .command, status, ago: ago); r.turn("r2") }

        // The first run ended to wait for the command, and T3 lists it as a background task. Then the next run hides its item,
        // for the page or for every look. Once the list does not name it, it has ended, and the silence starts there.
        for told in [true, false] {
            for (kind, count) in [(.work, 200), (.talk, 200), (.direction, 200), (.talk, 60), (.talk, 3)] as [(RemoteActivity.Kind, Int)] {
                for left in [[], [RemoteActivity.Task(id: "other", run: "r1", awaited: false)]] {
                    let w = World(), r = Remote(w), note = "told \(told), \(count) \(kind), \(left.count) other tasks"
                    (r.first, r.second) = (40, 100)
                    r.step("c1", .command, "running"); r.end(waiting: "c1")
                    await w.scan([])
                    if told { await w.pass(300) { [] } }
                    turn(w, r)
                    for n in 1...count { r.step("n\(n)", kind); if n % 40 == 0 { await w.pass(15) { [] } } }
                    await w.pass(told ? 900 : 195) { [] }
                    expect(w.stalls.count == (told ? 1 : 0), "\(note), while T3 lists the command: \(w.sent)")
                    r.tasks = left
                    if count < 100 { old(r, "completed") } else { r.show() }
                    let ended = w.clock + 15
                    await w.pass(3600) { [] }
                    let after = w.stalls(since: ended).dropFirst(told ? 1 : 0)
                    expect(after == [300] && w.text(w.stalls.count - 1).contains("run active, no new step"), "\(note), after its end: \(after) \(r.watch!)")
                    expect(r.watch?.commands.isEmpty == true, "\(note): a command that ended stays open: \(r.watch!.commands)")
                }
            }
        }
        // A task that T3 still lists is not over, also when the worker does not wait for it any more.
        do {
            let w = World(), r = Remote(w)
            (r.first, r.second) = (40, 100)
            r.step("c1", .command, "running"); r.end(waiting: "c1")
            await w.scan([])
            await w.pass(300) { [] }
            turn(w, r)
            for n in 1...200 { r.step("n\(n)", .talk); if n % 40 == 0 { await w.pass(15) { [] } } }
            r.tasks = [.init(id: "c1", run: "r1", awaited: false)]; r.show()
            await w.pass(1800) { [] }
            expect(w.stalls.count == 1, "a task without a wait: \(w.sent)")
            r.tasks = []; r.show()
            let ended = w.clock + 15
            await w.pass(1800) { [] }
            expect(w.stalls(since: ended).dropFirst() == [300], "then its end: \(w.stalls(since: ended))")
        }

        // No look reached a reported command any more. Then T3 lists it as a background task, so it is open after all, and the
        // next run that says nothing waits for it.
        do {
            let w = World(), r = Remote(w)
            (r.first, r.second) = (40, 100)
            r.step("c1", .command, "running")
            await w.scan([])
            await w.pass(300) { [] }
            for n in 1...200 { r.step("n\(n)", .work); if n % 40 == 0 { await w.pass(15) { [] } } }
            await w.pass(900) { [] }
            let told = w.stalls.count
            expect(told == 2 && r.watch?.commands.values.contains { $0.lost == true } == true, "a lost command: \(w.sent) \(r.watch!.commands)")
            r.end(waiting: "c1")
            await w.pass(900) { [] }
            turn(w, r)
            await w.pass(3600) { [] }
            expect(w.stalls.count == told, "T3 lists a lost command: \(w.sent)")
        }

        // Lookout never saw the command: 45 newer items hid it from the start, or from the sweep in which it began. Only the
        // second look finds it, with the other machine's time of its output or end.
        for burst in [false, true] {
            func world() async -> (World, Remote, Int) {
                let w = World(), r = Remote(w)
                r.first = 40
                if burst { await w.scan([]) }
                r.step("c1", .command, "running", ago: burst ? 0 : 20); turn(w, r)
                for n in 1...45 { r.step("n\(n)", n % 2 == 0 ? .talk : .work, ago: burst ? 0 : 10) }
                let start = w.clock + (burst ? 15 : 0)
                if !burst { await w.scan([]) }
                return (w, r, start)
            }
            // It prints every minute, and then no more.
            var (w, r, start) = await world()
            for _ in 1...20 { await w.pass(60) { [] }; old(r, "running") }
            expect(w.sent.isEmpty, "burst \(burst), an old command that prints: \(w.stalls(since: start))")
            var last = w.clock
            await w.pass(3600) { [] }
            expect(w.stalls.count == 1 && (300...615).contains(w.stalls(since: last)[0]), "burst \(burst), then silence: \(w.stalls(since: last))")
            // It ends or prints once, long before or just before the second look.
            for status in ["completed", "failed", "running"] {
                for at in [60, 150, 285] {
                    (w, r, start) = await world()
                    await w.pass(at) { [] }
                    old(r, status)
                    last = w.clock
                    await w.pass(3600) { [] }
                    expect(w.stalls.count == 1 && (300...330).contains(w.stalls(since: last)[0]), "burst \(burst), \(status) after \(at) s: \(w.stalls(since: last))")
                }
            }
            // An old command that was quiet all the time, or ended before, is no reason to wait.
            for (status, ago) in [("running", 20), ("running", 3600), ("completed", 15), ("completed", 3600), ("failed", 86400)] where !burst {
                w = World(); r = Remote(w)
                r.first = 40
                r.step("c1", .command, status, ago: ago); turn(w, r, ago: 10)
                for n in 1...45 { r.step("n\(n)", .work, ago: 10) }
                start = w.clock
                await w.scan([])
                await w.pass(1800) { [] }
                expect(w.stalls(since: start) == [300], "an old command, \(status) \(ago) s before: \(w.stalls(since: start))")
            }
            // A command of this run hangs. What the old one does makes no difference.
            (w, r, _) = await world()
            r.step("c2", .command, "running")
            start = w.clock + 15
            for _ in 1...20 { await w.pass(60) { [] }; old(r, "running") }
            expect(w.stalls(since: start) == [300] && w.text().contains("a command open"), "burst \(burst), a new command beside an old one that prints: \(w.stalls(since: start))")
        }
        // This Mac sleeps after Lookout saw the last output. That output is then no news, although all items on the page are older.
        do {
            let w = World(), r = Remote(w)
            r.first = 40
            r.step("c1", .command, "running")
            await w.scan([])
            turn(w, r)
            for n in 1...45 { r.step("n\(n)", .work) }
            for _ in 1...10 { await w.pass(60) { [] }; old(r, "running") }
            await w.pass(285) { [] }
            expect(w.sent.isEmpty, "a known command that prints: \(w.sent)")
            w.clock += 3600
            let start = w.clock + 15
            await w.pass(1800) { [] }
            expect(w.stalls(since: start) == [300], "after a sleep: \(w.stalls(since: start))")
        }
        // Nobody looked for an hour, so nothing ties the clocks. One more wait is enough then.
        do {
            let w = World(), r = Remote(w)
            r.first = 40
            r.step("c1", .command, "completed", ago: 60); turn(w, r)
            for n in 1...45 { r.step("n\(n)", .work, ago: 3600) }
            let start = w.clock
            await w.scan([])
            await w.pass(3600) { [] }
            expect(w.stalls.count == 1 && (300...600).contains(w.stalls(since: start)[0]), "a late first look: \(w.stalls(since: start))")
        }
    }

    /// T3 moves a stuck worker to another lead, in the same run or in a new one. Each lead hears once about a wait.
    static func stallLeads() async {
        for next in ["r1", "r2"] {
            for (note, enter) in stuck.map({ ("\($0.signal)", $0.enter) }) where next == "r1" || ["silent", "command"].contains(note) {
                let w = World(), r = Remote(w)
                w.thread("lead2")
                enter(r)
                await w.scan([])
                await w.pass(900) { [] }
                expect(w.stalls.map(\.thread) == ["lead"], "\(note), the first lead: \(w.sent)")
                w.finish("task-x1")
                w.assign("x1", to: "lead2", run: next, task: "task-b")
                if next == "r2" { r.turn("r2"); r.step("u2", .direction) }
                let moved = w.clock
                await w.pass(1800) { [] }
                expect(w.stalls.map(\.thread) == ["lead", "lead2"] && w.stalls[1].time - moved <= 315, "\(note), then \(next) for another lead: \(w.stalls.map { ($0.thread, $0.time - moved) })")
                // It goes back to the first lead, which knows about it.
                w.finish("task-b")
                w.assign("x1", run: next, task: "task-c")
                await w.pass(1800) { [] }
                let again = note == "silent" && next == "r2"
                expect(w.stalls.count == (again ? 3 : 2) || note == "command" && next == "r2", "\(note), \(next), back again: \(w.stalls.map(\.thread))")
            }
        }
        // Two leads with an open assignment for the same worker.
        let w = World(), r = Remote(w)
        w.thread("lead2")
        w.assign("x1", to: "lead2", task: "task-b")
        r.step("c1", .command, "running")
        await w.scan([])
        await w.pass(3600) { [] }
        expect(w.stalls.map(\.thread).sorted() == ["lead", "lead2"], "two leads of one worker: \(w.stalls.map(\.thread))")
    }

    /// A stuck worker and one that waits for an approval, both of one lead. The notifications on this Mac are for approvals.
    static func stallsBesideApprovals() async {
        for answer in ["denied", "unavailable", "uncertain"] {
            let w = World(), r = Remote(w)
            r.step("c1", .command, "running")
            w.assign("y1")
            w.linked["wsl/y1"] = ["a1": w.clock]
            w.answer = answer
            let start = w.clock
            await w.scan([])
            await w.pass(3600) { [] }
            let tries = answer == "uncertain" ? 1 : 3
            expect(w.stalls.count == tries && w.stalls(since: start)[0] == 300 && w.alerts.count == tries, "\(answer): \(w.sent.map { ($0.time - start, $0.text.prefix(60)) })")
            expect(w.mac.banners.count == 1 && w.mac.banners[0].time == start && w.mac.banners[0].notice.text.contains("approval request"), "\(answer), on this Mac: \(w.mac.banners)")
            expect(w.saved.incidents.allSatisfy { $0.key.hasSuffix("|approval") == ($0.value.notice != nil) } && w.saved.incidents.count == 2, "\(answer), the history: \(w.saved.incidents)")
            // The approval clears, and its record goes a day later. The command is still stuck, so that record stays.
            w.linked["wsl/y1"] = [:]
            w.answer = "steered"
            await w.pass(15) { [] }
            expect(w.mac.screen.isEmpty, "\(answer), cleared: \(w.mac.screen)")
            for _ in 1...1100 { w.clock += 90; await w.scan([]) }
            expect(w.saved.incidents.keys.map { $0.hasSuffix("|stall") } == [true] && w.sent.count == tries * 2, "\(answer), a day later: \(w.saved.incidents.keys) \(w.sent.count)")
        }
    }

    /// T3's list names a background command also when the worker does not wait for it. It is open until the list drops it, on
    /// the page or behind it, and then the silence starts again.
    static func stallTaskList() async {
        typealias Task = RemoteActivity.Task
        func list(_ r: Remote, _ id: String = "c1", run: String? = "r1", awaited: Bool = false) { r.tasks = [Task(id: id, run: run, awaited: awaited)]; r.show() }
        func clear(_ r: Remote) { r.tasks = []; r.show() }
        func turn(_ w: World, _ r: Remote, ago: Int = 0) { w.assign("x1", run: "r2", task: "task-r2"); r.turn("r2"); r.step("u-r2", .direction, ago: ago) }
        func hide(_ w: World, _ r: Remote, _ kind: RemoteActivity.Kind, _ count: Int) async {
            for n in 1...count { r.step("n\(n)", kind); if n % 40 == 0 { await w.pass(15) { [] } } }
        }
        func world() -> (World, Remote) {
            let w = World(), r = Remote(w)
            (r.first, r.second) = (40, 100)
            return (w, r)
        }
        /// The list drops the command. The lead hears about the silence once, five minutes after that.
        func ends(_ w: World, _ r: Remote, _ note: String, item: Bool = false) async {
            let count = w.stalls.count, now = r.run
            if item { r.run = "r1"; r.step("c1", .command); r.run = now }
            clear(r)
            let start = w.clock + 15
            await w.pass(1500) { [] }
            let after = Array(w.stalls(since: start).dropFirst(count))
            expect(after == [300] && w.text(count).contains("run active, no new step"), "\(note), after its end: \(after) \(r.watch!)")
        }

        // A command of the earlier run. The worker waits for it at first, or never. The next run starts, its items hide the
        // command from the page or from every look, and T3 says before or after that that nobody waits.
        for told in [true, false] {
            for (kind, count) in [(.talk, 200), (.work, 200), (.direction, 200), (.talk, 60), (.work, 60), (.talk, 3)] as [(RemoteActivity.Kind, Int)] {
                for change in ["always", "on the page", "behind it"] where told ? change != "always" : true {
                    let (w, r) = world(), note = "told \(told), \(count) \(kind), not awaited \(change)"
                    r.step("c1", .command, "running"); r.end(waiting: "c1")
                    if change == "always" { list(r) }
                    await w.scan([])
                    if told { await w.pass(300) { [] } }
                    turn(w, r)
                    if change == "on the page" { list(r); await w.pass(15) { [] } }
                    await hide(w, r, kind, count)
                    if change == "behind it" { await w.pass(15) { [] }; list(r) }
                    await w.pass(told ? 900 : 180) { [] }
                    expect(w.stalls.count == (told ? 1 : 0), "\(note), while T3 lists it: \(w.sent.map(\.time)) \(r.watch!)")
                    await ends(w, r, note, item: count < 100)
                }
            }
        }

        // A command of the same run. Its end is new work, so the silence after it is a new case.
        for told in [true, false] {
            for (kind, count) in [(.talk, 200), (.work, 200), (.talk, 60)] as [(RemoteActivity.Kind, Int)] where !told || kind == .talk {
                for change in ["always", "on the page", "behind it"] {
                    let (w, r) = world(), note = "the same run, told \(told), \(count) \(kind), not awaited \(change)"
                    r.step("c1", .command, "running"); list(r, awaited: change != "always")
                    await w.scan([])
                    if told { await w.pass(300) { [] } }
                    if change == "on the page" { list(r); await w.pass(15) { [] } }
                    await hide(w, r, kind, count)
                    if change == "behind it" { list(r) }
                    await w.pass(told ? 900 : 180) { [] }
                    expect(w.stalls.count == (told ? 1 : 0), "\(note), while T3 lists it: \(w.sent.map(\.time)) \(r.watch!)")
                    await ends(w, r, note, item: count < 100)
                }
            }
        }

        // Only the list shows the command, because its ID is another one than that of its item.
        do {
            let (w, r) = world()
            r.end(waiting: "b1")
            await w.scan([])
            await w.pass(300) { [] }
            turn(w, r); list(r, "b1")
            await w.pass(1800) { [] }
            expect(w.stalls.count == 1, "the next run does not wait for a reported task: \(w.sent.map(\.time)) \(r.watch!)")
            await ends(w, r, "a reported task")
        }
        for next in [true, false] {
            let (w, r) = world()
            list(r, "b1")
            if next { turn(w, r) }
            await w.scan([])
            await w.pass(285) { [] }
            expect(w.sent.isEmpty, "a task alone, next run \(next): \(w.sent.map(\.time))")
            await ends(w, r, "a task alone, next run \(next)")
        }
        // Nobody waits for that one, so it explains no silence, and what the worker says still counts.
        do {
            let (w, r) = world()
            list(r, "b1")
            await w.scan([])
            for n in 1...5 { await w.pass(240) { [] }; r.step("m\(n)", .talk) }
            expect(w.sent.isEmpty, "a worker that talks beside a task: \(w.sent.map(\.time))")
            let start = w.clock + 15
            await w.pass(900) { [] }
            expect(w.stalls(since: start) == [300] && w.text().contains("run active, no new step"), "silence beside a task: \(w.stalls(since: start)) \(w.text())")
        }
        // A run that ended with such a command still says nothing, wherever its item is.
        for count in [0, 60, 200] {
            let (w, r) = world()
            r.step("c1", .command, "running"); list(r)
            await w.scan([])
            if count > 0 { await hide(w, r, .work, count) }
            r.end(); list(r)
            await w.pass(1200) { [] }
            expect(w.sent.isEmpty && r.watch?.signal == nil && r.watch?.hold == Hold.otherWork.rawValue, "a run that ended, \(count) items: \(w.sent.map(\.time)) \(r.watch!)")
        }

        // No look reached a reported command any more. Then the list names it, so it is open after all.
        do {
            let (w, r) = world()
            r.step("c1", .command, "running")
            await w.scan([])
            await w.pass(300) { [] }
            await hide(w, r, .work, 200)
            await w.pass(900) { [] }
            let count = w.stalls.count
            expect(count == 2 && r.watch?.commands.values.contains { $0.lost == true } == true, "a lost command: \(w.sent.map(\.time)) \(r.watch!)")
            list(r)
            await w.pass(30) { [] }
            turn(w, r)
            await w.pass(1800) { [] }
            expect(w.stalls.count == count, "the list names a lost command: \(w.sent.map(\.time)) \(r.watch!)")
            await ends(w, r, "a lost command")
        }
        // The list dropped the command while the page still showed it as open. Once no look shows it, it has ended.
        do {
            let (w, r) = world()
            r.step("c1", .command, "running"); r.end(waiting: "c1")
            await w.scan([])
            await w.pass(300) { [] }
            turn(w, r); clear(r)
            await w.pass(900) { [] }
            expect(w.stalls.count == 1, "the page still shows it: \(w.sent.map(\.time)) \(r.watch!)")
            await hide(w, r, .talk, 200)
            await w.pass(1500) { [] }
            expect(w.stalls.count == 2, "then no look shows it: \(w.sent.map(\.time)) \(r.watch!)")
        }
        // The same ID in another run is another command, and so is one without a run.
        for run in ["r0", nil] {
            let (w, r) = world(), note = "the same ID, run \(run ?? "unknown")"
            r.step("c1", .command, "running"); r.end(waiting: "c1")
            await w.scan([])
            await w.pass(300) { [] }
            turn(w, r); list(r)
            await hide(w, r, .talk, 200)
            await w.pass(300) { [] }
            expect(w.stalls.count == 1, "\(note), before: \(w.sent.map(\.time))")
            list(r, run: run)
            let start = w.clock + 15
            await w.pass(1200) { [] }
            expect(Array(w.stalls(since: start).dropFirst()) == [300], "\(note): \(w.stalls(since: start)) \(r.watch!)")
        }
        // The item ended, and the list is late. The item is right.
        do {
            let (w, r) = world()
            r.step("c1", .command, "running"); r.end(waiting: "c1")
            await w.scan([])
            await w.pass(300) { [] }
            turn(w, r); list(r)
            await w.pass(600) { [] }
            r.run = "r1"; r.step("c1", .command); r.run = "r2"; r.show()
            let start = w.clock + 15
            await w.pass(1200) { [] }
            expect(Array(w.stalls(since: start).dropFirst()) == [300], "a late list: \(w.stalls(since: start)) \(r.watch!)")
        }

        // Lookout starts when newer items already hide the command, so it knows only the name in the list. The second look finds
        // the item. That is the same command and no progress, but its later output is.
        for awaited in [true, false] {
            for prints in [false, true] {
                let (w, r) = world(), note = "awaited \(awaited), prints \(prints)"
                r.step("c1", .command, "running", ago: 900); turn(w, r, ago: 90); list(r, awaited: awaited)
                for n in 1...45 { r.step("n\(n)", .work, ago: 60) }
                let start = w.clock
                await w.scan([])
                await w.pass(195) { [] }
                if prints { r.run = "r1"; r.step("c1", .command, "running"); r.run = "r2"; r.show() }
                await w.pass(1500) { [] }
                let sent = w.stalls(since: start)
                expect(sent.count == 1 && (prints ? 495...615 : 300...300).contains(sent[0]), "the item of a listed command, \(note): \(sent) \(r.watch!)")
            }
        }
        // The lead heard about the name in the list. A look that reaches further then finds the item, which is no new case.
        for next in [true, false] {
            for page in [true, false] {
                let (w, r) = world(), note = "next run \(next), on the page \(page)"
                r.step("c1", .command, "running", ago: 900)
                for n in 1...200 { r.step("n\(n)", .work, ago: 60) }
                if next { r.end(waiting: "c1") } else { list(r, awaited: true) }
                await w.scan([])
                await w.pass(300) { [] }
                expect(w.stalls.count == 1, "a name in the list, \(note): \(w.sent.map(\.time)) \(r.watch!)")
                if next { turn(w, r) } else { r.step("f1", .work) }
                (r.first, r.second) = (page ? nil : 40, nil); r.show()
                await w.pass(1800) { [] }
                expect(w.stalls.count == 1, "then its item, \(note): \(w.sent.map(\.time)) \(r.watch!)")
                await ends(w, r, "then its end, \(note)", item: true)
            }
        }
    }

    /// T3 can change the list of background commands and the item of a command at different times, in any order. The command
    /// ends once. Without a wait, the first of the two that shows it counts. With one, the list decides.
    static func stallEndOrder() async {
        typealias Task = RemoteActivity.Task
        enum Cover { case direction, talk, checkpoint }
        func list(_ r: Remote, awaited: Bool = false) { r.tasks = [Task(id: "c1", run: "r1", awaited: awaited)]; r.show() }
        func clear(_ r: Remote) { r.tasks = []; r.show() }
        func finish(_ r: Remote) { let now = r.run; r.run = "r1"; r.step("c1", .command); r.run = now; r.show() }
        func turn(_ w: World, _ r: Remote) { w.assign("x1", run: "r2", task: "task-r2"); r.turn("r2"); r.step("u-r2", .direction) }
        /// Three newer items hide the command. They follow the last page without a gap.
        func hide(_ r: Remote, _ cover: Cover) {
            if cover == .checkpoint { r.ignored(3) } else { for n in 1...3 { r.step("h\(n)", cover == .talk ? .talk : .direction) } }
        }
        func world(reach: Int = 30) -> (World, Remote) {
            let w = World(), r = Remote(w)
            (r.first, r.second) = (3, reach)
            return (w, r)
        }

        // The list drops the command, its item ends, and newer items hide it, each at one of three moments.
        let covers: [(Cover, Int)] = [(.direction, 30), (.talk, 3), (.checkpoint, 30), (.checkpoint, 3)]
        await withTaskGroup(of: Void.self) { group in
            for (cover, reach) in covers { for told in [true, false] { for awaited in [true, false] { for next in [true, false] { group.addTask {
                for order in 0..<27 {
                    let (drop, end, cut) = (order / 9, order / 3 % 3, order % 3), gap = order % 2 == 0 ? 105 : 15
                    let (w, r) = world(reach: reach), note = "list \(drop), item \(end), \(cover) \(cut), \(gap) s apart, reach \(reach), told \(told), awaited \(awaited), next run \(next)"
                    r.step("c1", .command, "running"); list(r, awaited: awaited)
                    await w.scan([])
                    if told { await w.pass(300) { [] } }
                    if next { turn(w, r); await w.pass(15) { [] } }
                    let before = w.stalls.count, start = w.clock + 15
                    for moment in 0..<3 {
                        if end == moment { finish(r) }
                        if drop == moment { clear(r) }
                        if cut == moment { hide(r, cover) }
                        await w.pass(gap) { [] }
                    }
                    await w.pass(900) { [] }
                    // The page shows the end of the item only before newer items hide it.
                    let ended = end < cut ? (awaited ? max(end, drop) : end) : max(drop, cut)
                    let due = (cover == .checkpoint ? ended : max(ended, cut)) * gap + 300, after = Array(w.stalls(since: start).dropFirst(before))
                    expect(before == (told ? 1 : 0) && after == [due] && w.text(before).contains("run active, no new step"), "\(note): \(after), not \(due)")
                }
            } } } } }
        }

        // Nobody waits for the command, and its item ended on the page. The list names it long after that, also after newer
        // items hide the item. That is no second end.
        for next in [true, false] {
            for cover in [nil, .direction, .checkpoint] as [Cover?] {
                for late in [285, 615, 2400] {
                    let (w, r) = world(), note = "the list is \(late) s late, next run \(next), \(cover.map { "\($0)" } ?? "on the page")"
                    r.step("c1", .command, "running"); list(r)
                    await w.scan([])
                    if next { turn(w, r); await w.pass(15) { [] } }
                    finish(r)
                    let start = w.clock + 15
                    await w.pass(15) { [] }
                    if let cover { hide(r, cover) }
                    await w.pass(late - 15) { [] }
                    clear(r)
                    await w.pass(1500) { [] }
                    expect(w.stalls(since: start) == [cover == .direction ? 315 : 300], "\(note): \(w.stalls(since: start))")
                }
            }
        }
        // The reported command ends behind the page, and the list never drops it. A second look finds the end.
        for next in [true, false] {
            for cover in [Cover.direction, .talk, .checkpoint] {
                let (w, r) = world()
                r.step("c1", .command, "running"); list(r)
                await w.scan([])
                await w.pass(300) { [] }
                if next { turn(w, r); await w.pass(15) { [] } }
                hide(r, cover)
                await w.pass(900) { [] }
                expect(w.stalls.count == 1, "open behind the page, next run \(next), \(cover): \(w.sent.map(\.time))")
                finish(r)
                let start = w.clock
                await w.pass(3600) { [] }
                let after = w.stalls(since: start).dropFirst()
                expect(after.count == 1 && (300...615).contains(after.first!), "ended behind the page, next run \(next), \(cover): \(after)")
            }
        }
        // Lookout starts after the end, so it knows only the name in the list. The item tells how long ago that was.
        for next in [true, false] {
            for shown in [true, false] {
                let (w, r) = world()
                r.items = []; r.step("c1", .command, ago: 900); list(r)
                if next { w.assign("x1", run: "r2", task: "task-r2"); r.turn("r2"); r.step("u-r2", .direction, ago: 600) }
                if !shown { for n in 1...3 { r.step("h\(n)", .work, ago: 600) } }
                let start = w.clock
                await w.scan([])
                await w.pass(900) { [] }
                clear(r)
                await w.pass(1500) { [] }
                expect(w.stalls(since: start) == [300], "ended before the first look, next run \(next), on the page \(shown): \(w.stalls(since: start))")
            }
        }
        // The worker waited for it when its item ended, and then no more. The list stays. That is the end.
        for next in [true, false] {
            let (w, r) = world()
            r.step("c1", .command, "running"); list(r, awaited: true)
            await w.scan([])
            await w.pass(300) { [] }
            if next { turn(w, r); await w.pass(15) { [] } }
            finish(r)
            await w.pass(30) { [] }
            list(r)
            let start = w.clock + 15
            await w.pass(1500) { [] }
            clear(r)
            await w.pass(1500) { [] }
            expect(Array(w.stalls(since: start).dropFirst()) == [300], "no wait after the end, next run \(next): \(w.stalls(since: start))")
        }
        // Another command of the run is still open. What the worker says then is no progress, but the end is.
        for cover in [Cover.talk, .checkpoint] {
            let (w, r) = world(reach: 3)
            r.step("c1", .command, "running"); r.step("c2", .command, "running"); list(r)
            await w.scan([])
            await w.pass(195) { [] }
            clear(r)
            await w.pass(15) { [] }
            finish(r)
            if cover == .talk { r.step("h1", .talk); r.step("h2", .talk) } else { r.ignored(2) } // The page still shows the other one.
            let start = w.clock + 15
            await w.pass(1200) { [] }
            expect(w.stalls(since: start) == [300], "beside an open command, \(cover): \(w.stalls(since: start)) \(r.watch!)")
        }
        // What Lookout remembers about ended commands does not grow.
        do {
            let (w, r) = world()
            var sizes: [Int] = []
            for n in 1...150 {
                r.step("b\(n)", .command, "running"); r.tasks = [Task(id: "b\(n)", run: "r1", awaited: false)]; r.show()
                await w.pass(15) { [] }
                hide(r, .checkpoint)
                await w.pass(15) { [] }
                clear(r)
                await w.pass(15) { [] }
                if n % 75 == 0 { sizes.append(w.savedText.utf8.count) }
            }
            expect(w.sent.isEmpty && abs(sizes[1] - sizes[0]) < 50, "the history of ended commands: \(sizes)")
        }
    }

    /// Lookout knows a command only by its name in T3's list, because newer items hide its item or the item ended before the
    /// first look. Then the worker no longer waits for it, and the list keeps it. While the worker waited, the list decided.
    /// From then on, the end of the item counts, wherever it is.
    static func stallListOnlyWait() async {
        typealias Task = RemoteActivity.Task
        enum Place { case page, near, far }
        enum Turn { case same, next, starts }
        func list(_ r: Remote, _ awaited: Bool, _ id: String = "c1", run: String = "r1") { r.tasks = [Task(id: id, run: run, awaited: awaited)]; r.show() }
        func clear(_ r: Remote) { r.tasks = []; r.show() }
        func finish(_ r: Remote) { let now = r.run; r.run = "r1"; r.step("c1", .command); r.run = now; r.show() }
        func begin(_ w: World, _ r: Remote, ago: Int = 0) { w.assign("x1", run: "r2", task: "task-r2"); r.turn("r2"); r.step("u-r2", .direction, ago: ago) }
        /// The worker waits for the command. Its item is on the page, or in reach of a second look, or further back.
        func world(_ place: Place, _ turn: Turn, _ status: String = "running", ago: Int = 0) -> (World, Remote) {
            let w = World(), r = Remote(w)
            (r.first, r.second) = (place == .page ? nil : 3, place == .far ? 3 : 30)
            r.items = []
            r.step("c1", .command, status, ago: 900)
            if place != .page { for n in 1...4 { r.step("f\(n)", .work, ago: ago) } }
            if turn == .next { begin(w, r, ago: ago); r.step("f5", .work, ago: ago) }
            if turn == .starts { r.end() }
            list(r, true)
            return (w, r)
        }
        /// The worker no longer waits. That can be the start of its next run.
        func free(_ w: World, _ r: Remote, _ turn: Turn) { if turn == .starts { begin(w, r) }; list(r, false) }

        // The item ended while the worker waited. So the end of the wait is the end, and the late list adds nothing.
        for turn in [Turn.same, .next, .starts] {
            // With old items on the page, Lookout cannot tell when the item ended, only that it did.
            for (place, early, ago) in [(.page, true, 0), (.near, true, 0), (.near, false, 0), (.near, false, 800)] as [(Place, Bool, Int)] {
                for wait in [45, 195, 270, 450, 900] where (wait > 300 ? turn != .next : turn != .starts) && (ago == 0 || wait == 900) {
                    let (w, r) = world(place, turn, early ? "completed" : "running", ago: ago), note = "\(turn) run, \(place), ended before the first look \(early), items \(ago) s old, after \(wait) s"
                    await w.scan([])
                    if !early { finish(r) }
                    await w.pass(wait) { [] }
                    let count = w.stalls.count
                    expect(count == (wait > 300 ? 1 : 0), "\(note), before: \(w.sent.map(\.time))")
                    free(w, r, turn)
                    let start = w.clock + 15
                    await w.pass(1500) { [] }
                    clear(r)
                    await w.pass(1500) { [] }
                    let after = Array(w.stalls(since: start).dropFirst(count))
                    expect(after == [300] && w.text(count).contains("run active, no new step"), "\(note): \(after)")
                }
            }
        }

        // The look before the message saw the ended item. No look reaches it after the wait.
        for turn in [Turn.same, .starts] {
            let (w, r) = world(.near, turn, "completed")
            await w.scan([])
            await w.pass(450) { [] }
            r.second = 3
            free(w, r, turn)
            let start = w.clock + 15
            await w.pass(1500) { [] }
            expect(w.stalls(since: start) == [-165, 300], "\(turn) run, an ended item out of reach: \(w.stalls(since: start))")
        }

        // It still runs. The lead knows about it, so nothing more goes out until it ends. Second looks stay rare.
        for turn in [Turn.same, .starts] {
            for place in [Place.near, .far] {
                let (w, r) = world(place, turn), note = "\(turn) run, \(place), still open"
                await w.scan([])
                await w.pass(450) { [] }
                free(w, r, turn)
                let looks = w.confirmed.count
                await w.pass(1800) { [] }
                expect(w.stalls.count == 1 && w.confirmed.count - looks <= 7, "\(note): \(w.sent.map(\.time)) \(w.confirmed.count - looks)")
                if place == .near { finish(r) } else { clear(r) }
                let start = w.clock + 15
                await w.pass(1800) { [] }
                clear(r)
                await w.pass(1500) { [] }
                let after = Array(w.stalls(since: start).dropFirst())
                expect(after.count == 1 && (place == .far ? 300...300 : 285...600).contains(after[0]), "\(note), then its end: \(after)")
            }
        }
        // The lead does not know about it. It is an open command of this run, and what the worker says is no progress.
        for (place, id) in [(.near, "c1"), (.far, "c1"), (.page, "b1")] as [(Place, String)] {
            for talks in [false, true] {
                let (w, r) = world(place, .same, id == "c1" ? "running" : "completed"), note = "\(id), \(place), talks \(talks)"
                list(r, true, id)
                await w.scan([])
                await w.pass(195) { [] }
                list(r, false, id)
                let start = w.clock + 15
                for n in 1...8 { await w.pass(120) { [] }; if talks { r.step("m\(n)", .talk) } }
                expect(w.stalls(since: start) == [300] && w.text().contains("a command open"), "an open command, \(note): \(w.stalls(since: start)) \(w.text())")
            }
        }
        // It ends behind the page after the wait. The item tells when.
        do {
            let (w, r) = world(.near, .same)
            await w.scan([])
            await w.pass(195) { [] }
            list(r, false)
            await w.pass(105) { [] }
            finish(r)
            let start = w.clock
            await w.pass(1500) { [] }
            clear(r)
            await w.pass(1500) { [] }
            expect(w.stalls.count == 1 && (300...315).contains(w.stalls(since: start)[0]) && w.text().contains("run active, no new step"), "ended after the wait: \(w.stalls(since: start)) \(w.text())")
        }
        // The worker waits again, so the list decides again. A second look reaches the item only after that.
        do {
            let (w, r) = world(.far, .same)
            await w.scan([])
            await w.pass(450) { [] }
            list(r, false)
            await w.pass(60) { [] }
            list(r, true); finish(r)
            await w.pass(900) { [] }
            r.second = 30; list(r, false)
            let start = w.clock + 15
            await w.pass(1500) { [] }
            expect(w.stalls(since: start).last == 300 && w.stalls.count == 2, "a second wait: \(w.stalls(since: start))")
        }
        do {
            let (w, r) = world(.near, .next)
            await w.scan([])
            await w.pass(45) { [] }
            list(r, false)
            await w.pass(45) { [] }
            list(r, true); finish(r)
            await w.pass(105) { [] }
            list(r, false)
            let start = w.clock + 15
            await w.pass(1500) { [] }
            expect(w.stalls(since: start) == [300], "a second wait for a command of the earlier run: \(w.stalls(since: start))")
        }
        // After the run ended, a command without a wait still explains nothing.
        for place in [Place.page, .near, .far] {
            let (w, r) = world(place, .starts, place == .page ? "completed" : "running")
            await w.scan([])
            await w.pass(195) { [] }
            list(r, false)
            await w.pass(1500) { [] }
            expect(w.sent.isEmpty && r.watch?.signal == nil && r.watch?.hold == Hold.otherWork.rawValue, "a run that ended, \(place): \(w.sent.map(\.time)) \(r.watch!)")
        }
        // A command of another run with the same ID ended. That says nothing about the one in the list.
        do {
            let (w, r) = world(.far, .starts)
            await w.scan([])
            await w.pass(450) { [] }
            free(w, r, .starts)
            r.step("other%3Ac1", .command)
            await w.pass(1800) { [] }
            expect(w.stalls.count == 1, "the same ID in another run: \(w.sent.map(\.time)) \(r.watch!)")
        }
    }

    /// This Mac's clock goes back after the worker stopped waiting for a command that only T3's list shows. The silence then
    /// starts again at the new time, and the stored end of the wait must not lie after it.
    static func stallReleaseClock() async {
        /// The command is behind the page, in reach of a second look. The linked machine keeps its own time.
        func world(next: Bool, _ status: String) async -> (World, Remote) {
            let w = World(), r = Remote(w)
            (r.first, r.second) = (3, 30)
            r.items = []
            r.step("c1", .command, status, ago: 900)
            for n in 1...4 { r.step("f\(n)", .work) }
            if next { w.assign("x1", run: "r2", task: "task-r2"); r.turn("r2"); r.step("u-r2", .direction); r.step("f5", .work) }
            r.tasks = [.init(id: "c1", run: "r1", awaited: true)]; r.show()
            await w.scan([])
            await w.pass(195) { [] }
            r.tasks = [.init(id: "c1", run: "r1", awaited: false)]; r.show()
            await w.pass(30) { [] }
            expect(w.sent.isEmpty, "before the clock goes back: \(w.sent.map(\.time))")
            return (w, r)
        }
        func pass(_ w: World, _ r: Remote, _ seconds: Int, _ note: String) async {
            for _ in 0..<(seconds / 15) {
                await w.pass(15) { [] }
                guard let watch = r.watch, watch.moved <= w.clock, watch.since <= w.clock else { return expect(false, "\(note), a time in the future: \(r.watch!)") }
            }
        }
        for next in [false, true] {
            for back in [60, 330, 600, 7200] {
                // The item ended before the first look.
                let (w, r) = await world(next: next, "completed"), note = "back by \(back) s, next run \(next)"
                w.clock -= back
                let start = w.clock + 15
                await pass(w, r, 1500, note)
                expect(w.stalls(since: start) == [300], "\(note): \(w.stalls(since: start))")
            }
        }
        // It ends after that. Then the worker does one more step.
        let back = 7200, (w, r) = await world(next: false, "running"), note = "back by \(back) s, then the end"
        w.clock -= back
        await pass(w, r, 105, note)
        r.put("CANARY%3Aitem%3Ac1", .command, at: w.clock + back - 2220)
        await pass(w, r, 210, note)
        r.put("CANARY%3Aitem%3Af9", .work, at: w.clock + back - 2220)
        let start = w.clock + 15
        await pass(w, r, 900, note)
        expect(w.stalls(since: start) == [300], "\(note) and a step: \(w.stalls(since: start))")
    }

    /// This Mac's clock goes back after a message. The waits between messages keep their length in real time.
    static func stallClockAfterMessage() async {
        /// Real seconds since the start, whatever the clock shows.
        final class Time { var skew = 0 }
        for back in [60, 330, 600, 7200] {
            // A silent run works again, before or after the clock passes the time of the message once more.
            for work in [15, 300, 600, 900] {
                let w = World(), r = Remote(w), time = Time(), note = "back by \(back) s, work after \(work) s"
                func real() -> Int { w.clock + time.skew }
                await w.scan([])
                await w.pass(300) { [] }
                expect(w.stalls.count == 1, "a silent run: \(w.sent)")
                let first = real()
                w.clock -= back; time.skew += back
                await w.pass(work) { [] }
                expect(w.stalls.count == 1, "\(note), no new work: \(w.sent)")
                r.step("f2", .work)
                let worked = real()
                var again: [Int] = []
                for _ in 1...160 { let count = w.stalls.count; await w.pass(15) { [] }; if w.stalls.count > count { again.append(real()) } }
                expect(again.count == 1 && again[0] - first >= 600 && (300...615 + 15).contains(again[0] - worked), "\(note), then silence: \(again.map { $0 - worked }) after work, \(again.map { $0 - first }) after the message")
            }
            // A send that failed is tried again after two minutes, three times in all. One that may have arrived is not.
            for (answer, tries) in [("unavailable", 3), ("refused", 3), ("denied", 3), ("uncertain", 1), ("steered", 1)] {
                let w = World(), r = Remote(w), time = Time(), note = "\(answer), back by \(back) s"
                r.step("c1", .command, "running")
                w.answer = answer
                var sends: [Int] = []
                await w.scan([])
                for n in 1...240 {
                    let count = w.stalls.count
                    await w.pass(15) { [] }
                    if w.stalls.count > count { sends.append(w.clock + time.skew) }
                    // After the first and the second send, and once more.
                    if [21, 60, 120].contains(n) { w.clock -= back; time.skew += back }
                }
                expect(sends.count == tries && zip(sends.dropFirst(), sends).allSatisfy { $0 - $1 >= 120 } && sends.last! - sends[0] <= 1500, "\(note): \(sends.map { $0 - sends[0] })")
            }
            // It works after the clock went back.
            let w = World(), r = Remote(w)
            r.step("c1", .command, "running")
            w.answer = "unavailable"
            await w.scan([])
            await w.pass(300) { [] }
            w.clock -= back; w.answer = "steered"
            let start = w.clock + 15
            await w.pass(3600) { [] }
            expect(w.stalls.count == 2 && (105...315).contains(w.stalls(since: start)[1]), "a retry, back by \(back) s: \(w.stalls(since: start))")
        }
        // The clock was wrong during the message and then jumps back.
        let w = World(), r = Remote(w)
        await w.scan([])
        w.clock += 7200
        await w.pass(315) { [] }
        expect(w.stalls.count == 1, "a clock that is ahead: \(w.sent)")
        w.clock -= 7200
        r.step("f2", .work)
        let start = w.clock + 15
        await w.pass(1800) { [] }
        expect(w.stalls.count == 2 && w.stalls(since: start)[1] == 600, "the clock is right again: \(w.stalls(since: start))")
    }

    /// A clock that steps, just where a comparison could fail.
    static func stallClocks() async {
        // This Mac's clock goes back to exactly the last change, right after a second look that failed.
        for back in [285, 300, 315] {
            let w = World(), r = Remote(w)
            r.step("c1", .command, "running")
            w.deaf = [r.key]
            await w.scan([])
            await w.pass(300) { [] }
            expect(w.confirmed.count == 1, "one second look: \(w.confirmed.count)")
            w.deaf = []
            w.clock -= back + 15
            let start = w.clock + 15
            await w.pass(600) { [] }
            expect(w.stalls(since: start) == [300], "this Mac's clock went back by \(back) s: \(w.stalls(since: start))")
        }
        // It goes back by less than one sweep took. Then the last second look lies ahead, and no wait follows from it.
        do {
            let w = World(), r = Remote(w)
            r.step("c1", .command, "running")
            await w.scan([])
            await w.pass(300 - 15) { [] }
            w.deaf = [r.key]
            w.onClock = { [unowned w] in w.clock += 2 }
            await w.pass(15) { [] }
            w.onClock = {}
            let watch = r.watch!
            expect(w.confirmed.count == 1 && watch.second!.time > watch.checked + 1, "a slow sweep: \(w.confirmed.count) \(watch)")
            w.clock = watch.checked + 1
            await w.scan([])
            expect(w.confirmed.count == 2, "a second look that lies ahead: \(w.confirmed.count)")
        }
        // This Mac slept, or its clock jumped, while the other one only saved checkpoints. No item then ties the two clocks. Output
        // that the second look finds can be new.
        for jump in [600, 3600, -600] {
            let w = World(), r = Remote(w)
            r.first = 40
            r.step("c1", .command, "running"); for n in 1...45 { r.step("m\(n)", .talk) }
            await w.scan([])
            w.clock += jump
            r.ignored(40)
            await w.pass(285) { [] }
            r.put("CANARY%3Aitem%3Ac1", .command, "running", at: w.clock - 2220 - jump)
            let printed = w.clock
            await w.pass(1200) { [] }
            expect(w.stalls.count == 1 && (300...615).contains(w.stalls(since: printed)[0]), "output after a jump of \(jump) s: \(w.stalls(since: printed))")
        }
    }

    /// Nothing changes in these histories. So the lead hears once, 300 s after the first look, wherever T3 cuts the pages.
    static func stallSplits(_ seed: UInt64) async {
        var random = Random(state: seed &* 7919)
        for round in 1...6 {
            let w = World(), r = Remote(w), count = Int.random(in: 2...60, using: &random)
            r.items = []
            for n in 0..<count {
                let time = w.clock - 9000 + n * 7 + Int.random(in: 0...20, using: &random)
                switch Int.random(in: 0..<10, using: &random) {
                case 0: r.put("n:u\(n)", .direction, at: time)
                case 1, 2: r.put("n:f\(n)", .work, at: time)
                case 3: r.put("n:\(n)", .command, "running", at: time + Int.random(in: 0...300, using: &random))
                case 4: r.put("n:\(n)", .command, at: time)
                case 5, 6: r.put("n:\(n)", .command, "failed", command: "CANARY make", at: time)
                default: r.put("n:m\(n)", .talk, at: time)
                }
            }
            r.first = Int.random(in: 1...count, using: &random)
            r.second = Int.random(in: r.first!...count, using: &random)
            if Bool.random(using: &random) { r.end(waiting: Bool.random(using: &random) ? "\(Int.random(in: 0..<count, using: &random))" : nil) }
            r.show()
            // A change that only the second look shows, and that is newer than the first page, can be that much later than the first look.
            let newest = { (count: Int) in r.items.suffix(count).map(\.updated).max()! / 1000 }, later = max(0, newest(r.second!) - newest(r.first!))
            let start = w.clock
            await w.scan([])
            await w.pass(1500) { [] }
            expect(w.stalls.count == 1 && (300...(300 + (later + 14) / 15 * 15)).contains(w.stalls(since: start)[0]) && w.confirmed.count <= (later == 0 ? 1 : 2) + (r.items.contains(where: \.isOpen) ? 4 : 0), "seed \(seed), history \(round), \(r.first!) and \(r.second!) of \(count) items: \(w.stalls(since: start)) \(w.confirmed.count) \(String(describing: r.watch))")
        }
    }

    /// What must be true for the lead and the history when a message goes out.
    static func stallEvidence() async {
        // The looks take time. What the user says to the lead from their start on still counts.
        for (first, second) in [(0, 8), (8, 0), (4, 4)] {
            for offset in [-4, 0, 3] {
                let w = World(), r = Remote(w)
                r.step("c1", .command, "running")
                await w.scan([])
                await w.pass(285) { [] }
                w.clock += 15
                w.duringAsk = { [unowned w] in w.clock += first }
                w.duringConfirm = { [unowned w] in w.clock += second }
                w.say("lead", "wait", at: offset)
                await w.scan([])
                expect(w.sent.isEmpty && r.watch?.hold == Hold.direction.rawValue, "the user spoke \(offset) s after the start, looks of \(first) s and \(second) s: \(w.sent) \(String(describing: r.watch))")
            }
        }

        // A follow-up that waits has no run yet. The run that T3 knows still counts for its stall, but not for approvals.
        for (note, status) in [("waits to start", "pending"), ("started", "running")] {
            let w = World(), r = Remote(w)
            r.step("c1", .command, "running")
            let start = w.clock
            await w.scan([])
            w.assign("x1", run: nil, status: status, task: "task-next")
            await w.pass(900) { [] }
            expect(w.askedRuns[r.key] == [] && w.askedKnown[r.key] == ["r1"], "a follow-up that \(note): \(w.askedRuns) \(w.askedKnown)")
            expect(w.stalls(since: start) == [300], "a follow-up that \(note): \(w.stalls(since: start))")
        }

        // A new silence has its own tries.
        let tried = World(), q = Remote(tried)
        tried.answer = "unavailable"
        await tried.scan([])
        for _ in 1...2 { await tried.pass(1200) { [] }; q.step("f", .work) }
        expect(tried.stalls.count == 6, "three tries for each silence: \(tried.stalls.map(\.time))")

        // Near the limit, only a new entry needs room.
        for (free, both) in [(1, true), (0, false)] {
            let w = World(), all = [Remote(w, "y1"), Remote(w, "y2")]
            w.answer = "unavailable"
            all[0].step("c1", .command, "running")
            await w.scan([])
            await w.pass(45) { [] }
            all[1].step("c1", .command, "running")
            await w.pass(255) { [] }
            expect(w.stalls.count == 1 && w.text().contains("tasky1") && !w.text().contains("tasky2"), "the first try: \(w.sent)")
            var state = w.saved
            for n in 1..<(Limit.incidents - free) {
                state.incidents["remote:x:\(n)|stall"] = Incident(stage: .lead, target: "other", outcome: "steered", sent: w.clock, since: w.clock, seen: w.clock, event: "", revision: "", attempts: 1, request: "")
            }
            try! JSONEncoder().encode(state).write(to: w.state)
            w.answer = "steered"
            await w.pass(120) { [] }
            expect(w.stalls.count == 2 && w.text(1).contains("tasky1") && w.text(1).contains("tasky2") == both, "room for \(free): \(w.stalls.map(\.text))")
            expect(w.saved.incidents.count == Limit.incidents, "the history stays within its limit: \(w.saved.incidents.count)")
        }

        // The record of an earlier silence stays until the next message has its own.
        for (note, block, clear) in [
            ("no second look", { w, r in w.deaf = [r.key] }, { w, _ in w.deaf = [] }),
            ("a cooldown", { w, _ in w.clock -= 1 }, { _, _ in }),
            ("a lead that is not ready", { w, _ in w.request("b1", in: "lead") }, { w, _ in w.close("b1") }),
        ] as [(String, (World, Remote) -> Void, (World, Remote) -> Void)] {
            let w = World(), r = Remote(w)
            await w.scan([])
            await w.pass(300) { [] }
            expect(w.stalls.count == 1, "the first silence: \(w.sent)")
            await w.pass(330) { [] }
            r.step("f2", .work)
            await w.pass(285) { [] }
            block(w, r)
            if note == "a cooldown" { w.clock += 1; await w.scan([w.row("duplicate", "w2")]) }
            let before = w.saved.incidents.filter { $0.key.hasSuffix("|stall") }
            await w.pass(45) { [] }
            let after = w.saved.incidents.filter { $0.key.hasSuffix("|stall") }
            expect(w.stalls.count == 1 && after.count == 1 && after.mapValues(\.request) == before.mapValues(\.request), "\(note): \(w.stalls.count) \(after)")
            clear(w, r)
            await w.pass(600) { [] }
            let last = w.saved.incidents.filter { $0.key.hasSuffix("|stall") }
            expect(w.stalls.count == 2 && last.count == 1 && last.values.first?.attempts == 1 && last.values.first?.request == w.stalls.last?.request, "after \(note): \(w.stalls.count) \(last)")
        }
    }

    /// The second look has its own short time limit, and the machine that does not answer gets no message.
    static func stallTimeLimit() async {
        let w = World()
        w.confirmTime = .milliseconds(500)
        let all = [Remote(w, "y1"), Remote(w, "y2")]
        all.forEach { $0.step("c1", .command, "running") }
        await w.scan([])
        await w.pass(285) { [] }
        w.duringConfirm = { [unowned w] in w.silent = ["wsl/y1"] }
        let began = Date()
        await w.pass(15) { [] }
        expect(Date().timeIntervalSince(began) < 3 && w.stalls.count == 1 && w.text().contains("tasky2") && !w.text().contains("tasky1"), "a machine that stopped to answer: \(w.sent)")
    }

    /// Random histories of one worker. The rules are checked against what the test itself did, not against the policy's state.
    static func stallSequence(_ seed: UInt64) async {
        do {
            var random = Random(state: seed)
            let w = World(), r = Remote(w), short = seed % 2 == 0
            if short { r.first = Int.random(in: 1...4, using: &random) }
            // `work` counts the real steps. `changed` is the time of the last change of any kind. An open command gets one
            // message however much happens beside it, and silence one for each step that it follows.
            var work = 0, changed = w.clock, excused = false, open: String?, next = 0, told: [String: Int] = [:], log: [String] = []
            var subject: String { open ?? "step \(work)" }
            await w.scan([])
            for _ in 0..<100 {
                let active = r.phase == .active
                switch Int.random(in: 0..<30, using: &random) {
                case 0, 1: if active { next += 1; work += 1; r.step("f\(next)", .work); changed = w.clock; log.append("work") }
                case 2, 3: if active, open == nil { next += 1; work += 1; open = "c\(next)"; r.step("c\(next)", .command, "running"); changed = w.clock; log.append("command") }
                case 4: if let id = open {
                    work += 1; open = nil
                    if active { r.step(id, .command) } else { r.turn("r\(next + 100)"); r.tasks = []; r.step(id, .command) }
                    changed = w.clock; log.append("done") }
                case 5: if active, let id = open { r.end(waiting: id); changed = w.clock; log.append("turn ended") }
                case 6: if active { next += 1; r.step("m\(next)", .talk); if open == nil { work += 1; changed = w.clock }; log.append("talk") }
                case 7: r.waits = [Hold.request, .delegates, .monitor, .needsUser].randomElement(using: &random); r.show(); excused = true; log.append("waits")
                case 8, 9, 10: if excused { r.waits = nil; r.show(); excused = false; changed = w.clock; log.append("waits no more") }
                case 11: w.clock += 200; changed = w.clock; log.append("slept")
                default: break
                }
                let quiet = [15, 30, 60, 120].randomElement(using: &random)!, before = w.stalls.count
                for _ in 0..<(quiet / 15) {
                    w.clock += 15
                    await w.scan([])
                    for sent in w.stalls.dropFirst(before + (told[subject] ?? 0)) where sent.time == w.clock {
                        expect(!excused && w.clock - changed >= 300, "seed \(seed): a message after \(w.clock - changed) s, excused \(excused): \(log.suffix(8))")
                        told[subject, default: 0] += 1
                    }
                    // With short pages, only a second look finds the end of a command. It then counts as a moment ago.
                    if !excused, w.clock - changed >= (short ? 660 : 345), told[subject] == nil {
                        // Silence of the same run re-arms only ten minutes after the last message.
                        let recent = w.stalls.last.map { w.clock - $0.time < (short ? 960 : 660) } ?? false
                        expect(recent, "seed \(seed): no message after \(w.clock - changed) s: \(log.suffix(8)) \(String(describing: r.watch))")
                    }
                }
            }
            expect(told.values.allSatisfy { $0 == 1 } && told.values.reduce(0, +) == w.stalls.count, "seed \(seed): one message for one piece of work: \(told)")
            expect(!w.stalls.isEmpty || seeds.count == 1, "seed \(seed) sent nothing")
            // With short pages, a command can end where only the second look finds it.
            expect(short ? w.confirmed.count <= (w.clock - 1_800_000_000) / 300 : w.confirmed.count == w.stalls.count, "seed \(seed): a second look only for a message: \(w.confirmed.count) \(w.stalls.count)")
        }
    }
}
