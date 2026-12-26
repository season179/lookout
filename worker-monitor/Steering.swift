import Foundation
import SQLite3

// Decides which signals from the latest scan reach a worker or its lead, and when.
// A message holds fixed text, short IDs and counters only. Titles, commands, advice and model text never enter it.

// MARK: - Policy

/// What must still be true in T3 just before a message goes out.
enum Check {
    /// New activity in the run cancels the signal.
    case silence
    case openCommand
    case openRequest
    /// The run has ended with no command or worker left, yet its lead still counts the task as open.
    case endedRun
    /// T3 has recorded no start for the run.
    case unstarted
}

struct Rule {
    let code: String
    /// Codes in one family describe the same issue. A run gets one message per family, not per code.
    let family: String
    /// The lead gets the first message. Otherwise the worker does, and the lead only if nothing changes.
    var leadFirst = false
    /// A lead without a parent can act on this signal in its own run.
    var solo = true
    var checks: Set<Check> = []
    let what: String
    let next: String
}

/// Most urgent first. A thread gets one message per cooldown, so the order decides which one.
let rules: [Rule] = [
    Rule(code: "waiting_input", family: "waiting_input", leadFirst: true, solo: false, checks: [.openRequest],
         what: "A worker is waiting for an answer.",
         next: "Check whether the worker can continue in a way that is already authorized, and tell it so. If only the user can decide, tell the user exactly what is needed. Do not answer for the user."),
    Rule(code: "handoff", family: "handoff", leadFirst: true, solo: false, checks: [.openCommand],
         what: "A worker result is ready to read, but some of its commands are still open.",
         next: "Read the result now. Then check whether an open command could still change it. Do not repeat checks that already passed."),
    Rule(code: "reconcile", family: "reconcile", leadFirst: true, solo: false, checks: [.silence, .endedRun],
         what: "A worker's run has ended, but its assignment is still open.",
         next: "Read the worker's last result, and check for work or children that it left pending, before you consider a replacement. A failed run can still hold a usable result. Then close the assignment or continue it."),
    Rule(code: "quota", family: "quota", leadFirst: true, solo: false, checks: [.silence, .unstarted],
         what: "A delegated task has not started, and its provider recently reported a usage limit, possibly to another worker.",
         next: "Check the provider's limit and whether an account switch let this worker start. Account for this attempt before you use another account or provider that your instructions allow."),
    Rule(code: "not_started", family: "not_started", leadFirst: true, solo: false, checks: [.silence, .unstarted],
         what: "A delegated task was accepted, but its worker shows no sign of starting.",
         next: "Check the worker's status and its provider limit. Account for this attempt before you assign a replacement."),
    Rule(code: "permissions", family: "permissions", leadFirst: true,
         what: "A run keeps stopping for permission.",
         next: "Find what the requests have in common, such as a path outside the writable task folder. Use a route that is already allowed. Keep the access limits."),
    Rule(code: "duplicate", family: "duplicate", leadFirst: true, checks: [.openCommand],
         what: "Related runs have the same command open.",
         next: "Check which run owns this command and whether both results are needed. Keep one owner for a full run."),
    Rule(code: "risk", family: "risk", leadFirst: true,
         what: "This work grew beyond the request, and a concrete risk such as data loss or unsafe access may justify it.",
         next: "Tell the user now what the risk is, what evidence shows it and how it changes the work. Keep the safeguards and the checks that cover it. Separate anything that the risk does not need."),
    Rule(code: "delegation", family: "delegation", leadFirst: true,
         what: "The work assigned here may no longer match the user's latest goal.",
         next: "Compare each open assignment with the user's latest message. Update or narrow an assignment that does not match, and give the worker the exact files and environment it needs."),
    Rule(code: "review_scope", family: "review_scope", leadFirst: true,
         what: "A review may have moved beyond the original request.",
         next: "Compare each open finding with the request and with the base version. Keep real regressions. Separate new issues so that they do not hold up this change."),
    Rule(code: "enough", family: "scope",
         what: "There may already be enough evidence to deliver.",
         next: "Check whether a remaining step could change the answer. If none can, deliver now and name what is unverified."),
    Rule(code: "scope", family: "scope",
         what: "This work may have grown beyond the request.",
         next: "Compare the current step with the original request. Give the first direct answer, then say what extra work remains and why it is needed."),
    Rule(code: "overbuild", family: "scope",
         what: "This work may be more than the request needs. It may have drifted, or gone on after there was enough evidence.",
         next: "Compare the current step with the original request. If the request is already answered, deliver now and name what is unverified. Otherwise separate or drop the parts that it does not need. Keep checks for real regressions and data loss."),
    Rule(code: "repeat", family: "repeat",
         what: "The same command ran several times in a row. This can be a normal retry.",
         next: "Compare the last results. If they give no new information, change the input or report the blocker."),
    Rule(code: "investigate", family: "stall",
         what: "Recent activity looks like a loop, a blocker or a setup problem.",
         next: "Check the actual path, permissions, history and launch environment before another attempt. Name the blocker and the new information that the next step will give. Use isolated evidence for desktop checks."),
    Rule(code: "check_command", family: "stall", checks: [.silence, .openCommand],
         what: "An open command shows no new output.",
         next: "Inspect the process that is running now and its log. Confirm which stage really started. Output can be buffered, so silence alone does not prove a hang."),
    Rule(code: "slow", family: "stall", checks: [.silence, .openCommand],
         what: "A command is taking longer than similar runs.",
         next: "Check its log, its process and how much is finished before you predict an end time. More tests or a busy Mac can explain it."),
    Rule(code: "quiet", family: "stall", checks: [.silence],
         what: "An active run shows no visible activity. This can be a normal wait.",
         next: "Name what the run is waiting for, and check that it is really running. If the wait is expected, continue."),
]

/// Why a signal has no message yet. Shown in the report, so the text is fixed.
enum Hold: String, Error {
    case early = "too early"
    case needsUser = "needs you"
    case resumed = "after a pause"
    case sharedPause = "shared pause"
    case cooldown = "cooldown"
    case full = "limit reached"
    case stale = "scan too old"
    case unreadable = "T3 unreadable"
    case closed = "thread closed"
    case newerRun = "newer run"
    case ended = "run ended"
    case interrupted = "interrupted"
    case resolved = "resolved"
    case activity = "new activity"
    case busy = "process active"
    case direction = "new direction"
    case delegates = "workers active"
    case taskClosed = "task closed"
    case request = "request pending"
    case notReady = "target not ready"
}

/// All times are in seconds.
enum Limit {
    static let scanAge = 45
    static let request = 60
    static let approvals = 3
    /// Between messages to one thread, before a failed send is tried again, and before a lead hears about its worker.
    static let cooldown = 120
    /// Before the same issue in the same run can count as new.
    static let rearm = 600
    /// A signal must be absent this long to count as cleared.
    static let cleared = 60
    /// Scans run every 15 seconds. A longer gap means sleep or a stopped monitor.
    static let gap = 90
    static let settle = 180
    /// Runs that went quiet this close together share one cause, until `sharedPause`.
    static let together = 10
    static let sharedPause = 600
    static let attempts = 3
    static let keep = 86400
    static let incidents = 1000
}

// MARK: - Report and saved state

struct Row {
    let id, run, parent, code, signal, event, revision, cpu: String
    let quiet, pending, observed, checked, approvalAge, approvals, elapsed, baseline: Int

    init?(_ json: [String: Any]) {
        func text(_ key: String) -> String { json[key] as? String ?? "" }
        func count(_ key: String) -> Int { max(0, (json[key] as? NSNumber)?.intValue ?? 0) }
        id = text("id"); run = text("run"); parent = text("parent"); code = text("code")
        signal = text("signal"); cpu = text("cpu")
        event = String(text("event").prefix(256)); revision = String(text("revision").prefix(256))
        quiet = count("quiet"); pending = count("pending")
        observed = count("observed"); checked = count("checked")
        approvalAge = count("approval_age"); approvals = count("approvals")
        elapsed = count("command_elapsed"); baseline = count("baseline")
        guard !id.isEmpty, !run.isEmpty else { return nil }
    }

    /// Direction newer than this can make the signal obsolete. A model's answer is as old as its evidence.
    /// The scan reads T3 a few seconds before it records the time.
    var evidence: Int { (signal == code ? observed : min(checked, observed)) - 5 }
}

enum Stage: String, Codable { case worker, lead, solo }

struct Incident: Codable {
    var stage: Stage
    var target: String
    /// `reserved` is on disk before a send. If it is still there later, the send may have happened.
    var outcome: String
    var sent: Int
    /// The last send or meaningful progress.
    var since: Int
    var seen: Int
    var event: String
    var revision: String
    var attempts: Int
    var request: String

    var reached: Bool { outcome == "steered" || outcome == "notified" }
    var notSent: Bool { outcome == "unavailable" || outcome == "refused" }
}

struct State: Codable {
    var last = 0
    var resumed = 0
    var incidents: [String: Incident] = [:]
}

// MARK: - Live T3 state

/// Read-only view of T3's database.
final class T3 {
    private var db: OpaquePointer?

    init(path: String) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw Hold.unreadable
        }
        sqlite3_busy_timeout(db, 2000)
    }

    deinit { sqlite3_close(db) }

    /// Every check inside sees one moment of the database.
    func snapshot<T>(_ body: () throws -> T) throws -> T {
        _ = try value("BEGIN")
        defer { _ = try? value("COMMIT") }
        return try body()
    }

    /// The first row's columns, or nil without a row.
    private func value(_ sql: String, _ args: String...) throws -> [String]? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Hold.unreadable }
        defer { sqlite3_finalize(statement) }
        for (index, arg) in args.enumerated() {
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, Int32(index + 1), arg, -1, copy) == SQLITE_OK else { throw Hold.unreadable }
        }
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            return (0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            }
        default: throw Hold.unreadable
        }
    }

    /// The run to steer, or nil to wake an idle lead. Throws the reason when no message may go out.
    func target(_ thread: String, for row: Row, _ rule: Rule) throws -> String? {
        guard let parent = try parent(of: row.id) else { throw Hold.closed }
        guard parent == row.parent, let own = try latestRun(row.id, or: row.run), own.id == row.run else { throw Hold.newerRun }
        if try stopped(row.id, own) { throw Hold.interrupted }
        let active = ["queued", "preparing", "starting", "running", "waiting"].contains(own.status)
        if rule.checks.contains(.endedRun) {
            if try active || hasOpenCommand(row.run) { throw Hold.resolved }
            if try hasActiveWorker(row.id) { throw Hold.delegates }
        } else if !active, thread == row.id || !rule.checks.contains(.openCommand) {
            // An ended run cannot be steered, but its lead can still act on a command that it left open.
            throw Hold.ended
        }
        if rule.checks.contains(.unstarted), try hasStarted(row.run) { throw Hold.resolved }
        if rule.checks.contains(.openCommand), try !hasOpenCommand(row.run) { throw Hold.resolved }
        if rule.checks.contains(.openRequest), try !hasRequest(row.id) { throw Hold.resolved }
        if rule.checks.contains(.silence), try hasActivity(row.run, after: row.observed - 5) { throw Hold.activity }
        if rule.code == "quiet", try hasActiveWorker(row.id) { throw Hold.delegates }
        let evidence = rule.code == "limits" ? row.observed - 5 : row.evidence
        if try hasDirection(row.id, after: evidence) { throw Hold.direction }

        var goal = own
        if !parent.isEmpty {
            // A cancelled assignment or a new user instruction vetoes even a worker-only nudge.
            guard try self.parent(of: parent) != nil, let run = try latestRun(parent) else { throw Hold.closed }
            if try stopped(parent, run) { throw Hold.interrupted }
            guard try isOpenTask(parent, child: row.id, rule) else { throw Hold.taskClosed }
            if try hasDirection(parent, after: row.evidence) { throw Hold.direction }
            if let root = try root(of: row.id), root != parent, try hasDirection(root, after: row.evidence) { throw Hold.direction }
            if thread == parent { goal = run }
        }
        // A message to a thread with an open request could be taken as the answer.
        if try hasRequest(thread) { throw Hold.request }
        if goal.status == "running" { return goal.id }
        // Wake a lead only if it finished its turn normally and has nothing queued.
        guard thread != row.id, goal.status == "completed", try !hasQueuedRun(thread) else { throw Hold.notReady }
        return nil
    }

    /// The lead's thread, "" for a top-level thread, or nil when the thread is archived, deleted or missing.
    private func parent(of thread: String) throws -> String? {
        try value("""
            SELECT CASE WHEN json_extract(payload_json,'$.lineage.relationshipToParent')='subagent'
              THEN json_extract(payload_json,'$.lineage.parentThreadId') END
            FROM orchestration_v2_projection_threads WHERE thread_id=? AND archived_at IS NULL AND deleted_at IS NULL
            """, thread)?[0]
    }

    /// The top lead, where the user gives direction to nested workers.
    private func root(of thread: String) throws -> String? {
        try value("""
            SELECT json_extract(payload_json,'$.lineage.rootThreadId') FROM orchestration_v2_projection_threads WHERE thread_id=?
            """, thread)?[0]
    }

    /// Ignores queued runs, except the one under inspection.
    private func latestRun(_ thread: String, or queued: String = "") throws -> (id: String, status: String)? {
        try value("""
            SELECT run_id,status FROM orchestration_v2_projection_runs
            WHERE thread_id=? AND (status<>'queued' OR run_id=?) ORDER BY ordinal DESC LIMIT 1
            """, thread, queued).map { ($0[0], $0[1]) }
    }

    private func hasQueuedRun(_ thread: String) throws -> Bool {
        try value("SELECT 1 FROM orchestration_v2_projection_runs WHERE thread_id=? AND status='queued' LIMIT 1", thread) != nil
    }

    private func stopped(_ thread: String, _ run: (id: String, status: String)) throws -> Bool {
        try ["interrupted", "cancelled", "rolled_back"].contains(run.status) || value("""
            SELECT 1 FROM orchestration_v2_projection_turn_items
            WHERE thread_id=? AND run_id=? AND type='run_interrupt_request' LIMIT 1
            """, thread, run.id) != nil
    }

    /// A run can be marked running before its provider starts, so the status alone proves nothing.
    private func hasStarted(_ run: String) throws -> Bool {
        try value("""
            SELECT 1 FROM orchestration_v2_projection_runs
            WHERE run_id=? AND json_extract(payload_json,'$.startedAt') IS NOT NULL
            """, run) != nil
    }

    private func hasOpenCommand(_ run: String) throws -> Bool {
        try value("""
            SELECT 1 FROM orchestration_v2_projection_turn_items
            WHERE run_id=? AND type='command_execution' AND status IN ('pending','running','waiting') LIMIT 1
            """, run) != nil
    }

    private func hasRequest(_ thread: String) throws -> Bool {
        try value("""
            SELECT 1 FROM orchestration_v2_projection_runtime_requests WHERE thread_id=?1 AND status='pending'
            UNION ALL SELECT 1 FROM orchestration_v2_projection_turn_items
            WHERE thread_id=?1 AND status IN ('pending','running','waiting')
              AND type IN ('approval_request','user_input_request','secret_request','link_request') LIMIT 1
            """, thread) != nil
    }

    private func hasActivity(_ run: String, after time: Int) throws -> Bool {
        try value("""
            SELECT 1 FROM orchestration_v2_projection_turn_items WHERE run_id=? AND updated_at>?
              AND type IN ('command_execution','assistant_message','reasoning','file_change','file_search','web_search',
                'dynamic_tool','tool_call','subagent','todo_list','approval_request','user_input_request') LIMIT 1
            """, run, stamp(time)) != nil
    }

    /// A new message from the user or another agent. Lookout's own messages and T3's notices do not count.
    /// Lookout sends through MCP, and T3 can record that login as the user.
    private func hasDirection(_ thread: String, after time: Int) throws -> Bool {
        try value("""
            SELECT 1 FROM orchestration_v2_projection_messages WHERE thread_id=? AND role='user' AND created_at>?
              AND (json_extract(payload_json,'$.createdBy')='user' AND json_extract(payload_json,'$.creationSource') IS NOT 'mcp'
                OR (json_extract(payload_json,'$.creationSource')='mcp'
                AND substr(coalesce(json_extract(payload_json,'$.text'),''),1,9)<>'[Lookout]')) LIMIT 1
            """, thread, stamp(time)) != nil
    }

    private func hasActiveWorker(_ thread: String) throws -> Bool {
        try value("""
            SELECT 1 FROM orchestration_v2_projection_subagents
            WHERE thread_id=? AND status IN ('pending','running','waiting') LIMIT 1
            """, thread) != nil
    }

    /// T3 can mark a task completed while its worker still has an open command. That task stays open until the lead
    /// has the result.
    private func isOpenTask(_ lead: String, child: String, _ rule: Rule) throws -> Bool {
        guard let task = try value("""
            SELECT status,completion_delivery_state FROM orchestration_v2_projection_subagents
            WHERE thread_id=? AND child_thread_id=? ORDER BY coalesce(started_at,updated_at) DESC LIMIT 1
            """, lead, child) else { return false }
        return ["pending", "running", "waiting"].contains(task[0])
            || rule.checks.contains(.openCommand) && task[0] == "completed" && !["acknowledged", "disposed"].contains(task[1])
    }

    private func stamp(_ time: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(time)).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// Keep automatic continuations under the same request. A steer amends the request.
    func taskStart(_ row: Row) throws -> (id: String, at: String)? {
        try value("""
            SELECT r.run_id,json_extract(r.payload_json,'$.startedAt') FROM orchestration_v2_projection_runs r
            WHERE r.thread_id=? AND r.ordinal<=(SELECT ordinal FROM orchestration_v2_projection_runs WHERE run_id=? AND status='running')
              AND r.status NOT IN ('rolled_back','cancelled') AND EXISTS (
                SELECT 1 FROM orchestration_v2_projection_turn_items i WHERE i.run_id=r.run_id AND i.type='user_message'
                  AND json_extract(i.payload_json,'$.createdBy')='user' AND json_extract(i.payload_json,'$.creationSource') IS NOT 'mcp'
                  AND json_extract(i.payload_json,'$.inputIntent') IN ('turn_start','queued_turn'))
            ORDER BY r.ordinal DESC LIMIT 1
            """, row.id, row.run).flatMap { $0[1].isEmpty ? nil : ($0[0], $0[1]) }
    }

    /// Count the first recorded fix after each review. Several reviews can share that edit.
    /// Read each checkout once, preferring the lead's checkpoint over a later worker baseline.
    func scope(_ lead: String, task: (id: String, at: String), deadline: Date) throws -> String? {
        guard let data = try value("""
            WITH RECURSIVE team(id) AS (
              SELECT ?1 UNION SELECT s.child_thread_id FROM team t JOIN orchestration_v2_projection_subagents s
                ON s.thread_id=t.id WHERE (s.started_at>=?2 OR s.completed_at>=?2 OR s.status IN ('running','waiting','pending'))
                AND s.child_thread_id IS NOT NULL
            ), edits AS MATERIALIZED (
              SELECT i.updated_at AS at FROM team t CROSS JOIN orchestration_v2_projection_turn_items i
              WHERE i.thread_id=t.id AND i.type='file_change' AND i.status='completed' AND i.updated_at>=?2
            ), reviews AS (
              SELECT s.completed_at AS at FROM team t JOIN orchestration_v2_projection_subagents s ON s.thread_id=t.id
              WHERE s.started_at>=?2 AND s.status='completed' AND json_extract(s.payload_json,'$.prompt') LIKE 'Act as the review sub-agent for this task.%'
            ), checkpoints AS (
              -- A queued request can predate the previous turn's final checkpoint.
              SELECT c.thread_id,c.captured_at,CASE WHEN c.status='ready' THEN json_extract(c.payload_json,'$.ref') END AS ref,
                     row_number() OVER (PARTITION BY c.thread_id ORDER BY c.ordinal_within_scope DESC) AS n
              FROM team JOIN orchestration_v2_projection_checkpoints c ON c.thread_id=team.id
              WHERE c.ordinal_within_scope=0 OR CASE WHEN team.id=?1
                THEN c.app_run_ordinal<(SELECT ordinal FROM orchestration_v2_projection_runs WHERE run_id=?3)
                ELSE c.captured_at<=?2 END
            ), work AS (
              SELECT json_extract(t.payload_json,'$.projectId') AS project, nullif(json_extract(t.payload_json,'$.worktreePath'),'') AS folder,c.ref
              FROM checkpoints c JOIN orchestration_v2_projection_threads t USING(thread_id)
              WHERE c.n=1 ORDER BY c.thread_id<>?1,c.captured_at,c.thread_id
            )
            SELECT (SELECT count(DISTINCT (SELECT min(e.at) FROM edits e WHERE e.at>r.at)) FROM reviews r),
                   json_group_array(json_object('project',project,'folder',folder,'ref',ref)) FROM work
            """, lead, task.at, task.id) else { return nil }
        struct Checkout: Decodable { let project, folder, ref: String? }
        let rounds = Int(data[0]) ?? 0
        var seen = Set<String>(), files: [String: Int] = [:]
        for checkout in try JSONDecoder().decode([Checkout].self, from: Data(data[1].utf8)) {
            let project = checkout.project ?? ""
            var path = checkout.folder
            if path == nil {
                path = try? value("SELECT workspace_root FROM projection_projects WHERE project_id=?", project)?[0]
            }
            guard let folder = path, seen.insert(folder).inserted, let ref = checkout.ref,
                  let changes = scopeDiff(folder: folder, ref: ref, limit: deadline.timeIntervalSinceNow) else { continue }
            // A worker's patch may also have landed in the lead's checkout.
            for (name, lines) in changes {
                let key = project + "/" + name
                files[key] = max(files[key] ?? 0, lines)
            }
        }
        let lines = files.values.reduce(0, +)
        var exceeded: [String] = []
        if files.count > 15 { exceeded.append("\(files.count) files (limit 15)") }
        if lines > 500 { exceeded.append("\(lines) lines added and removed (limit 500)") }
        if rounds > 4 { exceeded.append("\(rounds) review–fix rounds (limit 4)") }
        return exceeded.isEmpty ? nil : exceeded.joined(separator: ", ")
    }
}

// MARK: - Messages

func message(_ rule: Rule, to target: String, _ rows: [(row: Row, earlier: Incident?)], now: Int) -> String {
    var lines = ["[Lookout]", rule.what]
    if rule.code == "limits" { return lines.joined(separator: "\n") + "\nNext: " + rule.next }
    for (row, earlier) in rows {
        var line = "- \(row.id == target ? "This run" : "Worker \(shortID(row.id))"): \(facts(row, now: now))."
        if let earlier, earlier.stage == .worker, row.id != target {
            line += earlier.reached
                ? " Lookout messaged this worker \(duration(now - earlier.sent)) ago and sees no new step since."
                : " Lookout could not confirm that its message reached this worker."
        }
        lines.append(line)
    }
    lines.append("Next: \(rule.next)")
    lines.append("This is an automated check. Do not stop, retry or approve anything because of this message alone.")
    return lines.joined(separator: "\n")
}

private func facts(_ row: Row, now: Int) -> String {
    let open = "\(row.pending) open command\(row.pending == 1 ? "" : "s")"
    switch row.code {
    case "waiting_input": return "request open for \(duration(row.approvalAge))"
    case "permissions": return "\(row.approvals) permission requests in the last 10 minutes"
    case "reconcile": return "run ended, no open commands, last activity \(duration(row.quiet)) ago"
    case "handoff": return "result reported, \(open)"
    case "duplicate": return "the same command is open in a related run"
    case "repeat": return "the same command ran at least 3 times in a row"
    case "quota", "not_started": return "no visible activity for \(duration(row.quiet))"
    case "check_command", "slow", "quiet":
        var parts = ["no visible activity for \(duration(row.quiet))"]
        if row.pending > 0 { parts.append(open) }
        if row.pending > 0, row.elapsed > 0 { parts.append("running for \(duration(row.elapsed))") }
        if row.pending > 0, row.baseline > 0 { parts.append("similar runs take about \(duration(row.baseline))") }
        if row.cpu == "active" { parts.append("the process is using CPU") }
        if row.cpu == "idle" { parts.append("the process is using no CPU") }
        return parts.joined(separator: ", ")
    default: return "based on recent activity, assessed \(duration(now - row.checked)) ago"
    }
}

func duration(_ seconds: Int) -> String {
    let s = max(0, seconds)
    return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m \(s % 60)s" : "\(s / 3600)h \(s % 3600 / 60)m"
}

/// The start of the thread's own UUID, which the lead also sees in its task ID.
func shortID(_ id: String) -> String {
    if let uuid = UUID(uuidString: String(id.suffix(36))) { return String(uuid.uuidString.prefix(8)).lowercased() }
    let safe = id.unicodeScalars.filter { $0.isASCII && $0.properties.isAlphabetic || ("0"..."9").contains($0) }
    return safe.isEmpty ? "unknown" : String(String.UnicodeScalarView(safe.suffix(8)))
}

// MARK: - Delivery

struct Steering {
    let folder: URL
    let database: String
    let now: () -> Int
    /// Thread, run, message and request ID. Returns the outcome.
    let send: (String, String?, String, String) async -> String

    private var latestFile: URL { folder.appending(path: "latest.json") }
    private var stateFile: URL { folder.appending(path: "steering.json") }

    private struct Group {
        let rule: Rule, target: String
        /// A lead can share a signal with its workers. It gets one message about all of them.
        var rows: [(index: Int, stage: Stage)]
    }

    func deliver() async throws {
        let lock = open(folder.appending(path: "steering.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }

        let original = try Data(contentsOf: latestFile)
        guard var report = try JSONSerialization.jsonObject(with: original) as? [[String: Any]] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let rows = report.map(Row.init)
        guard rows.allSatisfy({ $0.map(isFresh) ?? true }) else { return }

        // Without its history, Lookout could repeat a message. A damaged file therefore stops delivery.
        var state = FileManager.default.fileExists(atPath: stateFile.path)
            ? try JSONDecoder().decode(State.self, from: Data(contentsOf: stateFile)) : State()
        let start = now()
        if state.last > 0, abs(start - state.last) > Limit.gap { state.resumed = start }
        state.last = start
        state.incidents = state.incidents.filter { start - $0.value.seen <= Limit.keep }

        var held: [Int: Hold] = [:]
        var groups: [Group] = []
        for rule in rules {
            for (index, row) in rows.enumerated() {
                guard let row, row.code == rule.code else { continue }
                let key = key(row, rule)
                track(row, step(row, rule), key, start, &state)
                do {
                    guard let (stage, target) = try plan(row, rule, state.incidents[key], start, resumed: state.resumed) else { continue }
                    if rule.checks.contains(.silence), pausedTogether(row, rows) { throw Hold.sharedPause }
                    if let group = groups.firstIndex(where: { $0.rule.code == rule.code && $0.target == target }) {
                        groups[group].rows.append((index, stage))
                    } else {
                        groups.append(Group(rule: rule, target: target, rows: [(index, stage)]))
                    }
                } catch let reason as Hold { held[index] = reason }
            }
        }
        let t3 = try? T3(path: database)
        // A task-wide reminder is independent of the run's current diagnosis. It never
        // replaces a cached judgment or becomes a worker message.
        if let t3 {
            let deadline = Date(timeIntervalSinceNow: 5)
            for (index, row) in rows.enumerated() {
                guard let row, row.parent.isEmpty, let task = try? t3.taskStart(row) else { continue }
                let key = task.id + "|limits"
                if let prior = state.incidents[key] {
                    state.incidents[key]?.seen = start
                    guard prior.notSent, prior.attempts < Limit.attempts, start - prior.sent >= Limit.cooldown else { continue }
                }
                guard let counts = try? t3.scope(row.id, task: task, deadline: deadline) else { continue }
                let rule = Rule(code: "limits", family: key, leadFirst: true,
                    what: "Scope check across this task and its workers: \(counts).",
                    next: "Verify the counts. Explain why the work grew, what remains and whether there is a simpler option. Ask the user for approval and wait for their answer before expanding scope. Do not interrupt workers.")
                var scopeHeld: [Int: Hold] = [:]
                await deliver(Group(rule: rule, target: row.id, rows: [(index, .solo)]), rows, t3, &state, &scopeHeld)
            }
        }
        try save(state)
        for group in groups {
            await deliver(group, rows, t3, &state, &held)
            for (index, stage) in group.rows where stage == .worker && held[index] == .ended && group.rule.checks.contains(.openCommand) {
                guard let lead = rows[index]?.parent else { continue }
                await deliver(Group(rule: group.rule, target: lead, rows: [(index, .lead)]), rows, t3, &state, &held)
            }
        }
        try annotate(&report, rows, state, held, original)
    }

    private func deliver(_ group: Group, _ rows: [Row?], _ t3: T3?, _ state: inout State, _ held: inout [Int: Hold]) async {
        let time = now()
        var ready: [(index: Int, stage: Stage, row: Row)] = []
        var run: String?
        do {
            // A prior status reminder shouldn't postpone the one request for scope approval.
            guard group.rule.code == "limits" || !state.incidents.values.contains(where: { $0.target == group.target && time - $0.sent < Limit.cooldown }) else {
                throw Hold.cooldown
            }
            guard state.incidents.count + group.rows.count <= Limit.incidents else { throw Hold.full }
            guard let t3 else { throw Hold.unreadable }
            try t3.snapshot {
                for (index, stage) in group.rows {
                    guard let row = rows[index] else { continue }
                    do {
                        guard isFresh(row) else { throw Hold.stale }
                        run = try t3.target(group.target, for: row, group.rule)
                        ready.append((index, stage, row))
                    } catch let reason as Hold { held[index] = reason }
                }
            }
        } catch {
            for (index, _) in group.rows { held[index] = error as? Hold ?? .unreadable }
            return
        }
        guard !ready.isEmpty else { return }

        let request = "lookout-\(UUID().uuidString.lowercased())"
        let text = message(group.rule, to: group.target, ready.map { ($0.row, state.incidents[key($0.row, group.rule)]) }, now: time)
        for (_, stage, row) in ready {
            let key = key(row, group.rule)
            let earlier = state.incidents[key].flatMap { $0.stage == stage ? $0.attempts : nil } ?? 0
            state.incidents[key] = Incident(
                stage: stage, target: group.target, outcome: "reserved", sent: time, since: time, seen: time,
                event: step(row, group.rule), revision: row.revision, attempts: earlier + 1, request: request)
        }
        // No record, no message.
        do { try save(state) } catch {
            for (index, _, _) in ready { held[index] = .unreadable }
            return
        }
        let answer = await send(group.target, run, text, request)
        let outcome = ["steered", "notified", "unavailable", "refused"].contains(answer) ? answer : "uncertain"
        for (_, _, row) in ready { state.incidents[key(row, group.rule)]?.outcome = outcome }
        // If this write fails, the reservation stays on disk and counts as uncertain.
        try? save(state)
    }

    private func isFresh(_ row: Row) -> Bool { (0...Limit.scanAge).contains(now() - row.observed) }

    private func key(_ row: Row, _ rule: Rule) -> String {
        rule.code == "limits" ? rule.family : "\(row.run)|\(rule.family)"
    }

    /// The run's latest step. The scanner stamps an open command with the time of its last output. That output is
    /// progress for a run that seemed silent, but not for one that should stop or change what it is doing.
    private func step(_ row: Row, _ rule: Rule) -> String {
        rule.family == "scope" || rule.code == "investigate" ? row.event.replacing(#/^(command_execution:\d+:active)@.*$/#) { $0.output.1 } : row.event
    }

    /// Notes progress on a known issue, and forgets it once the same signal can only mean a new one.
    private func track(_ row: Row, _ step: String, _ key: String, _ time: Int, _ state: inout State) {
        guard var incident = state.incidents[key] else { return }
        let returned = incident.event != step && time - incident.seen >= Limit.cleared
        if time - incident.sent >= Limit.rearm, returned || incident.revision != row.revision {
            state.incidents[key] = nil
            return
        }
        if incident.event != step {
            incident.event = step
            incident.since = time
        }
        incident.seen = time
        state.incidents[key] = incident
    }

    /// The next message for this signal, or nil when it has had its message.
    private func plan(_ row: Row, _ rule: Rule, _ incident: Incident?, _ time: Int, resumed: Int) throws -> (Stage, String)? {
        if row.code == "waiting_input", row.approvalAge < Limit.request { throw Hold.early }
        if row.code == "permissions", row.approvals < Limit.approvals { throw Hold.early }
        // A busy process is working. Only a run far beyond its usual time is worth a look.
        if row.code == "check_command" || row.code == "quiet", row.cpu == "active" { throw Hold.busy }
        if row.parent.isEmpty, !rule.solo { throw Hold.needsUser }
        // Time asleep is no evidence about a worker.
        if !rule.leadFirst || rule.checks.contains(.silence), time - resumed < Limit.settle { throw Hold.resumed }
        let first: (Stage, String) = row.parent.isEmpty ? (.solo, row.id) : rule.leadFirst ? (.lead, row.parent) : (.worker, row.id)
        guard let incident else { return first }
        if incident.stage == .worker, !row.event.isEmpty, time - incident.since >= Limit.cooldown { return (.lead, row.parent) }
        // Only a send that certainly failed is tried again.
        if incident.notSent, incident.attempts < Limit.attempts, time - incident.sent >= Limit.cooldown {
            return (incident.stage, incident.target)
        }
        return nil
    }

    /// Sleep, a lost connection or a provider outage quiets several runs at the same moment.
    private func pausedTogether(_ row: Row, _ rows: [Row?]) -> Bool {
        row.quiet < Limit.sharedPause && rows.compactMap { $0 }.filter {
            $0.quiet >= Limit.cleared && abs(($0.observed - $0.quiet) - (row.observed - row.quiet)) <= Limit.together
        }.count >= 3
    }

    private func save(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
    }

    /// Adds the delivery status to the report, unless a new scan replaced it.
    private func annotate(_ report: inout [[String: Any]], _ rows: [Row?], _ state: State, _ held: [Int: Hold], _ original: Data) throws {
        var changed = false
        for (index, row) in rows.enumerated() {
            guard let row, let advice = report[index]["advice"] as? String else { continue }
            var delivery = "", label = ""
            if let rule = rules.first(where: { $0.code == row.code }) {
                if let incident = state.incidents[key(row, rule)] {
                    delivery = incident.outcome == "reserved" ? "uncertain" : incident.outcome
                    label = switch delivery {
                    case "steered": incident.stage == .worker ? "worker steered" : "lead steered"
                    case "notified": "idle lead notified"
                    case "uncertain": "not confirmed"
                    default: delivery
                    }
                } else if let reason = held[index] {
                    delivery = "held"
                    label = "held, \(reason.rawValue)"
                }
            }
            // A cached report can still carry the previous status.
            var text = advice.replacing(#/ \[Delivery: [A-Za-z0-9, ]+\]$/#, with: "")
            if !label.isEmpty { text += " [Delivery: \(label)]" }
            if text != advice || delivery != report[index]["delivery"] as? String ?? "" { changed = true }
            report[index]["advice"] = text
            report[index]["delivery"] = delivery
        }
        guard changed, try Data(contentsOf: latestFile) == original else { return }
        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .withoutEscapingSlashes])
            .write(to: latestFile, options: .atomic)
    }
}

#if !STEERING_TESTS
@main
struct LookoutSteer {
    static func main() async {
        umask(0o077)
        do {
            switch Array(CommandLine.arguments.dropFirst()) {
            case ["login"]:
                try await SteeringTransport.login()
                print("Login saved.")
            case ["deliver"]:
                guard let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                try await Steering(
                    folder: URL(filePath: home).appending(path: ".local/state/t3-worker-monitor"),
                    database: home + "/.t3/userdata/statev2.sqlite",
                    now: { Int(Date().timeIntervalSince1970) },
                    send: SteeringTransport.send
                ).deliver()
            default:
                FileHandle.standardError.write(Data("Usage: lookout-steer login | deliver\n".utf8))
                exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data("lookout-steer: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
#endif
