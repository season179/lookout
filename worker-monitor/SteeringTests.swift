import Foundation
import SQLite3

// Synthetic tests of the delivery policy. A fake sender records messages. No T3 server, login or real database.

var failures = 0, checks = 0
func expect(_ ok: Bool, _ note: String = "", line: Int = #line) {
    checks += 1
    if !ok { failures += 1; print("FAIL line \(line): \(note)") }
}

/// `after` is the completed run that a new turn must directly follow.
struct Sent: Equatable { let thread: String, run: String?, after: String?, text: String, request: String, time: Int }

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
    /// What T3 answers when it is asked for one of these leads, instead of `linked`.
    var linkedFor: [String: [String: Int]?] = [:]
    /// Linked workers whose machine never answers.
    var silent: Set<String> = []
    /// Runs while a linked machine is asked, after T3's assignments were read.
    var duringAsk: () -> Void = {}
    var remoteTime = Duration.seconds(6)
    private(set) var asked: [String] = [], askedRuns: [String: [String]] = [:], mostAtOnce = 0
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

    private func ask(_ worker: RemoteWorker) async -> [String: Int]? {
        let key = "\(worker.environment)/\(worker.thread)"
        let waits = lock.withLock {
            asked.append(key)
            askedRuns[key] = worker.runs
            asking += 1
            mostAtOnce = max(mostAtOnce, asking)
            duringAsk()
            return silent.contains(key)
        }
        defer { lock.withLock { asking -= 1 } }
        if let answer = linkedFor[worker.lead] { return answer }
        if waits { try? await Task.sleep(for: .seconds(60)); return nil }
        return lock.withLock { linked[key] }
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
            self.sent.append(Sent(thread: thread, run: run, after: after, text: text, request: request, time: self.clock))
            self.duringSend()
            return self.answer
        }, approvals: { await self.ask($0) }, remoteTime: remoteTime, notify: { self.mac.show($0, $1, at: self.clock) }).deliver()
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
        await pauses()
        await files()
        await largeTask()
        for seed in seeds { await simulate(seed) }
        finish()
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
