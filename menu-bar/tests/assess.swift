import Foundation

// Checks of assess() against reports in the worker monitor's own format.
private let now = Date(timeIntervalSince1970: 1_800_000_000)
private var passed = 0, failed = 0

private func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed += 1; print("FAIL: \(name)") }
}

/// One report row. `seen` and `asked` are ages in seconds. `with` replaces fields.
private func row(_ source: String, _ provider: String = "drex", seen: Int = 5, asked: Int = 5,
                 progress: String = "unknown", with changes: [String: Any] = [:]) -> [String: Any] {
    let t = Int(now.timeIntervalSince1970)
    return ["id": "t", "parent": "", "run": "r", "name": "审查 \"x\"", "code": "", "advice": "", "quiet": 1, "pending": 0,
            "process_matches": 0, "provider": provider, "model": "m", "source": source, "signal": "",
            "judgment": ["progress": progress, "seconds": 195, "confidence": 0.5],
            "observed": t - seen, "checked": t - asked, "due": t - asked + 195].merging(changes) { $1 }
}
private func json(_ rows: [[String: Any]]) -> Data { try! JSONSerialization.data(withJSONObject: rows) }
private func ago(_ seconds: Double) -> Date { now.addingTimeInterval(-seconds) }
private func look(_ rows: [[String: Any]], age: Double = 3, lastDrex: Date? = nil) -> Status {
    assess(data: json(rows), modified: ago(age), now: now, lastDrex: lastDrex)
}
/// The menu sections as "label: value" lines. The test time is 08:00:00 UTC.
private func menu(_ status: Status, at time: Date = now) -> [String] {
    status.sections(now: time, timeZone: .gmt, locale: Locale(identifier: "en_GB")).flatMap { section in
        ["# " + section.title] + section.lines.map { "\($0.label): \($0.value)" }
    }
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

        checkSections()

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

    static func checkSections() {
        let none = "Last Drex answer: None since this icon started"
        let t = Int(now.timeIntervalSince1970)
        let busy = look([
            row("drex", asked: 65, progress: "advancing", with: ["model": "drex-max-v2.5", "pending": 2, "due": t + 10]),
            row("drex", progress: "advancing", with: ["code": "quiet"]),
            row("drex", progress: "blocked", with: ["code": "investigate", "pending": 1]),
            row("drex", progress: "unknown"),
            row("drex", progress: "waiting", with: ["code": "quiet"]),
            row("fallback", asked: 35, with: ["code": "check_command", "pending": 1]),
            // Only Drex answers count as progress.
            row("rule", progress: "looping", with: ["code": "handoff", "pending": 3]),
        ])
        let busyMenu = [
            "# Decisions", "Drex model: drex-max-v2.5", "Last Drex answer: 07:59:55 (5 sec ago)",
            "Last Drex failure: 07:59:25 (35 sec ago)", "Next decision: 08:00:10 (in 10 sec)",
            "By source: 5 Drex, 1 fallback, 1 rule",
            "# Worker activity", "Drex progress: 2 advancing, 1 waiting, 1 blocked", ": 1 unclear", "Pending commands: 7",
            "Signals: 1 may be stuck", ": 1 done, commands still open", ": 1 command silent 2+ min", ": 2 quiet 3+ min",
        ]
        checkMenu("busy scan", menu(busy), busyMenu)
        check("summary", busy.summary(now: now, timeZone: .gmt, locale: Locale(identifier: "en_GB"))
            == "7 workers, last scan: 07:59:57 (3 sec ago)")
        check("an open menu moves a passed due time to due now",
              menu(busy, at: now.addingTimeInterval(10)).contains("Next decision: Due now"))

        checkMenu("fallback only", menu(look([row("fallback", progress: "advancing")])), [
            "# Decisions", "Drex model: m", none, "Last Drex failure: 07:59:55 (5 sec ago)",
            "Next decision: 08:03:10 (in 3 min)", "By source: 1 fallback",
            "# Worker activity", "Pending commands: None", "Signals: None",
        ])
        checkMenu("idle", menu(look([], lastDrex: ago(900))), [
            "# Decisions", "Drex model: Unknown while idle", "Last Drex answer: 07:45:00 (15 min ago)",
            "# Worker activity", "Pending commands: None", "Signals: None",
        ])
        check("local rules show no Drex model", !menu(look([row("local", "local")])).contains { $0.hasPrefix("Drex model") })
        check("a deferred worker is due now", menu(look([row("deferred"), row("drex")])).contains("Next decision: Due now"))
        for due in [t - 6, t + 311] {
            check("an impossible due time is not shown",
                  !menu(look([row("drex", with: ["due": due])])).contains { $0.hasPrefix("Next decision") })
        }

        // An old or copied report may keep the last answer time, but no current values.
        let rows = [row("drex", seen: 100, asked: 100, progress: "advancing", with: ["code": "quiet", "pending": 4])]
        for (name, status) in [("stale file", look(rows, age: 99)), ("old report with a new date", look(rows))] {
            checkMenu(name, menu(status), ["# Decisions", "Last Drex answer: 07:58:20 (1 min ago)"])
        }

        // Report text never reaches the menu. Only a short plain model name does.
        let bad = "LEAK\u{202E}\n$(id)"
        let hostile = look([row("drex", progress: bad, with: [
            "id": bad, "run": bad, "name": bad, "advice": bad, "signal": bad, "code": bad, "model": bad])])
        let shown = menu(hostile)
        check("hostile text is not shown", !(shown + [hostile.headline, hostile.summary(now: now)]).joined().contains("LEAK"))
        for line in ["Drex model: unrecognized name", "Drex progress: 1 unclear", "Signals: 1 other"] {
            check("hostile text becomes \(line)", shown.contains(line))
        }
        let longest = String(repeating: "a", count: 40)
        for (model, want) in [(longest, longest), (longest + "a", "unrecognized name"), ("", "unrecognized name"),
                              ("dréx", "unrecognized name"), ("a b", "unrecognized name")] {
            check("model \(model)", menu(look([row("drex", with: ["model": model])])).contains("Drex model: " + want))
        }

        for pending: Any in [-1, 1_000_001, Int.max, 1.5, "3", NSNull()] {
            let status = look([row("drex"), row("drex", with: ["pending": pending])])
            check("pending \(pending) is unavailable", status.health == .unavailable)
            checkMenu("pending \(pending)", menu(status), ["# Decisions", none])
        }
        check("the largest pending count is accepted", look([row("drex", with: ["pending": 1_000_000])]).pending == 1_000_000)
    }
}
