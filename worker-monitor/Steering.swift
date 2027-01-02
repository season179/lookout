import CryptoKit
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
    case openQuestion
    /// The run has ended with no command or worker left, yet its lead still counts the task as open.
    case endedRun
    /// The worker has no queued run or open request, and T3's list of its background tasks agrees with the signal.
    case background
    /// T3 has recorded no start for the run.
    case unstarted
    /// A lead's own turn ended normally, and nothing has happened in it for the whole quiet time. Nothing else is due
    /// to wake the lead. Only this check lets Lookout start a turn in the thread that the signal is about.
    case idleLead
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
    /// Read from T3 during the sweep, so only direction that came after the scan can make it obsolete.
    var live = false
    let what: String
    let next: String
}

/// Most urgent first. A thread gets one message per cooldown, so the order decides which one.
let rules: [Rule] = [
    Rule(code: "waiting_input", family: "waiting_input", leadFirst: true, solo: false, checks: [.openQuestion],
         what: "A worker is waiting for an answer.",
         next: "Check whether the worker can continue in a way that is already authorized, and tell it so. If only the user can decide, tell the user exactly what is needed. Do not answer for the user."),
    Rule(code: "handoff", family: "handoff", leadFirst: true, solo: false, checks: [.openCommand],
         what: "A worker result is ready to read, but some of its commands are still open.",
         next: "Read the result now. Then check whether an open command could still change it. Do not repeat checks that already passed."),
    Rule(code: "reconcile", family: "reconcile", leadFirst: true, solo: false, checks: [.silence, .endedRun],
         what: "A worker's run has ended, but its assignment is still open.",
         next: "Read the worker's last result, and check for work or children that it left pending, before you consider a replacement. A failed run can still hold a usable result. Then close the assignment or continue it."),
    Rule(code: "background_missing", family: "background", leadFirst: true, solo: false, checks: [.silence, .endedRun, .background],
         what: "A worker ended its turn to wait for background work. T3 no longer lists that work, but the assignment is still open.",
         next: "Check the work's log, process or result. If it finished or stopped and the worker has not continued, wake the worker with what you found. Do not restart the work or interrupt the worker without that evidence."),
    Rule(code: "background_slow", family: "background", leadFirst: true, solo: false, checks: [.silence, .endedRun, .background],
         what: "A worker ended its turn at least an hour ago to wait for background work. This can be a normal wait.",
         next: "Check the work's log, process or result. If it is still making progress, let it continue. Wake the worker only if the work finished or is stuck. Do not restart the work or interrupt the worker because of the time alone."),
    // The family of a wait after a turn: one message for each run, whatever happens later.
    Rule(code: "lead_command", family: "background", checks: [.openCommand, .idleLead],
         what: "Your last turn ended with a command still open, and it has shown nothing new since. This can be a normal wait.",
         next: "Check the command's log, process or result. If it is still making progress, leave it alone and say what you are waiting for. Do not start a second copy. Change course only if what you find shows that it finished or is stuck."),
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
    Rule(code: "repeated_overbuild", family: "scope", leadFirst: true,
         what: "Several recent steps in a row may be more than the request needs.",
         next: "Decide which remaining step could materially change the outcome. If one could, justify it and continue. Otherwise wrap up, or drop the optional work. Keep required checks, fixes for real bugs and safety work."),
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

/// A worker cannot continue until someone deals with its approval. The lead hears at once, and then every `cooldown`
/// until the approval clears or a send is not confirmed. It is separate from `rules`, because a worker can have another diagnosis at the same time.
let approvalRule = Rule(code: "approval", family: "approval", leadFirst: true, solo: false, live: true,
    what: "A worker has stopped at an approval request.",
    next: "Handle this now. Use the access and evidence that you already have to get the result without this approval. If the worker cannot continue, replace it safely and account for the work that it already did. Then check that the approval has cleared. Do not ask the user to judge a command, and do not approve it on the user's behalf. If something really blocks the work, tell the user in plain words what it is and what you need.")

/// A worker on a linked machine that shows no new progress. Like the one above, it is read during the sweep, so a run that
/// T3 withdrew from the queue does not hide the lead. The scan never sees such a worker, and no report row has this code.
let stallRule = Rule(code: "remote_stall", family: "stall", leadFirst: true, solo: false, live: true,
    what: "Lookout sees no new progress from a worker on a linked machine. This can be a normal wait, and output can be buffered.",
    next: "Check the log, process or result on that machine. If the work is still making progress, leave it alone and say what you are waiting for. If it finished or is stuck, tell the worker what you found. Do not start a second copy, and do not stop the work because of the time alone.")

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
    case monitor = "monitor running"
    case otherWork = "other work pending"
    case unclear = "T3 record unclear"
    case usual = "within usual time"
    case told = "already reported"
    case denied = "access denied"
}

/// All times are in seconds.
enum Limit {
    static let scanAge = 45
    static let request = 60
    static let approvals = 3
    /// Before an empty list of background tasks counts as missing work.
    static let backgroundGrace = 120
    /// Between messages to one thread, before a failed send is tried again, and before a lead hears about its worker.
    static let cooldown = 120
    /// Before the same issue in the same run can count as new.
    static let rearm = 600
    /// A signal must be absent this long to count as cleared.
    static let cleared = 60
    /// Scans run every 15 seconds. A longer gap means sleep or a stopped monitor.
    static let gap = 90
    static let settle = 180
    /// Before an idle lead hears about its own open command. The Mac must be awake for all of it.
    static let leadQuiet = 900
    /// Runs that went quiet this close together share one cause, until `sharedPause`.
    static let together = 10
    static let sharedPause = 600
    static let attempts = 3
    static let keep = 86400
    /// Workers on linked machines have as much room again, so neither kind can crowd out the other.
    static let incidents = 1000
    /// Earlier leads that a notification remembers. T3 rarely moves a worker even once.
    static let told = 8
    /// Workers on linked machines that one sweep asks about, and how many at the same time.
    static let remoteReads = 12
    static let remoteLanes = 3
    /// Without new progress, a worker on a linked machine first gets a diagnosis in the history, and later its lead a message.
    static let investigate = 120
    static let stalled = 300
    /// A command that passed before may take this many times as long.
    static let usual = 3
    /// The passes that Lookout remembers: for how many commands, how many for each, and how long.
    static let commands = 500
    static let passes = 5
    static let keepPasses = 30 * 86400
    /// Failures of one command in a row, with no other work between them, that count as a loop.
    static let failures = 3
    /// Workers that one sweep asks a second time, just before a message about them.
    static let confirmations = 3
    /// The wait after a second look. It doubles each time, up to the longest wait.
    static let lookAgain = 60
    static let longestWait = 300
    /// Commands that Lookout remembers for a worker while newer items hide them.
    static let hidden = 40
}

// MARK: - Report and saved state

struct Row {
    let id, run, parent, code, signal, event, revision, cpu: String
    let quiet, pending, observed, checked, approvals, elapsed, baseline: Int
    let streakStart: Int
    /// An idle lead that left a command open. It says nothing about the other runs.
    let leadWait: Bool
    /// The scan counts from the oldest open request of any kind. For a worker, delivery counts from its oldest question.
    var approvalAge: Int

    init?(_ json: [String: Any]) {
        func text(_ key: String) -> String { json[key] as? String ?? "" }
        func count(_ key: String) -> Int { max(0, (json[key] as? NSNumber)?.intValue ?? 0) }
        id = text("id"); run = text("run"); parent = text("parent"); code = text("code")
        signal = text("signal"); cpu = text("cpu")
        event = String(text("event").prefix(256)); revision = String(text("revision").prefix(256))
        quiet = count("quiet"); pending = count("pending")
        observed = count("observed"); checked = count("checked")
        streakStart = (json["streak"] as? [String: Any])?["first"] as? Int ?? 0
        approvalAge = count("approval_age"); approvals = count("approvals")
        elapsed = count("command_elapsed"); baseline = count("baseline")
        leadWait = count("lead_wait") > 0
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
    /// Sends since the last one that arrived.
    var attempts: Int
    var request: String
    /// The error code that T3 gave for an unconfirmed send. Absent when it gave none.
    var reason: String?
    /// For a linked approval: T3 has shown that nothing is open there. Absent as long as nobody knows.
    var cleared: Bool?
    /// What the person at this Mac was told about this approval. Absent until the lead may not know.
    var notice: Notice?

    var reached: Bool { outcome == "steered" || outcome == "notified" }
    /// T3 answered before it stored anything, or never got the message. `denied` is a login with less access than the lead.
    var notSent: Bool { ["unavailable", "refused", "denied"].contains(outcome) }
}

/// A notification on this Mac about an approval. The attempt is on disk before it is made.
struct Notice: Codable {
    /// Nil once the approval has cleared and the notification is withdrawn.
    var id: String?
    var tried: Int
    /// An approval is shown once for each lead, even if its notification is withdrawn.
    var shown = false
    /// The lead that it names. Absent in an older history, where that is the lead that the message was for.
    var lead: String?
    /// Earlier leads of the same worker that had their notification.
    var told: [String]?
}

/// A notification on this Mac. Unlike a message, it goes to a person, so it can name the lead's thread.
struct MacNotice: Codable, Equatable { let id, thread, text: String }

/// It never asks for a decision about the request: the lead still deals with that. `failed` means that nothing was sent.
func noticeText(workers: Int, linked: Bool, failed: Bool) -> String {
    let one = workers == 1, whose = one ? "its" : "their"
    return (one ? "A worker\(linked ? " on a linked machine" : "") has stopped at an approval request. " : "\(workers) workers have stopped at approval requests. ")
        + (failed ? "Lookout could not tell \(whose) lead. " : "Lookout could not confirm that \(whose) lead knows. ")
        + "Ask the lead in T3 Code to check on \(one ? "it" : "them")."
}

/// When Lookout last asked a linked machine about a worker, and last got a usable answer. An older answer means that
/// the worker's approvals are unknown now, not that they cleared.
struct RemoteCheck: Codable {
    var tried: Int
    var read: Int?
    /// Absent until the machine shows what the worker does, and in the history of an older version.
    var watch: RemoteWatch?
}

/// What is wrong with a worker on a linked machine, as far as its T3 can show.
enum Diagnosis: String, Codable {
    /// The run is active and has no open command.
    case silent
    case command
    /// The turn ended normally, to wait for a background command of the same run.
    case background
    case notStarted = "not_started"
    /// The run ended and nothing is pending, but the assignment is still open on this Mac.
    case unclosed, failed
    case repeated = "repeat"
}

/// How long a worker on a linked machine has shown no progress. Times are this Mac's unless noted. Every name is a hash.
struct RemoteWatch: Codable {
    /// The start of the quiet time that counts for `signal`, without a gap in the looks since.
    var since: Int
    /// The last change of any kind except talk, and the last talk. Talk is progress only while no command is open.
    var moved: Int
    var spoke: Int?
    var checked: Int
    var run = ""
    /// The run's phase, what explains its silence, and the background commands that it waits for.
    var state = ""
    /// The newest work. It stays the same when the turn ends or someone writes to the worker.
    var work = ""
    /// The newest step of any run that a look showed. It stays the same when the step gets a later time.
    var step: String?
    /// The position of the thread's last item. T3 numbers all items without gaps, so a page that starts later skipped some.
    var top = -1
    /// Items were skipped, and no deeper look has shown them yet.
    var skipped: Bool?
    /// Open commands that the last look could not show, because newer items hide them. They may have ended.
    var unseen: [String]?
    /// An item's time on the linked machine, in milliseconds, and when Lookout saw it. An item with a later time changed at
    /// most that much later. Of all items, this one gives the closest limit.
    var newest = 0
    var newestSeen = 0
    /// The command that failed again and again, until the worker does something else.
    var loop: String?
    /// The linked machine's own time of the newest work. Only good for a comparison with other workers.
    var last: Int?
    /// Set after `Limit.investigate`, for whoever reads the history.
    var signal: Diagnosis?
    /// Why the lead has no message about it now.
    var hold: String?
    /// What a message would be about: the open commands, or else the run.
    var subjects: [String] = []
    /// Open commands of any run.
    var commands: [String: RemoteCommand] = [:]
    /// The names of the background commands in T3's list, with their runs, also if nobody waits for them or no look shows them.
    var tasks: [String: String]?
    /// T3 can show one end twice, in the list and by the item, at different times. Only the first one counts. So these are the
    /// names that the list still has after the item ended, and the latest ones that the list dropped.
    var late: [String]?
    var dropped: [String]?
    /// The last second look, and how many there were, until something changes.
    var second: SecondLook?
}

struct SecondLook: Codable {
    var time: Int
    var count: Int
    /// Why the lead got no message after the last one.
    var hold: String?
}

struct RemoteCommand: Codable {
    /// When it was surely open already.
    var seen: Int
    /// The last look before it started. If Lookout did not see it start, it is the same as `seen`, so its duration can be longer.
    var from: Int
    var run: String
    /// The same command in the same project on the same machine. Absent when T3 cut the command short.
    var name: String?
    /// The provider's ID, which a background task can have as well.
    var call: String?
    /// The linked machine's time of its last output, and the position of its item. Absent for a command that only T3's list
    /// of background tasks names.
    var updated: Int?
    var position: Int?
    /// It is further back than the second look reaches, so nobody knows whether it is still open.
    var lost: Bool?
    /// Its name in T3's list of background tasks, if that had it. Once the list does not, it has ended when no look shows its item.
    var task: String?
    /// When Lookout saw that nobody waits for it any more. Until then, the end of its item was not its end.
    var freed: Int?
    /// Lookout knows only its name in the list, and a look saw its ended item while the worker still waited.
    var finished: Bool?
}

/// How long a command took when it passed, newest last.
struct Passes: Codable {
    var times: [Int]
    var seen: Int
}

struct State: Codable {
    var last = 0
    var resumed = 0
    /// When this history began. Lookout cannot know about a pause before that. Absent in the history of an older version.
    var since: Int?
    /// The last try to withdraw notifications on this Mac, or 0 before the first one. Nil when none has to go.
    var withdrawing: Int?
    var incidents: [String: Incident] = [:]
    /// Absent in the history of a version that did not watch linked machines.
    var remote: [String: RemoteCheck]?
    var passes: [String: Passes]?
}

/// A worker on a linked machine. T3 on this Mac keeps only its lead's open assignments, and no thread for it.
struct RemoteWorker: Hashable {
    let lead, environment, thread: String
    /// The assignment that names the worker in a message. Its lead has the same ID.
    let task: String
    /// The runs that the open assignments started. Empty when T3 did not record one of them.
    let runs: [String]
    /// The runs that T3 did record, also when another assignment has none yet, such as a follow-up that still waits.
    let known: [String]
    /// False when nobody can hear about the worker, because its lead is archived or deleted, or when T3's record of its
    /// run is damaged. Lookout then does not ask about it, but still remembers which alerts it had.
    let watched: Bool
}

/// What a linked machine shows about a worker. It holds text from that machine, so only hashes of it may be saved.
struct RemoteActivity: Equatable {
    enum Phase: Equatable { case unstarted, active, completed, failed }
    enum Kind: Equatable {
        case command, work
        /// Messages, thoughts and looks at other work. While a command is open, they are no progress.
        case talk
        /// A message to the worker.
        case direction
    }
    struct Item: Equatable {
        let id, run: String
        /// Its place in the thread. A new item is the last one, except for a late one of an earlier run.
        let position: Int
        let kind: Kind
        /// T3's status.
        let status: String
        /// In milliseconds, by that machine's clock.
        let updated: Int
        /// The exact command, or nil when T3 cut it short.
        var command: String?

        var isOpen: Bool { ["pending", "running", "waiting"].contains(status) }
    }
    /// A background command that T3 lists. `run` is nil when T3 does not say which run started it.
    struct Task: Equatable { let id: String, run: String?, awaited: Bool }

    /// Empty when T3 does not name the project.
    var project = ""
    /// The worker's current run, its latest ended one, or the oldest queued one if nothing else is left to do.
    let run: String
    let phase: Phase
    /// Why silence proves nothing now: the worker waits for someone else, or someone stopped it.
    var waits: Hold?
    /// In T3's order.
    var items: [Item] = []
    /// Whether `items` reaches back to the start of the thread.
    var complete = true
    /// The places of the first and the last item that T3 sent, also if `items` leaves them out.
    var first = 0
    var last = -1
    var tasks: [Task] = []
}

/// One answer about a worker on a linked machine. Each part is nil when it is not known.
struct RemoteReading { var approvals: [String: Int]?, activity: RemoteActivity? }

/// The completed run that a new turn must directly follow.
struct Follow: Equatable {
    let run: String
    /// The message is about a worker, so an open assignment does not hold it back.
    var workers = false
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
        guard parent == row.parent, let own = try latestRun(row.id, or: row.run, for: rule), own.id == row.run else { throw Hold.newerRun }
        if try stopped(row.id, own) { throw Hold.interrupted }
        let active = ["queued", "preparing", "starting", "running", "waiting"].contains(own.status)
        if rule.checks.contains(.endedRun) {
            if try active || hasOpenCommand(row.run) { throw Hold.resolved }
            if try hasActiveWorker(row.id) { throw Hold.delegates }
        } else if rule.checks.contains(.idleLead) {
            guard parent.isEmpty, thread == row.id, own.status == "completed" else { throw Hold.resolved }
            if try isPutAway(row.id, at: row.observed) { throw Hold.closed }
            if try hasActiveWorker(row.id) { throw Hold.delegates }
            if try backgroundTasks(row.id, row.run, at: row.observed)?.needsUser == true { throw Hold.needsUser }
            // The quiet time is read again here, because a slow scan can miss output or the end of a command.
            if try hasActivity(row.run, after: row.observed - Limit.leadQuiet + 1, orRequests: true) { throw Hold.activity }
        } else if !active, thread == row.id || !rule.checks.contains(.openCommand) {
            // An ended run cannot be steered, but its lead can still act on a command that it left open.
            throw Hold.ended
        }
        if rule.checks.contains(.background) {
            if try hasQueuedRun(row.id) { throw Hold.newerRun }
            if try hasRequest(row.id) { throw Hold.request }
            let tasks = try backgroundTasks(row.id, row.run, at: row.observed)
            if tasks?.needsUser == true { throw Hold.needsUser }
            if rule.code == "background_missing" {
                guard let tasks else { throw Hold.unreadable }
                if tasks.count > 0 { throw Hold.resolved }
                guard tasks.settled else { throw Hold.early }
            } else if tasks?.count == 0 { throw Hold.resolved }
        }
        if rule.checks.contains(.unstarted), try hasStarted(row.run) { throw Hold.resolved }
        if rule.checks.contains(.openCommand), try !hasOpenCommand(row.run) { throw Hold.resolved }
        if rule.checks.contains(.openQuestion), try questionStart(row) == nil { throw Hold.resolved }
        if rule.checks.contains(.silence), try hasActivity(row.run, after: row.observed - 5) { throw Hold.activity }
        if rule.code == "quiet", try hasActiveWorker(row.id) { throw Hold.delegates }
        let evidence = rule.live ? row.observed - 5 : row.evidence
        if try hasDirection(row.id, after: evidence) { throw Hold.direction }

        var goal = own
        if !parent.isEmpty {
            let run = try leadRun(parent, root: root(of: row.id), for: rule, after: evidence) { try isOpenTask(parent, child: row.id, rule) }
            if thread == parent { goal = run }
        }
        return try reachable(thread, goal, canWake: thread != row.id || rule.checks.contains(.idleLead))
    }

    /// The lead's run to steer for a worker on a linked machine, or nil to wake the lead. Its assignments must be the
    /// same as when the machine was asked.
    func target(of worker: RemoteWorker, after evidence: Int) throws -> String? {
        let run = try leadRun(worker.lead, root: root(of: worker.lead), for: approvalRule, after: evidence) { try remoteWorkers().contains(worker) }
        return try reachable(worker.lead, run, canWake: true)
    }

    /// The same for a worker that shows no progress, with the lead's latest run. Nobody waits for an answer here, so a
    /// lead that the user put away, or that waits for the user, is left alone. `evidence` is the time of the first look.
    func stallTarget(of worker: RemoteWorker, after evidence: Int, at time: Int) throws -> (run: String?, latest: String) {
        let run = try leadRun(worker.lead, root: root(of: worker.lead), for: stallRule, after: evidence) { try remoteWorkers().contains(worker) }
        if try isPutAway(worker.lead, at: time) { throw Hold.closed }
        if try backgroundTasks(worker.lead, run.id, at: time)?.needsUser == true { throw Hold.needsUser }
        return (try reachable(worker.lead, run, canWake: true), run.id)
    }

    /// The lead's latest run. A cancelled assignment or a new user instruction vetoes even a worker-only nudge.
    private func leadRun(_ lead: String, root: String?, for rule: Rule, after evidence: Int, owns: () throws -> Bool) throws -> (id: String, status: String) {
        guard try parent(of: lead) != nil, let run = try latestRun(lead, for: rule) else { throw Hold.closed }
        if try stopped(lead, run) { throw Hold.interrupted }
        guard try owns() else { throw Hold.taskClosed }
        if try hasDirection(lead, after: evidence) { throw Hold.direction }
        if let root, root != lead, try hasDirection(root, after: evidence) { throw Hold.direction }
        return run
    }

    private func reachable(_ thread: String, _ run: (id: String, status: String), canWake: Bool) throws -> String? {
        // A message to a thread with an open request could be taken as the answer.
        if try hasRequest(thread) { throw Hold.request }
        if run.status == "running" { return run.id }
        // Wake a lead only if it finished its turn normally and has nothing queued.
        guard canWake, run.status == "completed", try !hasQueuedRun(thread) else { throw Hold.notReady }
        return nil
    }

    /// The workers with an open assignment on a linked machine. A follow-up to a worker is one more assignment.
    /// A damaged run ID says nothing about its assignment, so that row does not count. One that is absent is normal.
    func remoteWorkers() throws -> [RemoteWorker] {
        let found = try value("""
            SELECT json_group_array(json_array(thread_id,json_extract(payload_json,'$.remoteChild.environmentId'),
              json_extract(payload_json,'$.remoteChild.threadId'),subagent_id,
              CASE WHEN json_type(payload_json,'$.remoteChild.runId')='text' THEN json_extract(payload_json,'$.remoteChild.runId') END,
              status,coalesce(started_at,updated_at),
              CASE coalesce(json_type(payload_json,'$.remoteChild.runId'),'null') WHEN 'null' THEN 'usable'
                WHEN 'text' THEN CASE WHEN json_extract(payload_json,'$.remoteChild.runId')<>'' THEN 'usable' END END,
              (SELECT 'open' FROM orchestration_v2_projection_threads t
                WHERE t.thread_id=s.thread_id AND t.archived_at IS NULL AND t.deleted_at IS NULL)))
            FROM orchestration_v2_projection_subagents s
            WHERE origin='app_owned' AND child_thread_id IS NULL AND status IN ('pending','running','waiting')
              AND CASE WHEN json_valid(payload_json) THEN json_type(payload_json,'$.result')='null'
                AND json_type(payload_json,'$.remoteChild.environmentId')='text' AND json_type(payload_json,'$.remoteChild.threadId')='text' END
            """)?[0] ?? "[]"
        guard let tasks = try? JSONDecoder().decode([[String?]].self, from: Data(found.utf8)) else { throw Hold.unreadable }
        return Dictionary(grouping: tasks) { $0[0...2].map { $0 ?? "" } }.map { worker, all in
            let tasks = all.filter { $0[7] != nil }
            // A queued follow-up is pending until its run starts, so an assignment that started names the worker first.
                .sorted { ($0[5] == "pending" ? 0 : 1, $0[6] ?? "", $0[3] ?? "") < ($1[5] == "pending" ? 0 : 1, $1[6] ?? "", $1[3] ?? "") }
            let runs = tasks.compactMap { $0[4] }
            return RemoteWorker(lead: worker[0], environment: worker[1], thread: worker[2], task: tasks.last?[3] ?? "",
                                runs: runs.count == tasks.count ? runs : [], known: runs, watched: !tasks.isEmpty && all[0][8] != nil)
        }
    }

    /// T3 can give a running worker to another lead, or to none.
    func isLead(_ thread: String, of worker: String) throws -> Bool { try parent(of: worker) == thread }

    /// The lead's thread, "" for a top-level thread, or nil when the thread is archived, deleted or missing.
    private func parent(of thread: String) throws -> String? {
        try value("""
            SELECT CASE WHEN json_extract(payload_json,'$.lineage.relationshipToParent')='subagent'
              THEN json_extract(payload_json,'$.lineage.parentThreadId') END
            FROM orchestration_v2_projection_threads WHERE thread_id=? AND archived_at IS NULL AND deleted_at IS NULL
            """, thread)?[0]
    }

    /// The user settled the thread, or snoozed it until later.
    private func isPutAway(_ thread: String, at time: Int) throws -> Bool {
        try value("""
            SELECT 1 FROM orchestration_v2_projection_threads WHERE thread_id=?
              AND (json_extract(payload_json,'$.settledOverride')='settled' OR json_extract(payload_json,'$.snoozedUntil')>?)
            """, thread, stamp(time)) != nil
    }

    /// The top lead, where the user gives direction to nested workers.
    private func root(of thread: String) throws -> String? {
        try value("""
            SELECT json_extract(payload_json,'$.lineage.rootThreadId') FROM orchestration_v2_projection_threads WHERE thread_id=?
            """, thread)?[0]
    }

    /// Ignores queued runs, except the one under inspection. For an alert that is read during the sweep, it also looks past
    /// a run that was cancelled in the queue while an earlier run went on, as T3 does for `latestRunId`. T3 cancels such a
    /// run itself, for example when a worker's question was answered before its lead could read it. A run that was
    /// cancelled after all earlier ones ended was the thread's last word, so it still counts as a stop.
    private func latestRun(_ thread: String, or queued: String = "", for rule: Rule) throws -> (id: String, status: String)? {
        try value("""
            SELECT run_id,status FROM orchestration_v2_projection_runs r
            WHERE thread_id=?1 AND (status<>'queued' OR run_id=?2)
              AND NOT CASE WHEN ?3='live' AND status='cancelled' THEN json_type(payload_json,'$.startedAt') IS 'null'
                AND json_extract(payload_json,'$.completedAt') IS NOT NULL
                AND EXISTS(SELECT 1 FROM orchestration_v2_projection_runs e
                  WHERE e.thread_id=r.thread_id AND e.ordinal<r.ordinal AND e.status<>'queued'
                    AND (json_extract(e.payload_json,'$.completedAt') IS NULL
                      OR julianday(json_extract(e.payload_json,'$.completedAt'))>=julianday(json_extract(r.payload_json,'$.completedAt')))) ELSE 0 END
            ORDER BY ordinal DESC LIMIT 1
            """, thread, queued, rule.live ? "live" : "").map { ($0[0], $0[1]) }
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

    /// The background tasks that T3 lists for exactly this run, or nil when T3 has no valid list for it.
    /// The list can be empty for a moment as a turn ends. It is settled once it is from after the turn and unchanged for a while.
    private func backgroundTasks(_ thread: String, _ run: String, at time: Int) throws -> (count: Int, needsUser: Bool, settled: Bool)? {
        try value("""
            SELECT json_array_length(p.payload_json,'$.pendingBackgroundTasks'),
                   EXISTS(SELECT 1 FROM json_each(p.payload_json,'$.pendingBackgroundTasks')
                     WHERE CASE WHEN type='object' THEN json_extract(value,'$.needsUserAction')=1 END),
                   p.updated_at<=?
            FROM orchestration_v2_projection_runs r JOIN orchestration_v2_projection_provider_threads p
              ON p.provider_thread_id=json_extract(r.payload_json,'$.providerThreadId') AND p.thread_id=r.thread_id AND p.last_run_ordinal=r.ordinal
            WHERE r.run_id=? AND r.thread_id=?
              AND CASE WHEN json_valid(p.payload_json) THEN json_type(p.payload_json,'$.pendingBackgroundTasks')='array'
                AND (p.updated_at>=r.completed_at OR json_array_length(p.payload_json,'$.pendingBackgroundTasks')>0) END
            """, stamp(time - Limit.backgroundGrace), run, thread).flatMap { found in
                Int(found[0]).map { ($0, found[1] == "1", found[2] == "1") }
            }
    }

    private func hasRequest(_ thread: String) throws -> Bool {
        try value("""
            SELECT 1 FROM orchestration_v2_projection_runtime_requests WHERE thread_id=?1 AND status='pending'
            UNION ALL SELECT 1 FROM orchestration_v2_projection_turn_items
            WHERE thread_id=?1 AND status IN ('pending','running','waiting')
              AND type IN ('approval_request','user_input_request','secret_request','link_request') LIMIT 1
            """, thread) != nil
    }

    /// The run's open approvals, as request ID and start time. T3 must show each one as open in both of its records.
    func approvals(_ row: Row) throws -> [String: Int] {
        let found = try value("""
            SELECT json_group_object(r.runtime_request_id,unixepoch(r.created_at)) FROM orchestration_v2_projection_runtime_requests r
            WHERE r.thread_id=? AND r.status='pending' AND EXISTS(SELECT 1 FROM orchestration_v2_projection_turn_items i
              WHERE i.thread_id=r.thread_id AND i.run_id=? AND i.type='approval_request' AND i.status IN ('pending','running','waiting')
                AND json_extract(i.payload_json,'$.requestId')=r.runtime_request_id)
            """, row.id, row.run)?[0] ?? "{}"
        guard let approvals = try? JSONDecoder().decode([String: Int].self, from: Data(found.utf8)) else { throw Hold.unreadable }
        return approvals
    }

    /// An unconfirmed alert is remembered for as long as its approval is open.
    func isPending(_ request: String) throws -> Bool {
        try value("SELECT 1 FROM orchestration_v2_projection_runtime_requests WHERE runtime_request_id=? AND status='pending'", request) != nil
    }

    /// For the person at this Mac only. A message to an agent never has it.
    func title(of thread: String) throws -> String {
        let title = try value("SELECT json_extract(payload_json,'$.title') FROM orchestration_v2_projection_threads WHERE thread_id=?", thread)?[0] ?? ""
        let line = title.split { $0.isWhitespace || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }.joined(separator: " ")
        return line.count > 80 ? line.prefix(79) + "…" : line
    }

    /// When the run's oldest open question started, or nil without one. An item that outlived its request does not count.
    func questionStart(_ row: Row) throws -> Int? {
        guard let found = try value("""
            SELECT min(unixepoch(coalesce(json_extract(i.payload_json,'$.startedAt'),i.updated_at))) FROM orchestration_v2_projection_turn_items i
            WHERE i.thread_id=? AND i.run_id=? AND i.type='user_input_request' AND i.status IN ('pending','running','waiting')
              AND NOT EXISTS(SELECT 1 FROM orchestration_v2_projection_runtime_requests r
                WHERE r.runtime_request_id=json_extract(i.payload_json,'$.requestId') AND r.status<>'pending')
            HAVING count(*)>0
            """, row.id, row.run) else { return nil }
        // An open question without a readable time is not the same as no question.
        guard let start = Int(found[0]) else { throw Hold.unreadable }
        return start
    }

    /// With `orRequests`, a secret or link request counts too. The scan reads those only for an idle lead.
    private func hasActivity(_ run: String, after time: Int, orRequests: Bool = false) throws -> Bool {
        try value("""
            SELECT 1 FROM orchestration_v2_projection_turn_items WHERE run_id=? AND updated_at>?
              AND (type IN ('command_execution','assistant_message','reasoning','file_change','file_search','web_search',
                'dynamic_tool','tool_call','subagent','todo_list','approval_request','user_input_request')
                OR ?='requests' AND type IN ('secret_request','link_request')) LIMIT 1
            """, run, stamp(time), orRequests ? "requests" : "") != nil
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
}

// MARK: - Messages

private let caution = "This is an automated check. Do not stop, retry or approve anything because of this message alone."

func message(_ rule: Rule, to target: String, _ rows: [(row: Row, earlier: Incident?)], now: Int) -> String {
    var lines = ["[Lookout]", rule.what]
    for (row, earlier) in rows {
        var line = "- \(row.id == target ? "This run" : "Worker \(shortID(row.id))"): \(facts(row, now: now))."
        if let earlier, earlier.stage == .worker, row.id != target {
            line += earlier.reached
                ? " Lookout messaged this worker \(duration(now - earlier.sent)) ago and \(rule.leadFirst ? "still sees this pattern" : "sees no new step since")."
                : " Lookout could not confirm that its message reached this worker."
        }
        lines.append(line)
    }
    lines.append("Next: \(rule.next)")
    lines.append(caution)
    return lines.joined(separator: "\n")
}

func approvalMessage(_ workers: [(id: String, linked: Bool, starts: [Int], told: Int?)], now: Int) -> String {
    var lines = ["[Lookout]", approvalRule.what]
    for (id, linked, starts, told) in workers {
        let count = starts.count == 1 ? "1 approval" : "\(starts.count) approvals"
        var line = "- Worker \(shortID(id))\(linked ? " on a linked machine" : ""): \(count) open for \(duration(now - (starts.min() ?? now)))."
        if let told { line += " Lookout reported this \(duration(now - told)) ago." }
        lines.append(line)
    }
    lines.append("Next: \(approvalRule.next)")
    lines.append(caution)
    return lines.joined(separator: "\n")
}

func stallMessage(_ workers: [(id: String, diagnosis: Diagnosis, quiet: Int, commands: Int, usual: Int?)]) -> String {
    var lines = ["[Lookout]", stallRule.what]
    for (id, diagnosis, quiet, commands, usual) in workers {
        let time = duration(quiet), open = commands == 1 ? "a command" : "\(commands) commands"
        let fact = switch diagnosis {
        case .silent: "run active, no new step seen for \(time)"
        case .command: "\(open) open, no new output or step seen for \(time)"
        case .background: "turn ended to wait for \(open) in the background, no change seen for \(time)"
        case .notStarted: "task accepted, no start seen for \(time)"
        case .unclosed: "run ended with nothing pending, but its assignment is still open after \(time)"
        case .failed: "run failed with nothing pending, but its assignment is still open after \(time)"
        case .repeated: "the same command failed at least \(Limit.failures) times in a row, nothing else new for \(time)"
        }
        lines.append("- Worker \(shortID(id)) on a linked machine: \(fact)\(usual.map { ", earlier passes took about \(duration($0))" } ?? "").")
    }
    lines.append("Next: \(stallRule.next)")
    lines.append(caution)
    return lines.joined(separator: "\n")
}

private func facts(_ row: Row, now: Int) -> String {
    let open = "\(row.pending) open command\(row.pending == 1 ? "" : "s")"
    switch row.code {
    case "waiting_input": return "request open for \(duration(row.approvalAge))"
    case "permissions": return "\(row.approvals) permission requests in the last 10 minutes"
    case "reconcile": return "run ended, no open commands, last activity \(duration(row.quiet)) ago"
    case "background_missing": return "turn ended, no background task listed, last activity \(duration(row.quiet)) ago"
    case "background_slow": return "turn ended, waiting for background work, last activity \(duration(row.quiet)) ago"
    case "handoff": return "result reported, \(open)"
    case "duplicate": return "the same command is open in a related run"
    case "repeat": return "the same command ran at least 3 times in a row"
    case "quota", "not_started": return "no visible activity for \(duration(row.quiet))"
    case "check_command", "slow", "quiet", "lead_command":
        var parts = ["no visible activity for \(duration(row.quiet))"]
        if row.code == "lead_command" { parts.insert("turn ended", at: 0) }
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
    /// Thread, run to steer, completed run that a new turn must directly follow, message and request ID. Returns the outcome.
    let send: (String, String?, Follow?, String, String) async -> String
    /// What a worker's linked machine shows: its open approvals, as item ID and start time, and its activity. The flag asks
    /// for the activity only, but from further back. Nil when the machine cannot be read.
    let look: (RemoteWorker, Bool) async -> RemoteReading?
    /// The most that linked machines can delay the messages to their own leads. Other approvals do not wait for them.
    var remoteTime = Duration.seconds(6)
    /// The most that the second look before a message about progress can take. A sweep without such a message has none.
    var confirmTime = Duration.seconds(5)

    private var latestFile: URL { folder.appending(path: "latest.json") }
    private var stateFile: URL { folder.appending(path: "steering.json") }

    /// Shows these notifications on this Mac and keeps those with the given IDs. Withdraws every other one about an approval.
    /// Returns false when it is not certain that all of them are on screen.
    var notify: ([MacNotice], [String]) async -> Bool = { _, _ in false }

    private struct Group {
        let rule: Rule, target: String
        /// A lead can share a signal with its workers. It gets one message about all of them.
        var rows: [(index: Int, stage: Stage)]
    }

    /// What a worker's approvals add to its delivery status: the open request IDs, and why one has no message now.
    private struct Approvals {
        var open: [String] = []
        var hold: Hold?
    }

    /// One worker's approvals that are due now, as history key and start time. A worker on this Mac has a report row.
    private struct Due {
        let index: Int?
        let worker, event, revision: String
        var starts: [String: Int]
    }

    /// One approval and one lead: open with a lead that can take a message, open with one that cannot, or no longer this
    /// lead's concern. Anything that T3 and the worker's machine do not prove now is unknown.
    private enum Standing { case ready, blocked, gone, unknown }

    /// What a linked machine said about a worker.
    private struct RemoteAnswer { let worker: RemoteWorker, reading: RemoteReading? }

    func deliver() async throws {
        let lock = open(folder.appending(path: "steering.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }

        let original = try Data(contentsOf: latestFile)
        guard var report = try JSONSerialization.jsonObject(with: original) as? [[String: Any]] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var rows = report.map(Row.init)
        guard rows.allSatisfy({ $0.map(isFresh) ?? true }) else { return }

        // Without its history, Lookout could repeat a message. A damaged file therefore stops delivery.
        var state = FileManager.default.fileExists(atPath: stateFile.path)
            ? try JSONDecoder().decode(State.self, from: Data(contentsOf: stateFile)) : State()
        let start = now()
        if state.last == 0 { state.since = start }
        if state.last > 0, abs(start - state.last) > Limit.gap { state.resumed = start }
        // Nobody could see a linked approval while this Mac slept, so that time does not age its record.
        if state.last > 0, start - state.last > Limit.gap {
            for (key, incident) in state.incidents where isRemote(key) && mayBeOpen(incident) {
                state.incidents[key]?.seen = min(start, incident.seen + start - state.last)
            }
        }
        state.last = start
        // This Mac's clock went back. Every wait after a message about a stall then begins again, and takes no longer than usual.
        for (key, incident) in state.incidents where isStall(key) && incident.sent > start { state.incidents[key]?.sent = start }

        var held: [Int: Hold] = [:]
        let t3 = try? T3(path: database)
        let remote = try? t3?.remoteWorkers(), threads = remote.map { Set($0.map(remoteKey)) }
        let applies = { (key: String, incident: Incident) -> Bool in
            if start - incident.seen <= Limit.keep || incident.notice?.id != nil { return true }
            // A long sleep must not repeat a message that a run gets only once.
            if key.hasSuffix("|background"), rows.contains(where: { $0.map { key == "\($0.run)|background" } ?? false }) { return true }
            // A command can outlast any time limit, so the record of its message stays for as long as the assignment is open.
            if isStall(key) { return remote?.contains { key.hasPrefix(remoteKey($0)) } ?? true }
            guard isApproval(key) else { return false }
            // A long sleep must not erase the record of an unconfirmed send. For a linked machine, which may be offline
            // now, the record stays for as long as the worker has an open assignment, unless the approval has cleared.
            if isRemote(key) { return incident.cleared != true && threads?.contains(thread(of: key)) ?? true }
            return (try? t3?.isPending(String(key.dropLast("|approval".count)))) ?? true
        }
        state.incidents = state.incidents.filter(applies)
        if let threads { state.remote = state.remote?.filter { threads.contains($0.key) } }
        state.passes = state.passes?.filter { start - $0.value.seen <= Limit.keepPasses }
        let (approvals, woken, answers) = await deliverApprovals(rows, t3, remote?.filter(\.watched) ?? [], &state)
        retain(remote, answers, start, &state)
        await tellUser(rows, t3, answers, start, &state)
        // An old record can have waited only for its notification to go.
        state.incidents = state.incidents.filter(applies)
        // Approvals have their own messages. The general one is for a worker's question only, and counts from its start.
        var noQuestion: Set<Int> = []
        for (index, row) in rows.enumerated() {
            guard let t3, let row, row.code == "waiting_input", !row.parent.isEmpty else { continue }
            do {
                guard let question = try t3.questionStart(row) else { throw Hold.resolved }
                rows[index]?.approvalAge = min(row.approvalAge, max(0, start - question))
            } catch {
                held[index] = error as? Hold ?? .unreadable
                noQuestion.insert(index)
            }
        }
        var groups: [Group] = []
        for rule in rules {
            for (index, row) in rows.enumerated() {
                guard let row, row.code == rule.code, !noQuestion.contains(index) else { continue }
                let key = key(row, rule)
                track(row, step(row, rule), key, start, &state)
                do {
                    guard let (stage, target) = try plan(row, rule, state.incidents[key], start, resumed: state.resumed, since: state.since ?? 0) else { continue }
                    if rule.checks.contains(.silence), pausedTogether(row, rows) { throw Hold.sharedPause }
                    if let group = groups.firstIndex(where: { $0.rule.code == rule.code && $0.target == target }) {
                        groups[group].rows.append((index, stage))
                    } else {
                        groups.append(Group(rule: rule, target: target, rows: [(index, stage)]))
                    }
                } catch let reason as Hold { held[index] = reason }
            }
        }
        try save(state)
        for group in groups {
            await deliver(group, rows, t3, woken, &state, &held)
            for (index, stage) in group.rows where stage == .worker && held[index] == .ended && group.rule.checks.contains(.openCommand) {
                guard let lead = rows[index]?.parent else { continue }
                await deliver(Group(rule: group.rule, target: lead, rows: [(index, .lead)]), rows, t3, woken, &state, &held)
            }
        }
        // Last, because only these may ask a linked machine again. Nobody else's message waits for that.
        await deliverStalls(remote?.filter(\.watched) ?? [], t3, woken, start, &state)
        try annotate(&report, rows, state, held, approvals, original)
    }

    /// Lookout must not forget an unconfirmed message, or three failed ones, while the approval may still be open. Its machine
    /// can be offline for days, and then a short gap between two assignments would otherwise erase the record. So `seen` moves
    /// on until T3 shows that nothing is open there, and the record has a day left after that, or after the assignment.
    /// This decides only how long the record stays. Every message and notification needs proof from its own sweep.
    private func retain(_ remote: [RemoteWorker]?, _ answers: [RemoteWorker: Set<String>], _ start: Int, _ state: inout State) {
        let assigned = remote?.map { (thread: remoteKey($0), lead: $0.lead) }
        let known = answers.map { (thread: remoteKey($0.key), lead: $0.key.lead, open: $0.value) }
        for (key, incident) in state.incidents where isRemote(key) {
            let thread = thread(of: key), answers = known.filter { $0.thread == thread }, assigned = assigned?.filter { $0.thread == thread }
            let leads = [incident.target] + (incident.notice.map { [$0.lead ?? incident.target] + ($0.told ?? []) } ?? [])
            // An answer that has only other approvals proves less, because T3 can leave one out. Another lead's answer counts
            // once the leads that this record is about have no assignment there.
            let cleared = answers.contains { answer in
                answer.open.isEmpty && (leads.contains(answer.lead) || assigned?.contains { leads.contains($0.lead) } == false)
            }
            if answers.contains(where: { $0.open.contains(key) }) {
                state.incidents[key]?.cleared = nil
                state.incidents[key]?.seen = start
            } else if cleared {
                if incident.cleared != true { state.incidents[key]?.seen = start }
                state.incidents[key]?.cleared = true
            } else if mayBeOpen(incident), assigned?.isEmpty != true {
                state.incidents[key]?.seen = start
            }
        }
    }

    /// Nobody knows whether the approval has cleared, and its lead may not know about it.
    private func mayBeOpen(_ incident: Incident) -> Bool { !incident.reached && incident.cleared != true }

    /// Tells the person at this Mac about an open approval when the latest message about it failed or was not confirmed.
    /// T3's server takes no part in this. Nothing is sent to a thread again, and the request is left alone.
    /// Each approval is shown once for each lead, also across restarts. Its notification is withdrawn when the approval clears. That is
    /// tried until the app confirms it, even if the history has forgotten the approval by then.
    /// `answers` holds what linked machines said in this sweep: the open approvals of each worker that got an answer.
    private func tellUser(_ rows: [Row?], _ t3: T3?, _ answers: [RemoteWorker: Set<String>], _ start: Int, _ state: inout State) async {
        let time = now(), known = state.incidents.filter { isApproval($0.key) && (!$0.value.reached || $0.value.notice?.id != nil) }
        // For each lead, what is due: the history key and its worker.
        var due: [String: [(key: String, worker: String)]] = [:], titles: [String: String] = [:], next = state, cleared = false
        do {
            if let t3, !known.isEmpty { try t3.snapshot {
                // Read again, because an approval can clear while the message about it is sent.
                var open: [String: Row] = [:], complete = true
                for case let row? in rows where !row.parent.isEmpty {
                    guard let found = try? t3.approvals(row) else { complete = false; continue }
                    for id in found.keys { open[approvalKey(id)] = row }
                }
                // T3 can add a run or a follow-up to an assignment at any time. The machine, the thread and the lead stay the same.
                let current = try? t3.remoteWorkers()
                func worker(_ key: String, _ lead: String) -> RemoteWorker? { current?.first { $0.lead == lead && key.hasPrefix(remoteKey($0)) } }
                func standing(_ key: String, _ lead: String) -> Standing {
                    var isOpen = true
                    do {
                        if isRemote(key) {
                            guard current != nil else { return .unknown }
                            guard let worker = worker(key, lead) else { return .gone }
                            // An answer is about one lead and the runs that were known then, so it proves nothing about others.
                            isOpen = answers.contains { $0.key.lead == lead && $0.value.contains(key) }
                            // This comes before the state of the lead, because an approval can clear while its lead is blocked.
                            if !isOpen, answers[worker] != nil { return .gone }
                            _ = try t3.target(of: worker, after: start - 5)
                        } else {
                            guard let row = open[key] else { return complete ? .gone : .unknown }
                            guard try t3.isLead(lead, of: row.id) else { return .gone }
                            // The scan can be older than the last move. The next one names the lead that T3 shows now.
                            guard row.parent == lead else { return .unknown }
                            _ = try t3.target(lead, for: row, approvalRule)
                        }
                        return isOpen ? .ready : .unknown
                    } catch {
                        switch error as? Hold {
                        case .request, .notReady: return isOpen ? .blocked : .unknown
                        case .closed, .newerRun, .ended, .interrupted, .taskClosed, .resolved: return .gone
                        default: return .unknown
                        }
                    }
                }
                for (key, incident) in known {
                    // T3 can move a worker to another lead. For a linked worker, only an open approval in that lead's own answer
                    // proves it. For a worker here, T3's record of the thread does.
                    let others = isRemote(key) ? answers.filter { $0.value.contains(key) }.map(\.key.lead).sorted() : [open[key]?.parent].compactMap(\.self)
                    let owner = ([incident.target] + others).lazy.map { (lead: $0, standing: standing(key, $0)) }
                        .first { $0.standing == .ready || $0.standing == .blocked }
                    let named = incident.notice.map { $0.lead ?? incident.target }
                    if let named, incident.notice?.id != nil, owner.map({ $0.lead != named }) ?? (standing(key, named) == .gone) {
                        next.incidents[key]?.notice?.id = nil
                        if isRemote(key) { next.incidents[key]?.seen = start }
                        cleared = true
                    }
                    guard let owner, !incident.reached else { continue }
                    // A new lead that can take a message gets one first, within the limit for this approval.
                    if owner.lead != incident.target, owner.standing == .ready, incident.notSent, incident.attempts < Limit.attempts { continue }
                    if incident.notice?.told?.contains(owner.lead) == true || named == owner.lead && incident.notice?.shown == true { continue }
                    // One notification for each lead at a time, so that several approvals or a failed attempt cannot flood the screen.
                    let recent = state.incidents.contains { other, earlier in
                        isApproval(other) && earlier.notice.map { ($0.lead ?? earlier.target) == owner.lead && (0..<Limit.cooldown).contains(time - $0.tried) } ?? false
                    }
                    guard !recent else { continue }
                    due[owner.lead, default: []].append((key, open[key]?.id ?? worker(key, owner.lead).map(remoteKey) ?? key))
                    titles[owner.lead] = try? t3.title(of: owner.lead)
                }
            } }
        } catch { (due, next, cleared) = ([:], state, false) }

        var notices: [MacNotice] = [], told: [String] = []
        for (lead, found) in due.sorted(by: { $0.key < $1.key }) {
            let keys = found.map(\.key).sorted()
            // A repeated attempt keeps its ID, so macOS never shows the same one twice.
            let id = keys.compactMap { next.incidents[$0]?.notice?.id }.first ?? "approval-\(UUID().uuidString.lowercased())"
            for key in keys {
                guard let incident = next.incidents[key] else { continue }
                var notice = Notice(id: id, tried: time, lead: lead, told: incident.notice?.told)
                if let past = incident.notice, past.shown { notice.told = ((past.told ?? []) + [past.lead ?? incident.target]).suffix(Limit.told) }
                next.incidents[key]?.notice = notice
            }
            notices.append(MacNotice(id: id, thread: titles[lead] ?? "", text: noticeText(
                workers: Set(found.map(\.worker)).count, linked: keys.allSatisfy(isRemote), failed: keys.allSatisfy { next.incidents[$0]?.notSent == true })))
            told += keys
        }
        func shown(_ state: State) -> Set<String> { Set(state.incidents.values.compactMap(\.notice?.id)) }
        if !shown(next).isSuperset(of: shown(state)) { next.withdrawing = 0 }
        let calls = !notices.isEmpty || next.withdrawing.map { !(0..<Limit.cooldown).contains(time - $0) } ?? false
        if calls, next.withdrawing != nil { next.withdrawing = time }
        // Approvals can share a notification. One that cleared is recorded at once, because its machine can go offline next.
        guard calls || cleared else { return }
        // Without a record, every sweep would show it again, and a failed withdrawal would leave it on screen.
        do { try save(next) } catch { return }
        state = next
        guard calls, await notify(notices, shown(state).sorted()) else { return }
        state.withdrawing = nil
        for key in told { state.incidents[key]?.notice?.shown = true }
        try? save(state)
    }

    /// Sends each lead one message about all approvals that are due now. Each approval keeps its own clock and history.
    /// Ordinary messages neither delay these nor wait for them, or a long approval could silence every other signal.
    /// Also returns the idle leads that it tried to wake, because T3 may not show their new run yet, and the answers about
    /// linked workers, as history keys of their open approvals.
    /// Linked machines are asked meanwhile. Only a lead with a worker there waits for them, so that it gets one message.
    private func deliverApprovals(_ rows: [Row?], _ t3: T3?, _ remote: [RemoteWorker],
                                  _ state: inout State) async -> (found: [Int: Approvals], woken: Set<String>, answers: [RemoteWorker: Set<String>]) {
        var found: [Int: Approvals] = [:], woken: Set<String> = [], leads: [String] = [], known: [RemoteWorker: Set<String>] = [:]
        for case let row? in rows where !row.parent.isEmpty && !leads.contains(row.parent) { leads.append(row.parent) }
        var checks = state.remote ?? [:]
        let linked = Set(remote.map(\.lead)), past = checks, start = now()
        // The workers that waited longest go first, so a machine that does not answer cannot keep the others from their turn.
        let order = remote.map { (past[remoteKey($0)]?.tried ?? 0, remoteKey($0), $0) }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
        async let asked = ask(Array(order.prefix(Limit.remoteReads)), again: false, within: remoteTime)
        let sweeps = (remote.count + Limit.remoteReads - 1) / Limit.remoteReads
        var answers: [RemoteAnswer]?
        for lead in leads.filter({ !linked.contains($0) }) + linked.sorted() {
            if linked.contains(lead), answers == nil {
                answers = await asked
                for answer in answers ?? [] {
                    let key = remoteKey(answer.worker)
                    var watch = checks[key]?.watch
                    if let seen = answer.reading?.activity {
                        watch = observe(seen, of: answer.worker, watch, at: start, gap: max(Limit.gap, 45 * sweeps), resumed: state.resumed, deep: false, &state.passes)
                    } else {
                        watch?.hold = Hold.unreadable.rawValue
                    }
                    checks[key] = RemoteCheck(tried: start, read: answer.reading?.approvals == nil ? checks[key]?.read : start, watch: watch)
                }
                for answer in answers ?? [] {
                    known[answer.worker] = answer.reading?.approvals.map { Set($0.keys.map { approvalKey($0, of: answer.worker) }) }
                }
                state.remote = checks
            }
            let time = now(), workers = rows.indices.filter { rows[$0]?.parent == lead }
            var run: String?
            var room = room(in: state, .local), remoteRoom = self.room(in: state, .remote)
            var ready: [Due] = []
            do {
                guard let t3 else { throw Hold.unreadable }
                try t3.snapshot {
                    for index in workers {
                        guard let row = rows[index] else { continue }
                        do {
                            let open = try t3.approvals(row)
                            guard !open.isEmpty else { continue }
                            found[index] = Approvals(open: Array(open.keys))
                            var due = open.filter { isDue(state.incidents[approvalKey($0.key)], time) }
                            guard !due.isEmpty else { continue }
                            guard isFresh(row) else { throw Hold.stale }
                            run = try t3.target(lead, for: row, approvalRule)
                            // A full history has no room for a new approval, but a known one can still repeat.
                            for id in due.keys where state.incidents[approvalKey(id)] == nil {
                                if room > 0 { room -= 1 } else { due[id] = nil; found[index]?.hold = .full }
                            }
                            guard !due.isEmpty else { continue }
                            let starts = Dictionary(uniqueKeysWithValues: due.map { (approvalKey($0.key), $0.value) })
                            ready.append(Due(index: index, worker: row.id, event: row.event, revision: row.revision, starts: starts))
                        } catch let reason as Hold { found[index, default: Approvals()].hold = reason }
                    }
                    for answer in answers ?? [] where answer.worker.lead == lead {
                        let open = (answer.reading?.approvals ?? [:]).map { (approvalKey($0.key, of: answer.worker), $0.value) }
                        var due = Dictionary(uniqueKeysWithValues: open).filter { isDue(state.incidents[$0.key], time) }
                        guard !due.isEmpty, (0...Limit.scanAge).contains(now() - start) else { continue }
                        do { run = try t3.target(of: answer.worker, after: start - 5) } catch { continue }
                        for key in due.keys where state.incidents[key] == nil {
                            if remoteRoom > 0 { remoteRoom -= 1 } else { due[key] = nil }
                        }
                        guard !due.isEmpty else { continue }
                        ready.append(Due(index: nil, worker: answer.worker.task, event: "", revision: "", starts: due))
                    }
                }
            } catch {
                for index in workers { found[index, default: Approvals()].hold = .unreadable }
                continue
            }
            guard !ready.isEmpty else { continue }
            let text = approvalMessage(ready.map { due in
                let told = due.starts.keys.compactMap { state.incidents[$0] }.filter(\.reached).map(\.sent).max()
                return (due.worker, due.index == nil, Array(due.starts.values), told)
            }, now: time)
            let issues = ready.flatMap { due in
                due.starts.keys.map { (key: $0, stage: Stage.lead, event: due.event, revision: due.revision) }
            }
            if await transmit(text, to: lead, run: run, issues, time, &state) {
                if run == nil { woken.insert(lead) }
            } else {
                for case let index? in ready.map(\.index) { found[index]?.hold = .unreadable }
            }
        }
        return (found, woken, known)
    }

    /// Asks linked machines about these workers, in this order and within `limit`. A worker that got no turn has no answer.
    private func ask(_ workers: [RemoteWorker], again: Bool, within limit: Duration) async -> [RemoteAnswer] {
        guard !workers.isEmpty else { return [] }
        let look = look
        return await withTaskGroup(of: RemoteAnswer?.self) { group in
            var waiting = workers.makeIterator(), pending: [RemoteWorker] = [], answers: [RemoteAnswer] = []
            func askNext() {
                guard let worker = waiting.next() else { return }
                pending.append(worker)
                group.addTask { RemoteAnswer(worker: worker, reading: await look(worker, again)) }
            }
            group.addTask { try? await Task.sleep(for: limit); return nil }
            for _ in 0..<Limit.remoteLanes { askNext() }
            while !pending.isEmpty, let answer = await group.next() {
                guard let answer else { break }
                pending.removeAll { $0 == answer.worker }
                answers.append(answer)
                askNext()
            }
            group.cancelAll()
            return answers + pending.map { RemoteAnswer(worker: $0, reading: nil) }
        }
    }

    // MARK: Workers on linked machines that show no progress

    /// Compares what a machine shows with what it showed before. Only a change restarts the quiet time: a new item, another
    /// state of an item or of the run, or items that no look showed. A `deep` look finds older items as well. They explain
    /// the silence better, but they count from their own time.
    private func observe(_ seen: RemoteActivity, of worker: RemoteWorker, _ earlier: RemoteWatch?, at time: Int, gap: Int, resumed: Int, deep: Bool,
                         _ passes: inout [String: Passes]?) -> RemoteWatch {
        let run = digest([seen.run]), known = earlier.flatMap { $0.run == run ? $0 : nil }, past = earlier?.commands ?? [:]
        // Nobody knows what happened while this Mac slept or the other one did not answer, so the time starts again.
        let steady = earlier.map { (0...gap).contains(time - $0.checked) && resumed <= $0.checked } ?? false
        // The same if more items came than one page shows, or if some were removed.
        let skipped = earlier.map { seen.first > $0.top + 1 || seen.last < $0.top } ?? false
        let own = seen.items.filter { $0.run == seen.run }
        var watch = RemoteWatch(since: time, moved: time, checked: time, run: run)
        watch.top = seen.last
        if !deep, skipped || earlier?.skipped == true { watch.skipped = true }
        if steady, let earlier { (watch.newest, watch.newestSeen) = (earlier.newest, earlier.newestSeen) } else { watch.newestSeen = time }
        if let newest = seen.items.map(\.updated).max(), !steady || time * 1000 - newest < watch.newestSeen * 1000 - watch.newest {
            (watch.newest, watch.newestSeen) = (newest, time)
        }
        /// When an item got its time, at the latest, if that machine's clock was not set back.
        func estimate(_ item: RemoteActivity.Item) -> Int {
            min(time, watch.newestSeen + Int((Double(item.updated - watch.newest) / 1000).rounded(.up)))
        }
        /// Whether the item is another one than at the last look. This needs no clock.
        func isNew(_ item: RemoteActivity.Item) -> Bool {
            if item.position > earlier?.top ?? -1 { return true }
            guard item.kind == .command, let before = past[digest([item.id])]?.updated else { return false }
            return before != item.updated || !item.isOpen
        }
        func changed(_ item: RemoteActivity.Item) -> Int { steady && !isNew(item) ? estimate(item) : time }
        /// The name of a background command, the same for its item and for T3's list.
        func name(_ id: String, of run: String) -> String { digest(["task", run, call(id) ?? id]) }
        /// Whether the end of this command counted when the list dropped it.
        func isOld(_ item: RemoteActivity.Item) -> Bool {
            item.kind == .command && !item.isOpen && earlier?.dropped?.contains(name(item.id, of: digest([item.run]))) == true
        }

        var open: Set<String> = []
        for item in seen.items where item.kind == .command {
            let id = digest([item.id]), old = past[id]
            let name = seen.project.isEmpty ? old?.name : item.command.map { digest([worker.environment, seen.project, $0]) } ?? old?.name
            if item.isOpen {
                // An older item that was out of sight was open at the last change already.
                let since = item.position > earlier?.top ?? -1 ? time : known?.moved ?? time
                watch.commands[id] = RemoteCommand(
                    seen: steady ? old?.seen ?? since : time, from: steady ? old?.from ?? (since == time ? earlier?.checked : nil) ?? since : time,
                    run: digest([item.run]), name: name, call: call(item.id).map { digest([$0]) }, updated: item.updated, position: item.position, task: old?.task)
                if item.run == seen.run, seen.phase == .active { open.insert(id) }
            } else if item.status == "completed", steady, let old, let name {
                remember((deep ? estimate(item) : time) - old.from, name, time, &passes)
            }
        }
        let shown = Set(seen.items.filter { $0.kind == .command }.map { digest([$0.id]) })
        func restarted(_ command: RemoteCommand) -> RemoteCommand {
            var command = command
            if !steady { (command.seen, command.from, command.freed) = (time, time, command.freed.map { _ in time }) }
            return command
        }
        let items = Dictionary(grouping: seen.items.filter { $0.kind == .command }) { name($0.id, of: digest([$0.run])) }
        var awaited: [String] = [], tasks: [String: String] = [:], late: Set<String> = [], unknown: Set<String> = [], ends: [String: Int] = [:]
        for task in seen.tasks {
            // The task can be a command that has an item too. Only one of the same run with the same ID will do.
            let call = call(task.id).map { digest([$0]) }, owner = task.run.map { digest([$0]) } ?? ""
            let same = Set((watch.commands.filter { $0.value.updated != nil } + past.map { $0 }).filter { call != nil && $0.value.call == call && $0.value.run == owner }.map(\.key))
            let key = name(task.id, of: owner), id = same.count == 1 ? same.first! : key
            if watch.commands[id] == nil {
                let old = past[id], ended = id == key ? items[key]?.allSatisfy { !$0.isOpen } ?? (old?.finished == true) : shown.contains(id) || old?.position == nil
                // Without a wait, the end of its item is its end, however long the list still has it.
                if !task.awaited, ended || earlier?.late?.contains(key) == true {
                    late.insert(key)
                    // If Lookout knew only its name in the list, the item tells when, but not before the end of a wait.
                    if old == nil { unknown.insert(key) } else if id == key { ends[key] = old?.freed ?? time }
                    continue
                }
                tasks[key] = owner
                // The list only keeps a command open that Lookout knows already.
                guard task.awaited || old != nil else { continue }
                // Without a wait, the item can have ended where only a second look finds it.
                if !task.awaited, !deep { watch.unseen = (watch.unseen ?? []) + [id] }
                var command = restarted(old ?? RemoteCommand(seen: time, from: time, run: owner))
                if ended { (command.updated, command.position) = (nil, nil) } // Its item ended, so only the task is open now.
                if ended, id == key { command.finished = true }
                command.freed = task.awaited ? nil : command.freed ?? time
                watch.commands[id] = command
            } else if past[id] == nil, let old = past[key].map(restarted), let found = watch.commands[id] {
                // Until now, Lookout knew only its name in the list.
                watch.commands[id]?.seen = min(old.seen, found.seen)
                watch.commands[id]?.from = min(old.from, found.from)
            }
            tasks[key] = owner
            watch.commands[id]?.lost = nil
            watch.commands[id]?.task = key
            guard task.run == seen.run else { continue }
            if task.awaited { awaited.append(digest([task.id])) }
            if task.awaited || seen.phase == .active { open.insert(id) }
        }
        if !tasks.isEmpty { watch.tasks = tasks }
        if !late.isEmpty { watch.late = late.sorted() }
        // Newer items can hide an open command. It counts as open until a deeper look, which finds it, or finds its end, or does
        // not reach it either.
        let hidden = past.filter { id, command in
            watch.commands[id] == nil && !shown.contains(id) && command.task.map { tasks[$0] != nil } ?? true && command.position.map { $0 < seen.first } ?? false
        }
        for (id, command) in hidden.sorted(by: { ($0.value.position ?? 0, $0.key) > ($1.value.position ?? 0, $1.key) }).prefix(Limit.hidden) {
            watch.commands[id] = restarted(command)
            if deep { watch.commands[id]?.lost = true }
            guard watch.commands[id]?.lost != true else { continue }
            watch.unseen = (watch.unseen ?? []) + [id]
            if command.run == run, seen.phase == .active { open.insert(id) }
        }
        /// Whether a command that Lookout knew by this name in T3's list is still open. Its item can have another key.
        func isOpen(task key: String) -> Bool { watch.commands.values.contains { $0.task == key } }
        // The background commands that ended. The list can drop one while the page still shows it as open. It then ends later.
        let listed = past.values.reduce(into: earlier?.tasks ?? [:]) { all, command in if let task = command.task { all[task] = command.run } }
        let over = listed.filter { tasks[$0.key] == nil && !isOpen(task: $0.key) && !unknown.contains($0.key) }
        let dropped = ((earlier?.dropped ?? []) + over.keys.sorted()).filter { name in
            tasks[name] == nil && !late.contains(name) && !(items[name] ?? []).contains(where: \.isOpen)
        }
        if !dropped.isEmpty { watch.dropped = dropped.suffix(Limit.hidden) }

        func isStep(_ item: RemoteActivity.Item) -> Bool { item.kind == .command || item.kind == .work }
        func isTry(_ item: RemoteActivity.Item, of loop: String?) -> Bool {
            loop != nil && item.command.map { digest([$0]) } == loop && (item.status == "failed" || item.isOpen)
        }
        let news = own.filter { item in known.map { isNew(item) || changed(item) > $0.moved && !isOld(item) } ?? true }
        // The same command that fails again and again is no progress, and neither is what the worker says in between.
        let steps = own.filter(isStep), last = steps.last?.command.map { digest([$0]) }
        let failures = steps.reversed().prefix { isTry($0, of: last) }.count { $0.status == "failed" }
        watch.loop = failures >= Limit.failures ? last : skipped ? nil
            : known?.loop.flatMap { loop in news.filter(isStep).allSatisfy { isTry($0, of: loop) } ? loop : nil }
        let quietTalk = !open.isEmpty || watch.loop != nil
        let work = news.filter { item in
            switch item.kind {
            case .command, .work: known?.loop == nil || known?.loop != watch.loop || !isTry(item, of: watch.loop)
            case .talk: !quietTalk
            case .direction: false
            }
        }

        watch.state = digest(["\(seen.phase)", seen.waits?.rawValue ?? ""] + awaited.sorted())
        let latest = work.max { ($0.updated, $0.position) < ($1.updated, $1.position) }
        let ended = over.filter { $0.value == run }.keys.sorted()
        watch.work = latest.map { digest([seen.run, $0.id, $0.status, String($0.updated)]) }
            ?? (skipped ? digest([seen.run, "skipped", String(seen.last)]) : ended.isEmpty ? known?.work ?? run : digest([seen.run, "ended"] + ended))
        watch.last = latest?.updated ?? known?.last
        watch.step = seen.items.last(where: isStep).map { digest([$0.id]) } ?? earlier?.step
        if let known, steady {
            if !skipped, watch.state == known.state {
                let steps = (work.filter(isStep) + news.filter { $0.kind == .direction }).map(changed)
                watch.moved = (steps + ended.map { ends[$0] ?? time }).reduce(known.moved, max)
            }
            // A run without a step can wait for a command of an earlier run. Then that one's output or end is progress too, from
            // when this Mac sees it. For one that Lookout finds only now, the linked machine's own time tells how recent that
            // is. It says nothing about a command of this run.
            if !quietTalk, seen.phase == .active {
                let found = seen.items.filter { $0.kind == .command && $0.run != seen.run && past[digest([$0.id])] == nil && !isOld($0) }.map(changed)
                let moved = past.contains { id, old in old.run != run && watch.commands[id].map { $0.updated != old.updated } ?? !(isOpen(task: id) || ends[id] != nil) }
                watch.moved = moved ? time : (found + over.filter { $0.value != run }.keys.map { ends[$0] ?? time }).reduce(watch.moved, max)
            }
            watch.spoke = (news.filter { $0.kind == .talk }.map(changed) + [known.spoke].compactMap { $0 }).max()
        }
        watch.since = quietTalk ? watch.moved : max(watch.moved, watch.spoke ?? 0)
        if steady, watch.moved == known?.moved { watch.second = known?.second }

        let signal: Diagnosis
        do {
            if let waits = seen.waits { throw waits }
            switch seen.phase {
            case .unstarted: signal = .notStarted
            case .active: signal = watch.loop != nil ? .repeated : open.isEmpty ? .silent : .command
            case .completed where seen.tasks.isEmpty: signal = .unclosed
            case .failed where seen.tasks.isEmpty: signal = .failed
            case .completed:
                // Which run a wait belongs to must be certain. A command that nobody waits for explains nothing.
                guard seen.tasks.allSatisfy({ $0.run != nil }) else { throw Hold.unclear }
                guard !open.isEmpty else { throw Hold.otherWork }
                signal = .background
            case .failed: throw Hold.otherWork
            }
        } catch {
            (watch.since, watch.moved) = (time, time)
            watch.hold = (error as? Hold ?? .unclear).rawValue
            return watch
        }
        watch.subjects = switch signal {
        case .command, .background: open.sorted()
        case .repeated: [digest([seen.run, "repeat", watch.loop ?? ""])]
        case .silent: [digest([seen.run, "silent"])]
        case .notStarted, .unclosed, .failed: [digest([seen.run, signal.rawValue])]
        }
        if time - watch.since >= Limit.investigate { watch.signal = signal }
        return watch
    }

    /// Short passes cannot delay a message, so they are not kept.
    private func remember(_ seconds: Int, _ name: String, _ time: Int, _ passes: inout [String: Passes]?) {
        guard seconds * Limit.usual > Limit.stalled else { return }
        var all = passes ?? [:]
        all[name] = Passes(times: Array(((all[name]?.times ?? []) + [seconds]).suffix(Limit.passes)), seen: time)
        while all.count > Limit.commands, let oldest = all.min(by: { ($0.value.seen, $0.key) < ($1.value.seen, $1.key) }) { all[oldest.key] = nil }
        passes = all
    }

    /// The provider's own ID at the end of an item ID, which T3 can use for the background task as well. Nil for a plain
    /// number, because many items can end with the same one.
    private func call(_ id: String) -> String? {
        var plain = id
        for _ in 0..<8 {
            guard let next = plain.removingPercentEncoding, next != plain else { break }
            plain = next
        }
        return plain.split(separator: ":").last.flatMap { $0.allSatisfy(\.isNumber) ? nil : String($0) }
    }

    /// The usual time of the slowest open command that passed before. The middle of the last few, so that one odd pass does not count.
    private func usual(_ watch: RemoteWatch, _ passes: [String: Passes]?) -> Int? {
        watch.subjects.compactMap { watch.commands[$0]?.name }.compactMap { passes?[$0]?.times.sorted() }.map { $0[$0.count / 2] }.max()
    }

    /// The history keys of what the lead must still hear about this worker. Throws the reason when it is nothing for now.
    private func stallKeys(_ worker: RemoteWorker, _ watch: RemoteWatch, _ state: State, _ time: Int) throws -> [String] {
        guard let signal = watch.signal, time - watch.since >= Limit.stalled else { throw Hold.early }
        for id in watch.subjects {
            guard let command = watch.commands[id], let times = command.name.flatMap({ state.passes?[$0]?.times.sorted() }) else { continue }
            if time - command.seen < times[times.count / 2] * Limit.usual { throw Hold.usual }
        }
        if [.silent, .command].contains(signal), time - watch.since < Limit.sharedPause, let last = watch.last {
            let others = (state.remote ?? [:]).values.compactMap(\.watch).filter {
                [.silent, .command].contains($0.signal) && $0.last.map { abs($0 - last) <= Limit.together * 1000 } ?? false
            }
            if others.count >= 3 { throw Hold.sharedPause }
        }
        /// The lead may have heard about a command when Lookout knew only its name in T3's list.
        func key(_ id: String) -> String {
            let names = [id, watch.commands[id]?.task].compactMap { $0 }.map { stallKey($0, of: worker) }
            return names.first { state.incidents[$0] != nil } ?? names[0]
        }
        let prefix = remoteKey(worker), keys = watch.subjects.map(key)
        // An open command that newer items hide may have ended, and skipped items may hold another one. Then an earlier message
        // explains nothing until a second look confirms it.
        let hidden = Set((watch.unseen ?? []).map(key)), skipped = watch.skipped == true
        if [.silent, .command, .background].contains(signal) {
            // One wait can look like several: the turn ends, or the command gets another ID. Without new work it is the same one.
            // A later turn that is silent while the command is still open waits for it too. If no look reaches the command any
            // more, that is only sure until the worker's next step.
            let told = state.incidents.contains { name, incident in
                name.hasPrefix(prefix) && isStall(name) && incident.target == worker.lead && !keys.contains(name) && !incident.notSent
                    && (incident.event == watch.work || signal == .silent && !hidden.contains(name) && watch.commands.contains { id, command in
                        key(id) == name && (command.lost != true || incident.revision == watch.step)
                    })
            }
            if told, !skipped { throw Hold.told }
        }
        let due = keys.filter { key in
            guard let incident = state.incidents[key], !skipped, !hidden.contains(key) else { return true }
            return isOver(incident, watch, time) || incident.notSent && incident.attempts < Limit.attempts && time - incident.sent >= Limit.cooldown
        }
        guard due.isEmpty else { return due }
        throw reason(keys.compactMap { state.incidents[$0]?.outcome })
    }

    /// A run can fall silent again after new work. The record of the earlier silence stays until the next message has its own.
    private func isOver(_ incident: Incident, _ watch: RemoteWatch, _ time: Int) -> Bool {
        watch.signal == .silent && incident.event != watch.work && time - incident.sent >= Limit.rearm
    }

    /// Why a worker that had its message has no other one now.
    private func reason(_ outcomes: [String]) -> Hold {
        outcomes.contains("denied") ? .denied : outcomes.contains { ["unavailable", "refused"].contains($0) } ? .notReady : .told
    }

    /// Tells each lead once about its workers on linked machines that stopped making progress. Only a worker that is due
    /// costs another look at its machine, just before the message.
    private func deliverStalls(_ remote: [RemoteWorker], _ t3: T3?, _ woken: Set<String>, _ start: Int, _ state: inout State) async {
        func hold(_ worker: RemoteWorker, _ reason: Hold?) { state.remote?[remoteKey(worker)]?.watch?.hold = reason?.rawValue }
        func ready(_ worker: RemoteWorker, _ watch: RemoteWatch, _ time: Int, taken: Int = 0) throws -> (keys: [String], run: String?, latest: String) {
            let keys = try stallKeys(worker, watch, state, time)
            guard !state.incidents.contains(where: { !isApproval($0.key) && $0.value.target == worker.lead && (0..<Limit.cooldown).contains(time - $0.value.sent) }) else {
                throw Hold.cooldown
            }
            guard !woken.contains(worker.lead) else { throw Hold.notReady }
            guard room(in: state, .stall) - taken >= keys.count(where: { state.incidents[$0] == nil }) else { throw Hold.full }
            guard let t3 else { throw Hold.unreadable }
            let target = try t3.snapshot { try t3.stallTarget(of: worker, after: start - 5, at: time) }
            return (keys, target.run, target.latest)
        }

        // Only what this sweep saw counts.
        let quiet = remote.compactMap { worker in
            state.remote?[remoteKey(worker)]?.watch.flatMap { $0.checked >= start && $0.signal != nil ? (worker, $0) : nil }
        }
        guard !quiet.isEmpty else { return }
        var due: [(worker: RemoteWorker, watch: RemoteWatch)] = []
        for (worker, watch) in quiet {
            do {
                _ = try ready(worker, watch, now())
                if let second = watch.second, (0..<min(Limit.lookAgain << min(second.count - 1, 4), Limit.longestWait)).contains(now() - second.time) {
                    throw second.hold.flatMap(Hold.init) ?? .unreadable
                }
                due.append((worker, watch))
            } catch { hold(worker, error as? Hold ?? .unreadable) }
        }
        due.sort { ($0.watch.second?.time ?? 0, $0.watch.since, $0.worker.task) < ($1.watch.second?.time ?? 0, $1.watch.since, $1.worker.task) }
        for (worker, _) in due.dropFirst(Limit.confirmations) { hold(worker, .early) }
        due = Array(due.prefix(Limit.confirmations))
        let asked = now()
        for (worker, watch) in due { state.remote?[remoteKey(worker)]?.watch?.second = SecondLook(time: asked, count: (watch.second?.count ?? 0) + 1) }

        var found: [RemoteWorker: RemoteWatch] = [:]
        for answer in await ask(due.map(\.worker), again: true, within: confirmTime) {
            guard let earlier = state.remote?[remoteKey(answer.worker)]?.watch else { continue }
            guard let seen = answer.reading?.activity else { hold(answer.worker, .unreadable); continue }
            // The cause can be another one now, because this look goes further back. Only a change takes the message away.
            let time = now(), watch = observe(seen, of: answer.worker, earlier, at: time, gap: Limit.gap, resumed: state.resumed, deep: true, &state.passes)
            state.remote?[remoteKey(answer.worker)]?.watch = watch
            if watch.hold != nil { continue }
            if time - watch.since < Limit.stalled { hold(answer.worker, .activity) } else { found[answer.worker] = watch }
        }

        for lead in Set(found.keys.map(\.lead)).sorted() {
            let time = now()
            var facts: [(id: String, diagnosis: Diagnosis, quiet: Int, commands: Int, usual: Int?)] = []
            var issues: [(key: String, stage: Stage, event: String, revision: String)] = [], told: [RemoteWorker] = [], run: String?, latest = ""
            var fresh: Set<String> = []
            for (worker, watch) in found.filter({ $0.key.lead == lead }).sorted(by: { $0.key.task < $1.key.task }) {
                guard let signal = watch.signal else { continue }
                do {
                    guard (0...Limit.scanAge).contains(time - watch.checked) else { throw Hold.stale }
                    let target = try ready(worker, watch, time, taken: issues.count { state.incidents[$0.key] == nil })
                    guard told.isEmpty || (run, latest) == (target.run, target.latest) else { throw Hold.notReady }
                    (run, latest) = (target.run, target.latest)
                    issues += target.keys.map { ($0, .lead, watch.work, watch.step ?? "") }
                    fresh.formUnion(target.keys.filter { state.incidents[$0].map { isOver($0, watch, time) } ?? false })
                    facts.append((worker.task, signal, time - watch.since, watch.subjects.count, usual(watch, state.passes)))
                    told.append(worker)
                } catch { hold(worker, error as? Hold ?? .unreadable) }
            }
            guard !told.isEmpty else { continue }
            let sent = await transmit(stallMessage(facts), to: lead, run: run, after: run == nil ? Follow(run: latest, workers: true) : nil, issues, fresh: fresh, time, &state)
            let result = sent ? reason(issues.compactMap { state.incidents[$0.key]?.outcome }) : .unreadable
            for worker in told {
                hold(worker, result)
                // A failed send has its own wait. After a message, a look at a hidden command is not urgent.
                if sent { state.remote?[remoteKey(worker)]?.watch?.second = result == .told ? SecondLook(time: time, count: 5) : nil }
            }
        }
        for (worker, _) in due {
            let reason = state.remote?[remoteKey(worker)]?.watch?.hold
            state.remote?[remoteKey(worker)]?.watch?.second?.hold = reason
        }
        try? save(state)
    }

    private func deliver(_ group: Group, _ rows: [Row?], _ t3: T3?, _ woken: Set<String>, _ state: inout State, _ held: inout [Int: Hold]) async {
        let time = now()
        var ready: [(index: Int, stage: Stage, row: Row)] = []
        var run: String?
        do {
            guard !state.incidents.contains(where: { !isApproval($0.key) && $0.value.target == group.target && time - $0.value.sent < Limit.cooldown }) else {
                throw Hold.cooldown
            }
            guard !woken.contains(group.target) else { throw Hold.notReady }
            var room = room(in: state, .local)
            guard let t3 else { throw Hold.unreadable }
            try t3.snapshot {
                for (index, stage) in group.rows {
                    guard let row = rows[index] else { continue }
                    do {
                        guard isFresh(row) else { throw Hold.stale }
                        run = try t3.target(group.target, for: row, group.rule)
                        if state.incidents[key(row, group.rule)] == nil {
                            guard room > 0 else { throw Hold.full }
                            room -= 1
                        }
                        ready.append((index, stage, row))
                    } catch let reason as Hold { held[index] = reason }
                }
            }
        } catch {
            for (index, _) in group.rows { held[index] = error as? Hold ?? .unreadable }
            return
        }
        guard !ready.isEmpty else { return }

        let text = message(group.rule, to: group.target, ready.map { ($0.row, state.incidents[key($0.row, group.rule)]) }, now: time)
        let issues = ready.map { _, stage, row in (key: key(row, group.rule), stage: stage, event: step(row, group.rule), revision: row.revision) }
        // T3 can start a turn between the checks above and the send, so the sender checks for this run again.
        let after = group.rule.checks.contains(.idleLead) ? ready.first.map { Follow(run: $0.row.run) } : nil
        if await !transmit(text, to: group.target, run: run, after: after, issues, time, &state) {
            for (index, _, _) in ready { held[index] = .unreadable }
        }
    }

    /// An unconfirmed alert may have arrived, so it ends the series for this approval. Failed ones count until one arrives.
    private func isDue(_ incident: Incident?, _ time: Int) -> Bool {
        guard let incident else { return true }
        return (incident.reached || incident.notSent && incident.attempts < Limit.attempts) && time - incident.sent >= Limit.cooldown
    }

    /// Records the message, sends it and records the outcome. Returns false when nothing was sent for lack of a record. The
    /// `fresh` issues replace an older one with the same key, so their tries start again.
    private func transmit(_ text: String, to target: String, run: String?, after: Follow? = nil,
                          _ issues: [(key: String, stage: Stage, event: String, revision: String)], fresh: Set<String> = [],
                          _ time: Int, _ state: inout State) async -> Bool {
        let request = "lookout-\(UUID().uuidString.lowercased())"
        var reserved = state
        for (key, stage, event, revision) in issues {
            let past = state.incidents[key]
            let earlier = past.flatMap { $0.stage == stage && !$0.reached && !fresh.contains(key) ? $0.attempts : nil } ?? 0
            var notice = past?.notice
            if let past, let named = notice.map({ $0.lead ?? past.target }) {
                notice?.lead = named
                // It names the lead that may not know, so it has to go when another lead gets the message.
                if named != target, notice?.id != nil {
                    notice?.id = nil
                    reserved.withdrawing = 0
                }
            }
            reserved.incidents[key] = Incident(
                stage: stage, target: target, outcome: "reserved", sent: time, since: time, seen: time,
                event: event, revision: revision, attempts: earlier + 1, request: request, notice: notice)
        }
        // No record, no message. The reservation then must not reach a later save, or it would count as a send.
        do { try save(reserved) } catch { return false }
        state = reserved
        let answer = await send(target, run, after, text, request)
        let outcome = ["steered", "notified", "unavailable", "refused", "denied"].contains(answer) ? answer : "uncertain"
        for issue in issues { state.incidents[issue.key]?.outcome = outcome }
        // T3's own code can follow an unconfirmed outcome. Anything that does not look like a code stays out of the history.
        if let code = answer.wholeMatch(of: #/uncertain:([a-z][a-z0-9_]{0,63})/#)?.output.1 {
            for issue in issues { state.incidents[issue.key]?.reason = String(code) }
        }
        // If this write fails, the reservation stays on disk and counts as uncertain.
        try? save(state)
        return true
    }

    private func isFresh(_ row: Row) -> Bool { (0...Limit.scanAge).contains(now() - row.observed) }

    /// T3 gives every request its own ID, so a new approval is never mistaken for an earlier one.
    private func approvalKey(_ request: String) -> String { "\(request)|approval" }
    private func isApproval(_ key: String) -> Bool { key.hasSuffix("|approval") }

    /// Another machine can use the same IDs, so these keys cover the machine and the thread too. A follow-up to the
    /// worker keeps them. They are hashes, so that nothing a linked machine sends enters the history.
    private func remoteKey(_ worker: RemoteWorker) -> String { "remote:\(digest([worker.environment, worker.thread])):" }
    private func approvalKey(_ item: String, of worker: RemoteWorker) -> String { "\(remoteKey(worker))\(digest([item]))|approval" }
    /// The part of a linked approval's key that stands for its machine and thread, as in `remoteKey`.
    private func thread(of key: String) -> String { String(key.prefix(through: key.lastIndex(of: ":") ?? key.startIndex)) }
    private func isRemote(_ key: String) -> Bool { key.hasPrefix("remote:") && isApproval(key) }
    /// T3 can move a worker to another lead, and that one does not know what the first one heard. So each has its own record.
    private func stallKey(_ subject: String, of worker: RemoteWorker) -> String { "\(remoteKey(worker))\(digest([worker.lead, subject]))|stall" }
    private func isStall(_ key: String) -> Bool { key.hasPrefix("remote:") && key.hasSuffix("|stall") }
    private func digest(_ parts: [String]) -> String {
        let text = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Each kind has its own room, so none can crowd out the others.
    private enum Kind { case local, remote, stall }
    private func room(in state: State, _ kind: Kind) -> Int {
        Limit.incidents - state.incidents.keys.count { (isStall($0) ? .stall : isRemote($0) ? .remote : .local) == kind }
    }

    private func key(_ row: Row, _ rule: Rule) -> String { "\(row.run)|\(rule.family)" }

    /// The run's latest step. The scanner stamps an open command with the time of its last output. That output is
    /// progress for a run that seemed silent, but not for one that should stop or change what it is doing.
    private func step(_ row: Row, _ rule: Rule) -> String {
        rule.family == "scope" || rule.code == "investigate" ? row.event.replacing(#/^(command_execution:\d+:active)@.*$/#) { $0.output.1 } : row.event
    }

    /// Notes progress on a known issue, and forgets it once the same signal can only mean a new one.
    private func track(_ row: Row, _ step: String, _ key: String, _ time: Int, _ state: inout State) {
        guard var incident = state.incidents[key] else { return }
        // A new step hides the alert until the next assessment, even if the same pattern continues.
        let continuing = row.code == "repeated_overbuild" && row.streakStart > 0 && row.streakStart <= incident.sent
        let returned = !continuing && incident.event != step && time - incident.seen >= Limit.cleared
        // A run waits for its background work once, so a change between slow and missing is not a new issue.
        if !key.hasSuffix("|background"), time - incident.sent >= Limit.rearm, returned || incident.revision != row.revision {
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
    private func plan(_ row: Row, _ rule: Rule, _ incident: Incident?, _ time: Int, resumed: Int, since: Int) throws -> (Stage, String)? {
        if row.code == "waiting_input", row.approvalAge < Limit.request { throw Hold.early }
        if row.code == "permissions", row.approvals < Limit.approvals { throw Hold.early }
        // A busy process is working. Only a run far beyond its usual time is worth a look.
        if row.code == "check_command" || row.code == "quiet", row.cpu == "active" { throw Hold.busy }
        if row.parent.isEmpty, !rule.solo { throw Hold.needsUser }
        // Time asleep is no evidence about a worker.
        if !rule.leadFirst || rule.code == "repeated_overbuild" || rule.checks.contains(.silence), time - resumed < Limit.settle { throw Hold.resumed }
        if rule.checks.contains(.idleLead), time - max(resumed, since) < Limit.leadQuiet { throw Hold.resumed }
        let first: (Stage, String) = row.parent.isEmpty ? (.solo, row.id) : rule.leadFirst ? (.lead, row.parent) : (.worker, row.id)
        guard let incident else { return first }
        // New steps are part of a repeated pattern, so they do not restart the wait for the lead.
        if incident.stage == .worker, !row.event.isEmpty, time - (rule.leadFirst ? incident.sent : incident.since) >= Limit.cooldown {
            return (.lead, row.parent)
        }
        // Only a send that certainly failed is tried again.
        if incident.notSent, incident.attempts < Limit.attempts, time - incident.sent >= Limit.cooldown {
            return (incident.stage, incident.target)
        }
        return nil
    }

    /// Sleep, a lost connection or a provider outage quiets several runs at the same moment.
    private func pausedTogether(_ row: Row, _ rows: [Row?]) -> Bool {
        row.quiet < Limit.sharedPause && rows.compactMap { $0 }.filter {
            !$0.leadWait && $0.quiet >= Limit.cleared && abs(($0.observed - $0.quiet) - (row.observed - row.quiet)) <= Limit.together
        }.count >= 3
    }

    private func save(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
    }

    /// Adds the delivery status to the report, unless a new scan replaced it.
    private func annotate(_ report: inout [[String: Any]], _ rows: [Row?], _ state: State, _ held: [Int: Hold],
                          _ approvals: [Int: Approvals], _ original: Data) throws {
        var changed = false
        for (index, row) in rows.enumerated() {
            guard let row, let advice = report[index]["advice"] as? String else { continue }
            var delivery = "", label = ""
            if let rule = rules.first(where: { $0.code == row.code }) {
                var incident = state.incidents[key(row, rule)], reason = held[index]
                // An approval outranks a question in the same run, and one without a message outranks one that has it.
                if row.code == "waiting_input", let approvals = approvals[index] {
                    let known = approvals.open.compactMap { state.incidents[approvalKey($0)] }
                    incident = known.count == approvals.open.count ? known.max { $0.sent < $1.sent } : nil
                    reason = approvals.hold
                }
                if let incident {
                    delivery = incident.outcome == "reserved" ? "uncertain" : incident.outcome
                    label = switch delivery {
                    case "steered": incident.stage == .worker ? "worker steered" : "lead steered"
                    case "notified": "idle lead notified"
                    case "uncertain": "not confirmed"
                    case "denied": Hold.denied.rawValue
                    default: delivery
                    }
                    if let code = incident.reason { label += ", " + code.replacing("_", with: " ") }
                    if let notice = incident.notice, !incident.reached { label += notice.shown ? ", shown on this Mac" : ", not shown on this Mac" }
                } else if let reason {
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
                let app = URL(filePath: home).appending(path: "Applications/Lookout.app/Contents/MacOS/Lookout")
                var steering = Steering(
                    folder: URL(filePath: home).appending(path: ".local/state/t3-worker-monitor"),
                    database: home + "/.t3/userdata/statev2.sqlite",
                    now: { Int(Date().timeIntervalSince1970) },
                    send: SteeringTransport.send,
                    look: { worker, again in
                        await SteeringTransport.look(environment: worker.environment, thread: worker.thread, lead: worker.lead, runs: worker.runs, known: worker.known, again: again)
                    }
                )
                steering.notify = { MacAlert.show($0, keep: $1, app: app) }
                try await steering.deliver()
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
