import Foundation

// Checks of assess() against reports in the worker monitor's own format.
private let now = Date(timeIntervalSince1970: 1_800_000_000)
private var passed = 0, failed = 0

private func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed += 1; print("FAIL: \(name)") }
}

/// One report row. `seen` and `asked` are ages in seconds.
private func row(_ source: String, _ provider: String = "drex", seen: Int = 5, asked: Int = 5) -> [String: Any] {
    let t = Int(now.timeIntervalSince1970)
    return ["id": "t", "parent": "", "run": "r", "name": "审查 \"x\"", "code": "", "advice": "", "quiet": 1, "pending": 0,
            "process_matches": 0, "provider": provider, "model": "m", "source": source, "signal": "",
            "judgment": ["progress": "unknown", "seconds": 195, "confidence": 0.5],
            "observed": t - seen, "checked": t - asked, "due": t - asked + 195]
}
private func json(_ rows: [[String: Any]]) -> Data { try! JSONSerialization.data(withJSONObject: rows) }
private func ago(_ seconds: Double) -> Date { now.addingTimeInterval(-seconds) }
private func look(_ rows: [[String: Any]], age: Double = 3, lastDrex: Date? = nil) -> Status {
    assess(data: json(rows), modified: ago(age), now: now, lastDrex: lastDrex)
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
}
