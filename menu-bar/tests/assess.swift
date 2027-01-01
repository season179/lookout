import Foundation

// Checks of assess() against reports in the worker monitor's own format.
private let now = Date(timeIntervalSince1970: 1_800_000_000)
private var passed = 0, failed = 0

private func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed += 1; print("FAIL: \(name)") }
}

/// The delays, in seconds, that Drex can choose.
private let choices = [15, 30, 45, 75, 120, 195, 315]

/// One report row. `seen` and `asked` are ages in seconds. `with` replaces fields.
/// As in the monitor, the due time is the answer time plus the chosen delay. A deferred row is due at once.
private func row(_ source: String, _ provider: String = "drex", seen: Int = 5, asked: Int = 5, every: Int? = nil,
                 progress: String = "unknown", with changes: [String: Any] = [:]) -> [String: Any] {
    let t = Int(now.timeIntervalSince1970), checked = t - asked
    let planned = (changes["due"] as? Int).map { source == "deferred" ? 195 : $0 - checked }
    let seconds = every ?? planned ?? choices.first { $0 >= max(195, asked - seen) } ?? 315
    return ["id": "t", "parent": "", "run": "r", "name": "审查 \"x\"", "code": "", "advice": "", "quiet": 1, "pending": 0,
            "process_matches": 0, "provider": provider, "model": "m", "source": source, "signal": "",
            "judgment": ["progress": progress, "seconds": seconds, "confidence": 0.5],
            "observed": t - seen, "checked": checked, "due": source == "deferred" ? checked : checked + seconds].merging(changes) { $1 }
}
private func json(_ rows: [[String: Any]]) -> Data { try! JSONSerialization.data(withJSONObject: rows) }
private func ago(_ seconds: Double) -> Date { now.addingTimeInterval(-seconds) }
private func look(_ rows: [[String: Any]], age: Double = 3, lastDrex: Date? = nil) -> Status {
    assess(data: json(rows), modified: ago(age), now: now, lastDrex: lastDrex)
}
/// The decision lines as "label: value". The test time is 08:00:00 UTC.
private func decisions(_ status: Status, at time: Date = now) -> [String] {
    status.decisions(TimeText(now: time, timeZone: .gmt, locale: Locale(identifier: "en_GB"))).map { "\($0.label): \($0.value)" }
}
/// The task rows as "title | role | state".
private func tasks(_ status: Status) -> [String] {
    status.tasks.map { "\($0.title) | \($0.role) | \($0.state(now: now))" }
}
private func checkMenu(_ name: String, _ got: [String], _ want: [String]) {
    check("\(name): want \(want), got \(got)", got == want)
}

@main enum StatusChecks {
    static func main() {
        let adapter = "/opt/adapter"
        let cases: [(String, [[String: Any]], Health)] = [
            ("empty scan", [], .idle),
            ("Drex answer", [row("drex")], .drex),
            ("reused Drex answer", [row("drex", asked: 314)], .drex),
            ("Drex beside a rule row", [row("rule"), row("drex")], .drex),
            ("fallback, although the provider is drex", [row("fallback")], .fallback),
            ("fallback after an older Drex answer", [row("drex", asked: 60), row("fallback")], .fallback),
            ("Drex after an older fallback", [row("fallback", asked: 60), row("drex")], .fallback),
            ("rule row only", [row("rule")], .waiting),
            ("deferred row only", [row("deferred")], .waiting),
            ("local rules", [row("local", "local")], .local),
            ("other adapter", [row(adapter, adapter)], .local),
            ("other adapter failed", [row("fallback", adapter)], .local),
            ("unknown source", [row("magic")], .unavailable),
            ("rule with a bad provider", [row("rule", "magic")], .unavailable),
            ("fallback with a bad provider", [row("fallback", "magic")], .unavailable),
            ("deferred with a bad provider", [row("deferred", "")], .unavailable),
            ("Drex source with another provider", [row("drex", "local")], .unavailable),
            ("one bad row beside a good row", [row("drex"), ["source": "drex"]], .unavailable),
            ("answer newer than its scan", [row("drex", seen: 20, asked: 5)], .unavailable),
            ("row from the future", [row("drex", seen: -60, asked: -60)], .unavailable),
            ("longest reuse", [row("drex", asked: 320)], .drex),
            ("reuse beyond the limit", [row("drex", asked: 321)], .unavailable),
            ("slow scan", [row("drex", seen: 90, asked: 90)], .drex),
            ("new file with old rows", [row("drex", seen: 91, asked: 91)], .stale),
        ]
        for (name, rows, want) in cases {
            let got = look(rows).health
            check("\(name): want \(want), got \(got)", got == want)
        }

        // A report turns stale just after 60 seconds, whatever it says.
        for rows in [[], [row("drex")], [row("fallback")], [row("rule")]] {
            check("60 s is fresh", look(rows, age: 60).health != .stale)
            let old = look(rows, age: 60.5)
            check("60.5 s is stale and shows no worker count", old.health == .stale && old.workers == nil)
        }
        check("a file 6 s in the future is unavailable", look([], age: -6).health == .unavailable)
        check("a clock error of 5 s is accepted", look([], age: -5).health == .idle)

        let whole = json([row("drex")])
        check("no file is unavailable", assess(data: nil, modified: nil, now: now).health == .unavailable)
        for n in 0..<whole.count where assess(data: whole.prefix(n), modified: now, now: now).health != .unavailable {
            check("a report cut at byte \(n) is unavailable", false)
        }
        for text in ["null", "{}", "[null]", "[[]]", "[] []", "text"] {
            check("\(text) is unavailable", assess(data: Data(text.utf8), modified: now, now: now).health == .unavailable)
        }

        // The last Drex time is the answer time. It survives idle, stale and damaged reports.
        check("a reused answer keeps its own time", look([row("drex", asked: 200)]).lastDrex == ago(200))
        check("a fallback is not a Drex answer", look([row("fallback")]).lastDrex == nil)
        check("idle keeps the last answer", look([], lastDrex: ago(900)).lastDrex == ago(900))
        check("stale keeps the last answer", look([], age: 99, lastDrex: ago(900)).lastDrex == ago(900))
        check("damage keeps the last answer",
              assess(data: nil, modified: nil, now: now, lastDrex: ago(900)).lastDrex == ago(900))
        check("an older row does not replace a newer answer",
              look([row("drex", asked: 200)], lastDrex: ago(50)).lastDrex == ago(50))

        // Only the drex state may say that Drex is answering. A partial recovery must say so.
        let claim = look([row("drex")]).headline
        for (name, rows, want) in cases where want != .drex {
            check("\(name): must not claim that Drex is answering", look(rows).headline != claim)
        }
        let back = look([row("fallback", asked: 60), row("drex")])
        let down = look([row("drex", asked: 60), row("fallback")])
        check("recovery and failure have different headlines", back.headline != down.headline)
        check("fallback count", back.fallbacks == 1 && back.workers == 2)

        checkDecisions()
        checkTasks()
        checkNextCheck()
        checkFrequency()
        checkSharedTimes()

        // Any mix and order of valid rows: fallback wins, then Drex, then waiting.
        var seed: UInt64 = 20_261_225
        func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) % n }
        for round in 0..<2000 {
            let sources = (0..<next(7)).map { _ in ["drex", "fallback", "rule", "deferred"][next(4)] }
            let got = look(sources.map { row($0, asked: 5 + next(300)) })
            let want: Health = sources.isEmpty ? .idle : sources.contains("fallback") ? .fallback
                : sources.contains("drex") ? .drex : .waiting
            if got.health != want || got.workers != sources.count {
                check("seed 20261225, round \(round), \(sources): want \(want), got \(got.health)", false)
                break
            }
        }
        check("random mixes finished", true)
        print("Menu status checks: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    static func checkDecisions() {
        let none = "Last Drex answer: None since this icon started"
        let t = Int(now.timeIntervalSince1970)
        let busy = look([
            row("drex", asked: 65, with: ["model": "drex-max-v2.5", "due": t + 10]), row("drex"),
            row("fallback", asked: 35), row("rule"),
        ])
        checkMenu("busy scan", decisions(busy), [
            "Drex model: drex-max-v2.5", "Last Drex answer: 07:59:55 (5 sec ago)",
            "Last Drex failure: 07:59:25 (35 sec ago)", "Next Drex check: 08:00:10 (in 10 sec)",
            "Drex intervals: 1 at 75s · 1 at 195s",
        ])
        check("summary", busy.summary(TimeText(now: now, timeZone: .gmt, locale: Locale(identifier: "en_GB")))
            == "4 tasks, last scan: 07:59:57 (3 sec ago)")
        check("an open menu moves a passed due time to due now",
              decisions(busy, at: now.addingTimeInterval(10)).contains("Next Drex check: Due now"))
        checkMenu("fallback only", decisions(look([row("fallback")])), [
            "Drex model: m", none, "Last Drex failure: 07:59:55 (5 sec ago)", "Next Drex check: 08:03:10 (in 3 min)",
        ])
        checkMenu("idle", decisions(look([], lastDrex: ago(900))), [
            "Drex model: Unknown while idle", "Last Drex answer: 07:45:00 (15 min ago)",
        ])
        check("local rules show no Drex model", !decisions(look([row("local", "local")])).contains { $0.hasPrefix("Drex model") })
        check("a deferred task is due now", decisions(look([row("deferred"), row("drex")])).contains("Next Drex check: Due now"))
        // The summary shows the earliest real Drex check. Rules and other models are due sooner here, but ask no Drex.
        let others = [row("rule", every: 15), row("rule", "local", every: 15)]
        for (name, sooner) in [("answer", row("drex", every: 45)), ("retry", row("fallback", every: 45))] {
            check("the next check is the Drex \(name)", decisions(look(others + [row("drex", every: 120), sooner]))
                .contains("Next Drex check: 08:00:40 (in 40 sec)"))
        }
        for source in ["rule", "local", "/opt/adapter"] {
            let lines = decisions(look([row(source, source == "rule" ? "drex" : source, every: 15)])).filter { $0.hasPrefix("Next Drex check") }
            check("\(source) alone gives no next check: \(lines)", !lines.joined().contains("08:0") && !lines.joined().contains("ue now"))
        }
        for due in [t - 6, t + 311] {
            check("an impossible due time is not shown",
                  !decisions(look([row("drex", with: ["due": due])])).contains { $0.hasPrefix("Next Drex check") })
        }
        let longest = String(repeating: "a", count: 40)
        for (model, want) in [(longest, longest), (longest + "a", "unrecognized name"), ("", "unrecognized name"),
                              ("dréx", "unrecognized name"), ("a b", "unrecognized name")] {
            check("model \(model)", decisions(look([row("drex", with: ["model": model])])).contains("Drex model: " + want))
        }
        for (field, top) in [("pending", 1_000_000), ("quiet", 253_402_300_799)] {
            for value: Any in [-1, top + 1, Int.max, 1.5, "3", NSNull()] {
                let status = look([row("drex"), row("drex", with: [field: value])])
                check("\(field) \(value) is unavailable and shows no task", status.health == .unavailable && status.tasks.isEmpty)
                checkMenu("\(field) \(value)", decisions(status), [none])
            }
            check("\(field) \(top) is accepted", look([row("drex", with: [field: top])]).health == .drex)
        }
    }

    static func checkTasks() {
        func task(_ name: String, _ source: String = "drex", progress: String = "advancing", code: String = "",
                  pending: Int = 0, quiet: Int = 5, parent: String = "lead-1", run: String = "") -> [String: Any] {
            row(source, progress: progress, with: ["name": name, "code": code, "pending": pending, "quiet": quiet,
                                                   "parent": parent, "run": run.isEmpty ? "run-" + name : run])
        }
        let mixed = [
            task("Tests", pending: 12), task("Lead", parent: ""), task("Later", "deferred"),
            task("Same", progress: "waiting", quiet: 200, run: "a"), task("Same", code: "quiet", pending: 2, quiet: 400, run: "b"),
            task("Offline", "fallback", code: "check_command", pending: 1), task("Handoff", "rule", code: "handoff", pending: 3),
            task("Ask", "rule", code: "waiting_input", pending: 1), task("Thin", progress: "unknown"),
            task("Review", progress: "blocked", code: "investigate", pending: 1), task("Loop", progress: "looping"),
        ]
        let want = [
            "Ask | Worker | Needs your input · 1 open command · active 10 sec ago",
            "Review | Worker | Likely blocked · 1 open command · active 10 sec ago",
            "Handoff | Worker | Finished with 3 open commands · active 10 sec ago",
            "Offline | Worker | 1 open command, no update for 2+ min · Drex did not answer · active 10 sec ago",
            "Same (2) | Worker | Unusually quiet · Making progress · 2 open commands · active 6 min ago",
            "Loop | Worker | May be repeating itself · active 10 sec ago",
            "Lead | Main | Making progress · active 10 sec ago",
            "Later | Worker | Drex check delayed · active 10 sec ago",
            "Same (1) | Worker | Waiting · active 3 min ago",
            "Tests | Worker | Making progress · 12 open commands · active 10 sec ago",
            "Thin | Worker | Not enough evidence · active 10 sec ago",
        ]
        // The monitor moves deferred tasks to the front, so its order changes between scans.
        for shift in 0..<mixed.count { checkMenu("mixed tasks, shift \(shift)", tasks(look(Array(mixed[shift...] + mixed[..<shift]))), want) }
        checkMenu("attention", look(mixed).tasks.filter(\.needsAttention).map(\.title), ["Ask", "Review", "Handoff", "Offline", "Same (2)", "Loop"])
        checkMenu("equal titles keep their numbers when urgency changes",
                  tasks(look([task("Same", code: "quiet", run: "a"), task("Same", run: "b")])).map { String($0.prefix(8)) }, ["Same (1)", "Same (2)"])
        let numbered = look([task("Same", run: "b"), task("Same (1)"), task("Same", run: "a")])
        checkMenu("generated numbers skip existing titles", numbered.tasks.map(\.title), ["Same (2)", "Same (3)", "Same (1)"])

        // Every code and Drex estimate has its own words. An unknown one never reads as progress.
        func state(_ row: [String: Any]) -> String { look([row]).tasks.first?.state(now: now) ?? "" }
        let codes = ["waiting_input", "investigate", "handoff", "repeat", "duplicate", "check_command", "background_missing", "background_slow", "lead_command", "quiet", "LEAK"]
        let told = [""] + codes.map { state(task("T", "rule", code: $0)) } + ["advancing", "waiting", "looping", "blocked", "unknown"].map { state(task("T", progress: $0)) }
        check("each condition has its own words: \(told)", Set(told).count == told.count)
        check("a new estimate counts as not enough evidence", state(task("T", progress: "LEAK")) == told.last)
        for source in ["fallback", "rule", "deferred"] {
            check("\(source) shows no Drex estimate", look([task("T", source, progress: "advancing")]).tasks.first?.progress == nil
                && !state(task("T", source, progress: "advancing")).contains("progress"))
        }
        // A healthy background wait is not flagged. A slow or missing one is.
        func background(_ name: String, _ value: Int, code: String = "") -> [String: Any] {
            task(name, "rule", code: code).merging(["background": value]) { $1 }
        }
        let waits = look([background("Healthy", 1), background("None", 0), background("Slow", 1, code: "background_slow"),
                          background("Missing", 0, code: "background_missing"), task("Absent", "rule")])
        checkMenu("background waits", tasks(waits), [
            "Missing | Worker | Check background result · active 10 sec ago",
            "Slow | Worker | Background wait over an hour · active 10 sec ago",
            "Absent | Worker | Not checked by Drex · active 10 sec ago",
            "Healthy | Worker | Waiting for background work · active 10 sec ago",
            "None | Worker | Not checked by Drex · active 10 sec ago",
        ])
        checkMenu("background attention", waits.tasks.filter(\.needsAttention).map(\.title), ["Missing", "Slow"])
        check("background waits claim no Drex view", waits.health == .waiting && waits.tasks.allSatisfy { $0.progress == nil })
        // An idle lead shows its open command and how long it has been quiet. Only a long silence is flagged.
        func left(_ name: String, _ quiet: Int, code: String = "") -> [String: Any] {
            task(name, "rule", code: code, pending: 1, quiet: quiet, parent: "").merging(["lead_wait": 1]) { $1 }
        }
        let leads = look([left("Recent", 120), left("Long", 900, code: "lead_command"), left("Asking", 900, code: "waiting_input")])
        checkMenu("idle leads", tasks(leads), [
            "Asking | Main | Needs your input · 1 open command · active 15 min ago",
            "Long | Main | Turn ended, 1 open command quiet for 15+ min · active 15 min ago",
            "Recent | Main | Turn ended · 1 open command · active 2 min ago",
        ])
        checkMenu("idle lead attention", leads.tasks.filter(\.needsAttention).map(\.title), ["Asking", "Long"])
        let detail = look([task("T", progress: "unknown", pending: 1)]).tasks.first?
            .explanation(TimeText(now: now, timeZone: .gmt, locale: Locale(identifier: "en_GB"))) ?? ""
        for part in ["T\n", "Not enough evidence", "07:59:55", "1 open command", "may no longer be running"] { check("explanation has \(part)", detail.contains(part)) }

        // Up to 200 tasks are all listed. Beyond that, the menu says how many are missing.
        let many = (100..<301).map { task("Task \($0)") }
        let full = look(Array(many.dropLast())), over = look(many)
        checkMenu("200 tasks", full.visibleTasks.map(\.title), (100..<300).map { "Task \($0)" })
        check("200 tasks hide nothing", full.hiddenTasks == nil)
        check("201 tasks hide one: \(over.hiddenTasks ?? "nil")", over.tasks.count == 201 && over.hiddenTasks == "1 more task")

        // No tasks without a fresh scan. The last answer time stays.
        let old = [row("drex", seen: 100, asked: 100)]
        for (name, status) in [("stale file", look(old, age: 99)), ("old report with a new date", look(old))] {
            check("\(name) shows no task", status.tasks.isEmpty)
            checkMenu(name, decisions(status), ["Last Drex answer: 07:58:20 (1 min ago)"])
        }
        check("damage and idle show no task", look([task("T"), row("magic")]).tasks.isEmpty && look([]).tasks.isEmpty)

        // Titles are untrusted. They stay readable, on one line, and in their own direction.
        let hostile = look([row("drex", progress: "LEAK", with: [
            "name": "Fix\n\t 审查\u{0}\u{1B}\u{202E}\u{2066}\u{2028}\u{200B}$(id) 👩\u{200D}💻", "id": "LEAK", "run": "LEAK", "parent": "LEAK",
            "advice": "LEAK", "signal": "LEAK", "code": "LEAK"])])
        check("hostile title: \(tasks(hostile))", hostile.tasks.map(\.title) == ["Fix 审查 $(id) 👩\u{200D}💻"])
        let shown = (tasks(hostile) + hostile.tasks.map { $0.explanation(TimeText(now: now)) }).joined()
        check("other report text is not shown", !shown.contains("LEAK"))
        for blank in ["", " \n\t", "\u{202E}\u{200D}"] { check("a blank title gets a name", look([task(blank)]).tasks.first?.title == "Untitled task") }
        check("140 characters fit", look([task(String(repeating: "x", count: 140))]).tasks.first?.title == String(repeating: "x", count: 140))
        check("a longer title is cut", look([task(String(repeating: "x", count: 141))]).tasks.first?.title == String(repeating: "x", count: 140) + "…")
        // A cut never splits a character that has several parts.
        let xs = String(repeating: "x", count: 139)
        for whole in ["e\u{301}", "👩\u{200D}💻"] {
            check("a cut drops all of \(whole)", look([task(xs + whole + "yy")]).tasks.first?.title == xs + "…")
        }
        let exact = String(xs.dropLast()) + "e\u{301}"
        check("a character that just fits stays", look([task(exact)]).tasks.first?.title == exact)
        let tower = look([task("e" + String(repeating: "\u{301}", count: 500))]).tasks.first?.title ?? ""
        check("one endless character is still cut", !tower.isEmpty && tower.unicodeScalars.count <= 141)
        var bare = task("T")
        for field in ["name", "parent", "run"] { bare[field] = nil }
        checkMenu("a row without name, parent and run", tasks(look([bare])), ["Untitled task | Main | Making progress · active 10 sec ago"])
    }

    /// Each task shows its own next Drex check, and only when the monitor really plans one.
    static func checkNextCheck() {
        let t = Int(now.timeIntervalSince1970)
        func task(_ name: String, _ source: String = "drex", _ provider: String = "drex", asked: Int = 5, due: Int, code: String = "") -> [String: Any] {
            row(source, provider, asked: asked, progress: "advancing", with: ["name": name, "run": name, "code": code, "due": t + due])
        }
        func next(_ rows: [[String: Any]], after wait: Double = 0) -> [String] {
            look(rows).tasks.map { "\($0.title): \($0.nextCheck(now: now.addingTimeInterval(wait)))" }.sorted()
        }
        /// The line about the next check in the tooltip.
        func detail(_ row: [String: Any], after wait: Double = 0, zone: TimeZone = .gmt) -> [String] {
            let text = look([row]).tasks.first?.explanation(TimeText(
                now: now.addingTimeInterval(wait), timeZone: zone, locale: Locale(identifier: "en_GB"))) ?? ""
            return text.split(separator: "\n").map(String.init).filter { $0.hasPrefix("Next Drex check") || $0.hasPrefix("Drex retry") }
        }

        // Reused answers with different ages keep their own due times, in any report order.
        let rows = [task("A", asked: 65, due: 10), task("B", asked: 170, due: 25), task("C", asked: 60, due: 135), task("D", "fallback", due: 40)]
        for shift in 0..<rows.count {
            checkMenu("own due times, shift \(shift)", next(Array(rows[shift...] + rows[..<shift])),
                      ["A: Drex in 10s", "B: Drex in 25s", "C: Drex in 2m 15s", "D: Drex retry in 40s"])
        }
        // An open menu counts down. A task becomes due at its own second, not before.
        for (wait, want) in [
            (9.5, ["A: Drex in 1s", "B: Drex in 16s", "C: Drex in 2m 6s", "D: Drex retry in 31s"]),
            (10, ["A: Drex due now", "B: Drex in 15s", "C: Drex in 2m 5s", "D: Drex retry in 30s"]),
            (15, ["A: Drex due now", "B: Drex in 10s", "C: Drex in 2m 0s", "D: Drex retry in 25s"]),
            (75.5, ["A: Drex due now", "B: Drex due now", "C: Drex in 1m 0s", "D: Drex retry due now"]),
        ] { checkMenu("after \(wait) s", next(rows, after: wait), want) }

        let sooner = ", or sooner if the task's signal changes."
        checkMenu("explanation", rows.flatMap { detail($0) }, [
            "Next Drex check: 08:00:10 (in 10 sec)" + sooner, "Next Drex check: 08:00:25 (in 25 sec)" + sooner,
            "Next Drex check: 08:02:15 (in 2 min)" + sooner, "Drex retry: 08:00:40 (in 40 sec)" + sooner,
        ])
        checkMenu("explanation after the due time", detail(rows[0], after: 13) + detail(rows[3], after: 43), [
            "Next Drex check: due since 08:00:10 (3 sec ago), waiting for the next scan.",
            "Drex retry: due since 08:00:40 (3 sec ago), waiting for the next scan.",
        ])
        let midnight = detail(rows[2], zone: TimeZone(secondsFromGMT: 15 * 3600 + 59 * 60)!).joined()
        check("a check after midnight shows its date: \(midnight)", midnight.contains("16/01/2027") && midnight.contains("00:01:15"))

        // No time is promised when the monitor has none. Fixed rules do not ask Drex. Other models never do.
        let adapter = "/opt/adapter"
        for (name, row, want) in [
            ("deferred", task("T", "deferred", due: -40), "Drex next scan"),
            ("input rule", task("T", "rule", due: 10, code: "waiting_input"), "No Drex check"),
            ("handoff rule", task("T", "rule", due: 10, code: "handoff"), "No Drex check"),
            ("local", task("T", "local", "local", due: 10), "Not using Drex"),
            ("local rule", task("T", "rule", "local", due: 10, code: "handoff"), "Not using Drex"),
            ("other model", task("T", adapter, adapter, due: 10), "Not using Drex"),
            ("other model failed", task("T", "fallback", adapter, due: 10), "Not using Drex"),
            ("other model deferred", task("T", "deferred", adapter, due: 0), "Not using Drex"),
            ("due before its answer", task("T", due: -6), "Drex time unknown"),
            ("due beyond the limit", task("T", due: 311), "Drex time unknown"),
            ("retry beyond the limit", task("T", "fallback", due: 311), "Drex time unknown"),
        ] {
            checkMenu(name, next([row]), ["T: " + want])
            let line = detail(row)
            check("\(name) explains no time: \(line)", line.count == 1 && line[0].rangeOfCharacter(from: .decimalDigits) == nil)
        }
        checkMenu("the longest interval", next([task("T", due: 310)]), ["T: Drex in 5m 10s"])
    }

    /// One TimeText serves every row of a refresh. Its text must not depend on what it wrote before.
    static func checkSharedTimes() {
        /// The time and date written the slow way: a new formatter for each one.
        func expected(_ date: Date, _ now: Date, _ zone: TimeZone, _ locale: Locale) -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = zone
            formatter.dateStyle = calendar.isDate(date, inSameDayAs: now) ? .none : .short
            formatter.timeStyle = .medium
            return formatter.string(from: date)
        }
        // The two en_US entries differ only in the 24-hour setting. One calendar and one set of digits are not Western.
        let locales = ["en_GB", "en_US", "en_US@hours=h23", "zh_Hans_CN", "ar_EG", "th_TH@calendar=buddhist"].map(Locale.init(identifier:))
        // The New York clock goes back on 1 November 2026 and forward on 14 March 2027.
        let zones = ["GMT", "Asia/Kuala_Lumpur", "America/New_York", "Asia/Kathmandu"].map { TimeZone(identifier: $0)! }
        let clocks = [1_800_000_000, 1_793_511_000, 1_805_007_600].map { Date(timeIntervalSince1970: $0) }
        // Today and other days alternate, so that both formatters are reused.
        let gaps: [Double] = [0, 86_400, -5, -86_400, 59, 100_000, 3600, -40_000, 7200, 40_000, -3600, 9_000_000]
        for locale in locales { for zone in zones { for clock in clocks {
            let shared = TimeText(now: clock, timeZone: zone, locale: locale)
            for gap in gaps + gaps.reversed() {
                let date = clock.addingTimeInterval(-gap), got = shared.stamp(date)
                let want = expected(date, clock, zone, locale) + " ("
                check("\(locale.identifier), \(zone.identifier), \(clock), \(gap) s ago: want \(want), got \(got)", got.hasPrefix(want))
            }
        } } }

        // The next refresh follows a change of the hour setting, the time zone or the day.
        func text(_ clock: Date, _ zone: String, _ locale: String) -> String {
            TimeText(now: clock, timeZone: TimeZone(identifier: zone)!, locale: Locale(identifier: locale)).stamp(now)
        }
        check("24-hour setting", text(now, "Asia/Kuala_Lumpur", "en_US@hours=h23").hasPrefix("16:00:00 (")
            && text(now, "Asia/Kuala_Lumpur", "en_US").hasPrefix("4:00:00"))
        check("time zone", text(now, "GMT", "en_GB").hasPrefix("08:00:00 ("))
        check("the date appears after midnight", text(now.addingTimeInterval(57_599), "GMT", "en_GB").hasPrefix("08:00:00 (")
            && text(now.addingTimeInterval(57_600), "GMT", "en_GB").hasPrefix("15/01/2027, 08:00:00 ("))
    }

    /// The spread of delays that Drex chose, for example "3 at 45s · 4 at 75s".
    static func checkFrequency() {
        func spread(_ rows: [[String: Any]], after wait: Double = 0) -> [String] {
            decisions(look(rows), at: now.addingTimeInterval(wait))
                .filter { $0.hasPrefix("Drex intervals") || $0.range(of: "[0-9] at [0-9]+s", options: .regularExpression) != nil }
        }
        let some = ["Drex intervals: 3 at 45s · 4 at 75s"]
        let t = Int(now.timeIntervalSince1970)
        func judged(_ seconds: Any, due: Int) -> [String: Any] {
            row("drex", with: ["due": t - 5 + due, "judgment": ["progress": "advancing", "seconds": seconds, "confidence": 0.5]])
        }
        // Four answers are reused. Their age does not change what Drex chose.
        let chosen = [row("drex", every: 75), row("drex", asked: 40, every: 45), row("drex", asked: 70, every: 75), row("drex", every: 45),
                      row("drex", asked: 30, every: 75), row("drex", every: 45), row("drex", asked: 12, every: 75)]
        for shift in 0..<chosen.count { checkMenu("spread, shift \(shift)", spread(Array(chosen[shift...] + chosen[..<shift])), some) }
        for wait in [1.0, 20, 50] { checkMenu("spread after \(wait) s", spread(chosen, after: wait), some) }
        checkMenu("every choice, shortest first", spread(choices.reversed().map { row("drex", every: $0) }),
                  ["Drex intervals: 1 at 15s · 1 at 30s · 1 at 45s · 1 at 75s", ": 1 at 120s · 1 at 195s · 1 at 315s"])
        checkMenu("tasks beyond the list limit count too", spread((0..<201).map { _ in row("drex", every: 15) }), ["Drex intervals: 201 at 15s"])

        // Each task shows its own choice beside the countdown. The choice stays while the countdown falls.
        func column(_ rows: [[String: Any]], after wait: Double = 0) -> [String] {
            look(rows).tasks.map { $0.checkSummary(now: now.addingTimeInterval(wait)) }
        }
        let pair = [row("drex", asked: 33, every: 75, with: ["run": "a"]), row("drex", every: 315, with: ["run": "b"])]
        checkMenu("own choices", column(pair), ["Drex chose 75s · in 42s", "Drex chose 315s · in 5m 10s"])
        checkMenu("own choices later", column(pair, after: 42), ["Drex chose 75s · due now", "Drex chose 315s · in 4m 28s"])
        let detail = look(pair).tasks.first?.explanation(TimeText(now: now)) ?? ""
        check("explanation has the choice: \(detail)", detail.contains("Interval Drex chose: 75 sec."))

        // Local rules chose these delays, or the row contradicts itself. None is a Drex choice.
        let adapter = "/opt/adapter"
        let never = [row("fallback", every: 45), row("rule", every: 15), row("deferred"), row("local", "local", every: 45),
                     row(adapter, adapter, every: 45), judged(45, due: 75), judged(75, due: 45), judged(50, due: 50), judged(0, due: 0)]
        for (index, row) in never.enumerated() {
            checkMenu("row \(index) is not a Drex choice", spread([row]), [])
            let task = look([row]).tasks.first
            check("row \(index) shows no choice", task != nil && task?.interval == nil && task?.checkSummary(now: now) == task?.nextCheck(now: now)
                && task?.explanation(TimeText(now: now)).contains("chose") == false)
            checkMenu("row \(index) beside Drex choices", spread(chosen + [row]), some)
        }
        for damaged: Any in [-45, Int.max, Int.min, 45.5, "45", NSNull()] {
            checkMenu("seconds \(damaged) is not counted", spread([judged(damaged, due: 45)]), [])
        }
        checkMenu("a stale report has no spread", spread([row("drex", seen: 100, asked: 100)]) + spread([]), [])

        // The cleanup count, with doubt about an old or partial check.
        func cleanup(_ waiting: Any, age: Int = 30, complete: Any = true) -> String? {
            let report: [String: Any] = ["now": 1_800_000_000 - age, "complete": complete, "visibleCount": waiting, "incidents": []]
            return assessCleanup(data: try! JSONSerialization.data(withJSONObject: report), now: now).badge
        }
        let badges: [(String, String?, String?)] = [
            ("nothing waiting", cleanup(0), nil), ("some waiting", cleanup(3), "3 waiting"), ("at the age limit", cleanup(3, age: 660), "3 waiting"),
            ("old", cleanup(3, age: 661), "3 waiting · out of date"), ("old and empty", cleanup(0, age: 661), "out of date"),
            ("partial", cleanup(1, complete: false), "1 waiting · check incomplete"), ("partial and empty", cleanup(0, complete: false), "check incomplete"),
            ("future", cleanup(3, age: -60), "unavailable"), ("negative", cleanup(-1), "unavailable"), ("wrong type", cleanup("3"), "unavailable"),
            ("no report", assessCleanup(data: nil, now: now).badge, nil), ("damaged", assessCleanup(data: Data("{".utf8), now: now).badge, "unavailable"),
        ]
        for (name, got, want) in badges { check("cleanup \(name): want \(want ?? "nil"), got \(got ?? "nil")", got == want) }
    }
}
