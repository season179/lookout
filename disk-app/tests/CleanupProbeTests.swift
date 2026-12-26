// Run: swiftc -parse-as-library -warnings-as-errors CleanupTypes.swift CleanupProbe.swift CleanupEvidence.swift tests/CleanupProbeTests.swift -o /tmp/cleanup-probe-tests && /tmp/cleanup-probe-tests
// Uses a temporary home and real SQLite files. `--volume` also mounts a temporary disk image and runs real background apps on it.
import Darwin
import Foundation
import SQLite3

private var failures = 0
private func check(_ label: String, _ ok: Bool, _ detail: Any = "") {
    print(ok ? "ok: \(label)" : "FAIL: \(label) \(detail)")
    if !ok { failures += 1 }
}

private let manager = FileManager.default

private struct Home {
    let path: String
    var log: String { path + "/.clove/logs/dev.clove.prs.log" }

    init() throws {
        let made = manager.temporaryDirectory.appendingPathComponent("lookout-cleanup-\(UUID().uuidString)").path
        try manager.createDirectory(atPath: made + "/.clove/logs", withIntermediateDirectories: true)
        path = realPath(made)!
    }

    func folder(_ name: String, repo: String = "app-1") -> String { "\(path)/.clove/repos/\(repo)/clones/\(name)" }

    func clone(_ name: String, repo: String = "app-1", id: String, mount: String, created: Int = 5, pending: Bool = false) throws {
        let folder = folder(name, repo: repo)
        try manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let meta: [String: Any] = ["name": name, "path": mount, "mount": mount, "created_at": created]
        try JSONSerialization.data(withJSONObject: meta).write(to: URL(fileURLWithPath: folder + "/meta.json"))
        try write(folder + "/id", id)
        if pending { try write(folder + "/remove-when-free.json", "{}") }
    }

    func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: path)) }

    func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: log))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    func probe(_ previous: CleanupCursor?, recheck: Set<String> = [], _ sources: CleanupSources = quiet) -> CleanupSample {
        probeCleanup(home: URL(fileURLWithPath: path), previousLog: previous, recheck: recheck, sources: sources)
    }
}

private let quiet = CleanupSources(mounts: { [:] }, users: { _ in [:] }, threads: { _ in [] }, containers: { _ in [] })

private func kept(_ name: String, _ path: String) -> String {
    "  ! auto-prune kept \(name): a shell, editor or dev server is using it; close it or pass --force: "
        + "diskutil eject \(path) failed (exit status: 1): Unmount of disk8 failed: at least one volume could not be unmounted\n"
}

@main
struct CleanupProbeTests {
    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.count > 1, arguments[1] == "--hold" { hold(Array(arguments.dropFirst(2))) }
        if arguments.count == 3, arguments[1] == "--threads" { print(workingThreads(arguments[2])?.sorted().joined(separator: ",") ?? "nil"); return }
        try inventory()
        try log()
        try logSplits()
        try activity()
        try paths()
        try threads()
        parsers()
        if arguments.contains("--volume") { try volume() }
        print(failures == 0 ? "Cleanup probe: all checks passed" : "Cleanup probe: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    static func inventory() throws {
        let home = try Home()
        defer { try? manager.removeItem(atPath: home.path) }
        check("inventory: no Clove data is a complete, empty list", { $0.complete && $0.observations.isEmpty }(home.probe(nil)))
        try home.clone("one", id: "aaaa", mount: "/v/one", pending: true)
        try home.clone("two", id: "bbbb", mount: "/v/two")
        try home.clone("one", repo: "app-2", id: "cccc", mount: "/v/other")
        try manager.createDirectory(atPath: home.folder("half-made"), withIntermediateDirectories: true)
        let first = home.probe(nil)
        check("inventory: every live clone is listed, in every repository", first.complete && first.observations.map(\.id) ==
            ["app-1/aaaa/5", "app-1/bbbb/5", "app-2/cccc/5"], first)
        check("inventory: only the request file makes a clone pending", first.observations.map(\.pending) == [true, false, false])

        try home.clone("one", id: "dddd", mount: "/v/one", created: 9)
        check("inventory: a new clone with an old name has a new ID", home.probe(nil).observations.first?.id == "app-1/dddd/9")

        // Costly checks run only for waiting clones, and see only their volumes.
        var asked: [[String]] = []
        var sources = quiet
        sources.mounts = { ["/": 1, "/v/one": 2, "/v/two": 3, "/v/other": 4] }
        sources.users = { asked.append($0.keys.sorted()); return [:] }
        _ = home.probe(nil, sources)
        _ = home.probe(nil, recheck: ["app-2/cccc/5"], sources)
        check("cost: only pending and rechecked volumes are inspected", asked == [["/v/one"], ["/v/one", "/v/other"]], asked)
        try manager.removeItem(atPath: home.folder("one") + "/remove-when-free.json")
        sources = CleanupSources(mounts: { fatalError() }, users: { _ in fatalError() }, threads: { _ in fatalError() }, containers: { _ in fatalError() })
        let idle = home.probe(nil, sources)
        check("cost: without a waiting clone, no source runs", idle.complete && idle.observations.allSatisfy { $0.activity == .unknown })

        // A clone whose path is a parent of the home must never select the home volume.
        try home.clone("wide", id: "eeee", mount: (home.path as NSString).deletingLastPathComponent, pending: true)
        asked = []
        sources = quiet
        sources.mounts = { ["/": 1, (home.path as NSString).deletingLastPathComponent: 1] }
        sources.users = { asked.append($0.keys.sorted()); return [:] }
        _ = home.probe(nil, sources)
        check("cost: the home volume is never inspected", asked.isEmpty, asked)

        // Clove finishes during the scan.
        sources = quiet
        sources.threads = { _ in try? manager.removeItem(atPath: home.folder("wide")); return [] }
        let ended = home.probe(nil, sources)
        check("inventory: a clone that ends during the scan is dropped", ended.complete && !ended.observations.contains { $0.name == "wide" })

        // The second read decides. Unreadable data never counts as a finished cleanup.
        let folder = home.folder("two"), marker = folder + "/remove-when-free.json"
        func during(_ change: @escaping () throws -> Void) throws -> (CleanupSample, CleanupObservation?) {
            try? manager.removeItem(atPath: folder)
            try home.clone("two", id: "bbbb", mount: "/v/two", pending: true)
            sources.threads = { _ in do { try change() } catch { check("inventory setup", false, error) }; return [] }
            let sample = home.probe(nil, sources)
            return (sample, sample.observations.first { $0.name == "two" })
        }
        var (sample, seen) = try during { try manager.removeItem(atPath: marker) }
        check("inventory: a request cancelled during the scan is not pending", sample.complete && seen?.pending == false, sample)
        for (label, change) in [("damaged", { try home.write(folder + "/meta.json", "{") }), ("lost", { try manager.removeItem(atPath: folder + "/id") })]
            as [(String, () throws -> Void)] {
            (sample, seen) = try during(change)
            check("inventory: metadata \(label) during the scan keeps the clone", !sample.complete && seen?.pending == true, sample)
        }
        sample = home.probe(nil)
        check("inventory: a request without an ID is not a finished cleanup", !sample.complete, sample)
        try manager.removeItem(atPath: marker)
        check("inventory: a known clone without an ID is not a finished cleanup",
              !home.probe(nil, recheck: ["app-1/bbbb/5"]).complete && home.probe(nil, recheck: ["app-2/cccc/5"]).complete)
        try home.clone("two", id: "bbbb", mount: "/v/two")
        for (label, make) in [("symlink", { try manager.createSymbolicLink(atPath: marker, withDestinationPath: folder + "/id") }),
                              ("folder", { try manager.createDirectory(atPath: marker, withIntermediateDirectories: false) })] as [(String, () throws -> Void)] {
            try make()
            sample = home.probe(nil)
            check("inventory: a \(label) is not a request", !sample.complete && !sample.observations.contains(where: \.pending), sample)
            try manager.removeItem(atPath: marker)
        }

        for (label, damage) in [("damaged metadata", { try home.write(home.folder("two") + "/meta.json", "{") }), ("a symlinked ID", {
            try home.clone("two", id: "bbbb", mount: "/v/two")
            try home.write(home.path + "/elsewhere", "bbbb")
            try manager.removeItem(atPath: home.folder("two") + "/id")
            try manager.createSymbolicLink(atPath: home.folder("two") + "/id", withDestinationPath: home.path + "/elsewhere")
        })] as [(String, () throws -> Void)] {
            try damage()
            let sample = home.probe(nil)
            check("inventory: \(label) makes the list incomplete", !sample.complete && !sample.observations.contains { $0.name == "two" }, sample)
        }
    }

    static func log() throws {
        let home = try Home()
        defer { try? manager.removeItem(atPath: home.path) }
        try home.clone("one", id: "aaaa", mount: "/v/one")
        try home.clone("one", repo: "app-2", id: "bbbb", mount: "/v/other")
        func failed(_ sample: CleanupSample) -> [String] { sample.observations.filter(\.failed).map(\.id) }

        let absent = home.probe(nil)
        try home.write(home.log, kept("one", "/v/one"))
        let fresh = home.probe(absent.log)
        check("log: a log created after the first scan is all new", failed(fresh) == ["app-1/aaaa/5"], fresh)
        let first = home.probe(nil)
        check("log: the first scan reports no old failure", first.complete && failed(first).isEmpty && first.log?.offset == fresh.log?.offset)
        check("log: an unchanged log reports nothing", failed(home.probe(first.log)).isEmpty)

        try home.append("  ! auto-prune kept one: uncommitted changes\n" + kept("one", "/v/one-more") + "  ! kept branch one: diskutil eject /v/one failed\n")
        let other = home.probe(first.log)
        check("log: other messages and longer paths do not match", failed(other).isEmpty, other)
        try home.append(kept("one", "/v/one") + "✓ auto-pruned two, one\n")
        let pruned = home.probe(other.log)
        check("log: a failure before a removal belongs to the old clone", failed(pruned).isEmpty, pruned)

        try home.write(home.log, kept("one", "/v/other"))
        check("log: a shorter or replaced log is read from its start", failed(home.probe(pruned.log)) == ["app-2/bbbb/5"])
        try manager.removeItem(atPath: home.log)
        try manager.createSymbolicLink(atPath: home.log, withDestinationPath: home.path + "/elsewhere")
        let linked = home.probe(first.log)
        check("log: a symlink is refused and keeps the cursor", !linked.complete && linked.log?.offset == first.log?.offset)
    }

    /// Any split of the log into writes gives each failure once, in the scan that sees its line end.
    static func logSplits() throws {
        let seed = UInt64(CommandLine.arguments.last ?? "") ?? UInt64.random(in: 1...UInt64.max)
        var state = seed
        func random(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(n))
        }
        for round in 0..<40 {
            let home = try Home()
            defer { try? manager.removeItem(atPath: home.path) }
            for name in ["a", "b"] { try home.clone(name, id: name, mount: "/v/\(name)") }
            try home.write(home.log, kept("a", "/v/a"))
            var text = Array((0..<8).map { _ in [kept("a", "/v/a"), kept("b", "/v/b"), "  ✓ unmount 1s\n", kept("c", "/v/ü")][random(4)] }.joined().utf8)
            var cursor = home.probe(nil).log, unread: [UInt8] = [], ok = true
            while !text.isEmpty {
                let size = min(text.count, 1 + random(500)), chunk = Array(text.prefix(size))
                text.removeFirst(size)
                let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: home.log))
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(chunk))
                try handle.close()
                unread += chunk
                let end = unread.lastIndex(of: 10).map { $0 + 1 } ?? 0
                let whole = String(decoding: unread[..<end], as: UTF8.self)
                unread.removeFirst(end)
                let sample = home.probe(cursor)
                cursor = sample.log
                for item in sample.observations where item.failed != whole.contains("kept \(item.name):") { ok = false }
            }
            if !ok { check("log: split writes, seed \(seed), round \(round)", false); return }
        }
        check("log: split writes report each failure once (seed \(seed))", true)

        let home = try Home()
        defer { try? manager.removeItem(atPath: home.path) }
        try home.clone("a", id: "a", mount: "/v/a")
        try home.write(home.log, "")
        var sample = home.probe(nil)
        try home.write(home.log, String(repeating: "x", count: 1_500_000) + "\n" + kept("a", "/v/a"))
        sample = home.probe(CleanupCursor(inode: sample.log!.inode, offset: 0))
        check("log: one scan reads at most 1 MB", sample.complete && sample.log?.offset == 1 << 20 && !sample.observations[0].failed, sample)
        check("log: the next scan continues", home.probe(sample.log).observations[0].failed)
    }

    /// Every combination of evidence, against the rules written out independently of the probe.
    static func activity() throws {
        let home = try Home()
        defer { try? manager.removeItem(atPath: home.path) }
        try home.clone("one", id: "aaaa", mount: "/v/One", pending: true)
        let helper = CleanupUser(pid: 7, app: "Helper", workingDirectory: true, shared: true)
        var watching = helper, editor = helper, tool = helper
        (watching.pid, watching.folders) = (8, 1)
        (editor.pid, editor.app, editor.shared) = (9, "Editor", false)
        var builder = tool
        (builder.pid, builder.app, builder.shared, builder.writing) = (11, "build", false, 1)
        (tool.pid, tool.app, tool.shared, tool.files) = (10, "server (in Editor)", false, 2)
        let users: [(String, [CleanupUser]?)] = [("no users", []), ("lsof failed", nil), ("helper", [helper]), ("helper with a folder", [watching]),
                                                 ("editor", [editor]), ("helper and tool", [tool, helper]),
                                                 ("writer", [helper, builder])]
        let threads: [(String, [String]?)] = [("no thread", []), ("T3 failed", nil), ("thread", ["/v/one/"]), ("thread below", ["/v/one/src"]),
                                              ("thread elsewhere", ["/v", "/v/one-two"])]
        let containers: [(String, [String]?)] = [("no container", []), ("Docker failed", nil), ("mount", ["/v/one"]), ("mount below", ["/V/One/db"]),
                                                 ("mount above", ["/v"]), ("mount elsewhere", ["/v/one2"])]
        var bad: [String] = []
        for (a, user) in users { for (b, thread) in threads { for (c, container) in containers {
            let sources = CleanupSources(mounts: { ["/v/One": 3] }, users: { _ in user.map { ["/v/One": $0] } }, threads: { _ in thread },
                                         containers: { _ in container?.map { CleanupMount(container: "db", source: $0) } })
            let seen = home.probe(nil, sources).observations[0]
            let expected: CleanupActivity
            if a == "writer" || ["thread", "thread below"].contains(b) || ["mount", "mount below"].contains(c) { expected = .active }
            else if [a, b, c].contains(where: { $0.hasSuffix("failed") }) { expected = .unknown }
            else if a == "helper" && c != "mount above" { expected = .likely }
            else { expected = .uncertain }
            if seen.activity != expected || seen.holders.map(\.pid) != (user ?? []).map(\.pid).sorted() || seen.detail.isEmpty {
                bad.append("\(a), \(b), \(c): \(seen.activity), expected \(expected)")
            }
        } } }
        check("activity: all \(users.count * threads.count * containers.count) evidence combinations", bad.isEmpty, bad)

        var sources = quiet
        sources.mounts = { nil }
        check("activity: an unreadable mount table is unknown", home.probe(nil, sources).observations[0].activity == .unknown)
        var calls: UInt32 = 0
        sources.mounts = { calls += 1; return ["/v/One": calls] }
        sources.users = { _ in ["/v/One": [helper]] }
        check("activity: a volume replaced during the check is unknown", home.probe(nil, sources).observations[0].activity == .unknown)
        check("activity: references are described without paths", tool.reference == "working directory, 2 open files" && watching.reference == "working directory, 1 open folder")
    }

    /// Many clones share the evidence of one scan. Each must get the text that a comparison of its own paths gives.
    static func paths() throws {
        let home = try Home()
        defer { try? manager.removeItem(atPath: home.path) }
        let quietText = "Found no T3 work or container mount here."
        let idle = "The volume of this folder is not mounted. " + quietText
        func t3(_ n: Int) -> String { "T3 has \(n == 1 ? "1 thread" : "\(n) threads") at work in this folder." }
        func scan(_ threads: [String]?, _ sources: [String]?) -> CleanupSample {
            var evidence = quiet
            evidence.threads = { _ in threads }
            evidence.containers = { _ in sources?.enumerated().map { CleanupMount(container: "c\($0)", source: $1) } }
            return home.probe(nil, evidence)
        }

        let mounts = ["/v/One", "/v/one-two", "/v/Caf\u{E9}", "/v/one/deep"]
        for (n, mount) in mounts.enumerated() { try home.clone("k\(n)", id: "k\(n)", mount: mount, pending: true) }
        let around = "Running containers mount a parent of this folder and may use it: "
        let inside = "Running containers mount this folder: "
        func unchecked(_ what: String) -> String { "Lookout could not check \(what). The folder may be in use." }
        let cases: [(String, [String]?, [String]?, [String])] = [
            ("empty evidence", [], [], [idle, idle, idle, idle]),
            ("missing threads", nil, [], Array(repeating: unchecked("T3 activity"), count: 4)),
            ("missing containers", [], nil, Array(repeating: unchecked("Docker containers"), count: 4)),
            ("both missing", nil, nil, Array(repeating: unchecked("T3 activity or Docker containers"), count: 4)),
            ("a missing source does not hide work", ["/V/ONE//src/"], nil,
             [t3(1), unchecked("Docker containers"), unchecked("Docker containers"), unchecked("Docker containers")]),
            ("case and both Unicode forms", ["/V/CAFE\u{301}/src", "/v/caf\u{E9}"], [], [idle, idle, t3(2), idle]),
            ("a parent thread is not work here", ["/v", "/", ""], [], [idle, idle, idle, idle]),
            ("mount direction", [], ["/v/one"], [inside + "c0.", idle, idle, around + "c0."]),
            ("a mount of the root is around every folder", [], ["/"], Array(repeating: around + "c0.", count: 4)),
        ]
        for (label, threads, sources, expected) in cases {
            let seen = scan(threads, sources)
            check("paths: \(label)", seen.complete && seen.observations.map(\.detail) == expected, seen.observations.map(\.detail))
        }

        // The second read of a clone can give another folder under the same ID.
        var moving = quiet
        moving.threads = { _ in try? home.clone("k0", id: "k0", mount: "/v/Moved", pending: true); return ["/v/moved/src"] }
        let moved = home.probe(nil, moving).observations[0]
        check("paths: the folder of the second read is compared", moved.path == "/v/Moved" && moved.detail == t3(1), moved)
        for n in mounts.indices { try manager.removeItem(atPath: home.folder("k\(n)")) }

        // Random paths, against a comparison that splits both paths each time.
        let seed = UInt64(CommandLine.arguments.last ?? "") ?? UInt64.random(in: 1...UInt64.max)
        var state = seed
        func random(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(n))
        }
        let words = ["a", "A", "ab", "\u{E9}", "E\u{301}", "\u{DF}", "\u{1E9E}", "ss", "\u{130}", "i", "\u{3A3}", "\u{3C3}", "\u{3C2}", "a b"]
        func path() -> String { (0..<(1 + random(3))).map { _ in ["/", "/", "//"][random(3)] + words[random(words.count)] }.joined() + ["", "/"][random(2)] }
        func within(_ folder: String, _ path: String) -> Bool {
            let (outer, inner) = (folder.lowercased().split(separator: "/"), path.lowercased().split(separator: "/"))
            return inner.count >= outer.count && zip(outer, inner).allSatisfy { $0 == $1 }
        }
        func listed(_ all: [String]) -> String {
            let names = Set(all).sorted()
            return names.prefix(5).joined(separator: ", ") + (names.count > 5 ? " and \(names.count - 5) more" : "") + "."
        }
        var active = 0, parents = 0
        for round in 0..<30 {
            let folders = (0..<8).map { _ in path() }, threads = (0..<random(12)).map { _ in path() }
            let sources = (0..<random(12)).map { _ in random(8) == 0 ? "/\u{301}a" : path() }
            for (n, folder) in folders.enumerated() { try home.clone("r\(n)", id: "r\(n)", mount: folder, pending: true) }
            let seen = scan(threads, sources).observations
            let expected = seen.map { item -> String in
                let folder = realPath(item.path) ?? item.path
                let working = threads.filter { within(folder, $0) }.count
                func containers(_ match: (String) -> Bool) -> [String] { sources.indices.filter { match(sources[$0]) }.map { "c\($0)" } }
                let below = containers { within(folder, $0) }, above = containers { within($0, folder) }
                if working > 0 || !below.isEmpty {
                    active += 1
                    return [working > 0 ? t3(working) : nil, below.isEmpty ? nil : inside + listed(below)].compactMap { $0 }.joined(separator: " ")
                }
                if !above.isEmpty { parents += 1 }
                return above.isEmpty ? idle : around + listed(above)
            }
            if seen.count != folders.count || seen.map(\.detail) != expected {
                check("paths: random paths, seed \(seed), round \(round)", false, (folders, threads, sources, seen.map(\.detail), expected)); return
            }
        }
        check("paths: random paths match in both directions (seed \(seed))", active > 0 && parents > 0, (active, parents))
    }

    static func threads() throws {
        let home = try Home()
        defer { try? manager.removeItem(atPath: home.path) }
        check("T3: not installed means no work", workingThreads(home.path) == [])
        let folder = home.path + "/.t3/userdata", file = folder + "/statev2.sqlite"
        try manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
        check("T3: a missing database is unknown", workingThreads(home.path) == nil)
        var database: OpaquePointer?
        sqlite3_open(file, &database)
        func run(_ sql: String) { check("T3 setup", sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database))) }
        run("PRAGMA journal_mode = WAL; CREATE TABLE projection_projects (project_id, workspace_root)")
        check("T3: an unfamiliar schema is unknown", workingThreads(home.path) == nil)
        run("""
            CREATE TABLE orchestration_v2_projection_threads (thread_id, project_id, deleted_at, payload_json);
            CREATE TABLE orchestration_v2_projection_runs (thread_id, status);
            CREATE TABLE orchestration_v2_projection_runtime_requests (thread_id, status);
            INSERT INTO projection_projects VALUES ('p', '/root');
            INSERT INTO orchestration_v2_projection_threads VALUES
              ('run', 'p', NULL, '{"worktreePath":"/w/run"}'), ('done', 'p', NULL, '{"worktreePath":"/w/done"}'),
              ('ask', 'p', NULL, '{"worktreePath":"/w/ask"}'), ('main', 'p', NULL, '{"worktreePath":null}'),
              ('new', 'p', NULL, '{"worktreePath":"/w/new"}'), ('gone', 'p', 'x', '{"worktreePath":"/w/gone"}');
            INSERT INTO orchestration_v2_projection_runs VALUES ('run', 'completed'), ('run', 'running'), ('done', 'completed'), ('done', 'failed'),
              ('ask', 'completed'), ('main', 'queued'), ('new', 'a-later-status'), ('gone', 'running');
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('ask', 'pending'), ('done', 'resolved');
            """)
        let expected: Set = ["/w/run", "/w/ask", "/root", "/w/new"]
        // Read from another process, as Lookout does. SQLite shares its log index and locks inside one process.
        func sums() -> Data? { runTool("/bin/sh", ["-c", #"cd "$1" && shasum -a 256 *"#, "sh", folder], seconds: 5)?.output }
        for state in ["open", "closed", "closed without a log"] {
            if state == "closed" { sqlite3_close(database) }
            if state == "closed without a log" { for end in ["-wal", "-shm"] { try? manager.removeItem(atPath: file + end) } }
            let before = sums(), result = runTool(Bundle.main.executablePath!, ["--threads", home.path], seconds: 10)
            let seen = String(decoding: result?.output ?? Data(), as: UTF8.self)
            check("T3: reads a database that is \(state)", seen == expected.sorted().joined(separator: ",") + "\n", seen)
            check("T3: reading changes no byte and no file, \(state)", before?.isEmpty == false && sums() == before)
        }
        try home.write(file, "not a database")
        check("T3: a damaged database is unknown", workingThreads(home.path) == nil)
    }

    static func parsers() {
        let rows = parseOpenFiles("p12\ncOrbStack Helper\nfcwd\na \ntDIR\nD0x100006f\nf5\nau\ntREG\np13\ncx\nfcwd\n")
        check("lsof: rows keep their process, type and volume", rows == [
            OpenFile(pid: 12, command: "OrbStack Helper", descriptor: "cwd", access: " ", type: "DIR", device: 0x100006f),
            OpenFile(pid: 12, command: "OrbStack Helper", descriptor: "5", access: "u", type: "REG"), OpenFile(pid: 13, command: "x", descriptor: "cwd")], rows as Any)
        for bad in ["fcwd\n", "pabc\n", "p1\nfcwd\nD12\n", "lsof: error\n"] { check("lsof: refuses \(bad.debugDescription)", parseOpenFiles(bad) == nil) }

        let containers = Data(#"""
            [{"Id":"0123456789abcdef","Names":["/db\n"],"Command":"secret","Mounts":[{"Type":"bind","Source":"/v/one"},
              {"Type":"volume","Name":"bound","Source":""},{"Type":"volume","Name":"plain"},{"Type":"tmpfs","Source":""}]},
             {"Id":"fedcba9876543210","Mounts":[{"Type":"bind","Source":"/v/two"}]}]
            """#.utf8)
        let volumes = Data(#"{"Volumes":[{"Name":"bound","Options":{"type":"none","o":"bind","device":"/v/three"}},{"Name":"plain","Options":null}]}"#.utf8)
        let mounts = parseContainerMounts(containers: containers, volumes: volumes)
        check("Docker: finds bind mounts and volumes that are bind mounts", mounts == [
            CleanupMount(container: "db?", source: "/v/one"), CleanupMount(container: "db?", source: "/v/three"),
            CleanupMount(container: "fedcba987654", source: "/v/two")], mounts as Any)
        for bad in [#"{"message":"no"}"#, #"[{"Id":"a"}]"#, #"[{"Id":"a","Mounts":[{"Type":"bind"}]}]"#, "["] {
            check("Docker: refuses \(bad)", parseContainerMounts(containers: Data(bad.utf8), volumes: volumes) == nil)
        }

        check("program: a version is not a name", programName("/h/.local/share/claude/versions/2.1.358") == "claude" && programName("/usr/bin/git") == "git")
        let nested = appBundle("/Applications/A.app/Contents/Frameworks/A Helper.app/Contents/MacOS/A Helper")
        check("program: the innermost app gives the name", nested?.name == "A Helper" && nested?.isMain == true)
        check("program: a tool inside an app is not the app", appBundle("/Applications/A.app/Contents/Resources/node")?.isMain == false && appBundle("/bin/zsh") == nil)
        let began = Date()
        check("tool: a slow tool is stopped", runTool("/bin/sleep", ["20"], seconds: 0.3) == nil && Date().timeIntervalSince(began) < 3)
        check("tool: too much output is refused", runTool("/usr/bin/yes", [], seconds: 5, limit: 100_000) == nil)
    }

    // MARK: Real processes on a real volume

    /// A background copy of this program. Its folder stays open until the parent test ends it.
    static func hold(_ arguments: [String]) -> Never {
        setsid()
        let descriptor = arguments.contains("--open") ? open(".", O_RDONLY)
            : arguments.contains("--write") ? open("output", O_WRONLY | O_CREAT, 0o600) : -1
        try? Data("\(getpid())".utf8).write(to: URL(fileURLWithPath: arguments[0]))
        sleep(60)
        exit(descriptor == -1 ? 0 : 1)
    }

    static func volume() throws {
        let home = try Home()
        defer { try? manager.removeItem(atPath: home.path) }
        let mount = home.path + "/volume", image = home.path + "/image.dmg"
        guard runTool("/usr/bin/hdiutil", ["create", "-quiet", "-size", "8m", "-fs", "APFS", "-volname", "LookoutTest", image], seconds: 60)?.status == 0,
              runTool("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount, image], seconds: 60)?.status == 0
        else { check("volume: setup", false); return }
        defer { check("volume: the test volume is removed", runTool("/usr/bin/hdiutil", ["detach", "-quiet", mount], seconds: 60)?.status == 0) }
        try home.clone("one", id: "aaaa", mount: mount, pending: true)
        var sources = CleanupSources.live
        (sources.threads, sources.containers) = ({ _ in [] }, { _ in [] })

        func app(_ name: String, background: Bool) throws -> String {
            let contents = "\(home.path)/\(name).app/Contents"
            try manager.createDirectory(atPath: contents + "/MacOS", withIntermediateDirectories: true)
            try manager.copyItem(atPath: realPath(Bundle.main.executablePath!)!, toPath: "\(contents)/MacOS/\(name)")
            let plist = try PropertyListSerialization.data(fromPropertyList: ["LSUIElement": background, "CFBundleIdentifier": "test.\(name)"], format: .xml, options: 0)
            try plist.write(to: URL(fileURLWithPath: contents + "/Info.plist"))
            return "\(contents)/MacOS/\(name)"
        }
        let service = try app("Service", background: true), editor = try app("Editor", background: false)
        /// Starts the app, by default without a parent, checks it, and ends only the process that wrote its own ID.
        func holding(_ program: String, _ extra: [String], parent: Bool = false, _ body: (CleanupObservation, Int) -> Void) {
            let note = home.path + "/pid-\(UUID().uuidString)"
            _ = Process.launchedProcess(launchPath: "/bin/sh", arguments: ["-c", parent ? #"(cd "$1" && shift && exec "$@" >/dev/null 2>&1) 2>/dev/null; :"#
                : #"cd "$1" && shift && ("$@" >/dev/null 2>&1 &)"#, "sh", mount, program, "--hold", note] + extra)
            for _ in 0..<100 where !manager.fileExists(atPath: note) { usleep(50_000) }
            usleep(100_000)
            guard let pid = (try? String(contentsOfFile: note, encoding: .utf8)).flatMap(Int.init) else { check("volume: \(program) started", false); return }
            body(home.probe(nil, sources).observations[0], pid)
            kill(pid_t(pid), SIGTERM)
            for _ in 0..<100 where kill(pid_t(pid), 0) == 0 { usleep(20_000) }
        }

        let empty = home.probe(nil, sources).observations[0]
        check("volume: without users there is no holder and no claim of idleness", empty.holders.isEmpty && empty.activity == .uncertain, empty)
        holding(service, []) { seen, pid in
            check("volume: a background app with only a working directory is likely incidental", seen.activity == .likely
                && seen.holders == [CleanupHolder(pid: pid, app: "Service", reference: "working directory")], seen)
        }
        holding(service, ["--open"]) { seen, _ in
            check("volume: a background app with an open folder is uncertain", seen.activity == .uncertain && seen.holders.map(\.reference) == ["working directory, 1 open folder"], seen)
        }
        holding(service, ["--project=" + mount]) { seen, _ in
            check("volume: a background app that was given the folder is uncertain", seen.activity == .uncertain && !seen.detail.contains("--project"), seen)
        }
        holding(service, [], parent: true) { seen, pid in
            check("volume: the helper of a running program is uncertain", seen.activity == .uncertain && seen.holders.map(\.pid) == [pid], seen)
        }
        holding(editor, ["--write"]) { seen, _ in
            check("volume: a file open for writing is active work", seen.activity == .active
                && seen.holders.map(\.reference) == ["working directory, 1 file open for writing"], seen)
        }
        holding(editor, []) { seen, _ in
            check("volume: a quiet editor is uncertain", seen.activity == .uncertain && seen.holders.map(\.app) == ["Editor"], seen)
        }
    }
}
