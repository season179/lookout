// Run: swiftc -parse-as-library -warnings-as-errors Recent.swift tests/RecentTests.swift -o /tmp/recent-tests && /tmp/recent-tests
// Uses real files and the real macOS event history. `--window START END` prints the live report instead.
import Foundation

@main
struct RecentTests {
    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.count == 4, arguments[1] == "--window", let start = Int64(arguments[2]), let end = Int64(arguments[3]) {
            let began = Date()
            print(recentFiles(start: start, end: end).map { String(decoding: $0, as: UTF8.self) } ?? "nil")
            print(String(format: "%.2f s", Date().timeIntervalSince(began)))
            return
        }
        var failures = 0
        func check(_ label: String, _ ok: Bool, _ detail: Any = "") {
            print(ok ? "ok: \(label)" : "FAIL: \(label) \(detail)")
            if !ok { failures += 1 }
        }

        let manager = FileManager.default
        let made = manager.temporaryDirectory.appendingPathComponent("lookout-recent-\(UUID().uuidString)").path
        try manager.createDirectory(atPath: made, withIntermediateDirectories: true)
        defer { try? manager.removeItem(atPath: made) }
        let resolved = realpath(made, nil)!
        let top = String(cString: resolved)
        free(resolved)
        let mb = 1 << 20
        func folder(_ name: String) throws { try manager.createDirectory(atPath: "\(top)/\(name)", withIntermediateDirectories: true) }
        func write(_ name: String, _ size: Int) throws { try Data(repeating: 7, count: size).write(to: URL(fileURLWithPath: "\(top)/\(name)")) }
        func now() -> Int64 { Int64(Date().timeIntervalSince1970) }

        for name in ["root/a/b/c/d", "root/old", "root/late", "root/gone", "root/Private", "root/link", "root/stage", "outside", "clean/x"] {
            try folder(name)
        }
        try write("root/old/before", 4 * mb)
        sleep(2)
        let start = now()
        try write("clean/x/file", mb)
        try write("root/a/b/c/d/one", 3 * mb)
        try manager.linkItem(atPath: "\(top)/root/a/b/c/d/one", toPath: "\(top)/root/link/same")
        let odd = "odd\n$(touch x)\u{202E}"
        try folder("root/\(odd)")
        try write("root/\(odd)/file", 2 * mb)
        try write("root/plain", mb)
        try write("root/late/file", mb)
        try write("root/gone/file", mb)
        try write("root/Private/secret", 5 * mb)
        try write("root/stage/inside", 6 * mb)
        try manager.moveItem(atPath: "\(top)/root/stage", toPath: "\(top)/root/moved")
        try write("outside/target", 7 * mb)
        try manager.createSymbolicLink(atPath: "\(top)/root/shortcut", withDestinationPath: "\(top)/outside")
        // A sparse file: 64 MB long, one small block allocated.
        try write("root/old/sparse", 1)
        truncate("\(top)/root/old/sparse", off_t(64 * mb))
        for i in 0..<12 {
            try folder("many/f\(i)")
            try write("many/f\(i)/file", (i + 1) * 65536)
        }
        sleep(1)
        let end = now()
        sleep(2)
        let late = try FileHandle(forWritingTo: URL(fileURLWithPath: "\(top)/root/late/file"))
        try late.seekToEnd()
        try late.write(contentsOf: Data(count: 4096))
        try late.close()
        try write("root/a/after", 4 * mb)
        try manager.removeItem(atPath: "\(top)/root/gone/file")

        func search(_ name: String, budget: Double = 5) -> RecentReport? {
            recentReport(roots: [RecentRoot(path: "\(top)/\(name)", label: "T", depth: 3, skipped: ["Private"])],
                         start: start, end: end, budget: budget)
        }
        let report = search("root")
        let sizes = Dictionary(uniqueKeysWithValues: (report?.groups ?? []).map { ($0.name, $0.bytes) })
        check("only new, present, allowed files count", sizes == [
            "T/moved": 6 * mb, "T/a/b/c": 3 * mb, "T/odd?$(touch x)?": 2 * mb, "T": mb, "T/old": 4096,
        ], sizes)
        check("largest group first", report?.groups.map(\.bytes) == [6 * mb, 3 * mb, 2 * mb, mb, 4096], report as Any)
        check("late write and skipped folder make it partial", report?.partial == true)
        check("a clean search is not partial", search("clean") == RecentReport(groups: [RecentGroup(name: "T/x", bytes: mb)], partial: false),
              search("clean") as Any)
        let many = search("many")
        check("ten largest groups", many?.groups.map(\.name) == (2..<12).reversed().map { "T/f\($0)" }, many as Any)
        check("no time left is partial, not empty success", search("root", budget: 0.000_001)?.partial == true)
        check("a missing root fails", search("absent") == nil)
        check("bad times fail", recentFiles(start: 0, end: 1) == nil && recentFiles(start: end, end: start - 1) == nil)

        let began = Date()
        let data = recentFiles(start: start, end: end)
        let live = data.flatMap { try? JSONDecoder().decode(RecentReport.self, from: $0) }
        check("the real folders give valid JSON", live != nil && live!.groups.count <= 10)
        check("the test files appear in the live report",
              live?.groups.contains { $0.name.hasPrefix("Temporary files/lookout-recent-") && $0.bytes >= mb } == true, live as Any)
        check("the live search keeps its budget", Date().timeIntervalSince(began) < 6)

        print(failures == 0 ? "PASS" : "\(failures) FAILED")
        try manager.removeItem(atPath: made)  // `exit` skips `defer`.
        exit(failures == 0 ? 0 : 1)
    }
}
