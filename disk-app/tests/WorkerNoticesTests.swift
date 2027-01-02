// Run: swiftc -parse-as-library -warnings-as-errors WorkerNotices.swift tests/WorkerNoticesTests.swift -o /tmp/notices && /tmp/notices
// The list of notifications about worker approvals, against a made-up notification center. Shows nothing.
import Foundation

private var passed = 0, failed = 0
private func check(_ label: String, _ ok: Bool, _ detail: Any = "") {
    if ok { passed += 1 } else { failed += 1; print("FAIL: \(label) \(detail)") }
}
private func id(_ n: Int) -> String { "approval-00000000-0000-4000-8000-00000000000\(n)" }
private func notice(_ n: Int, _ changes: [String: Any] = [:]) -> [String: Any] { ["id": id(n), "thread": "t", "text": "x"].merging(changes) { $1 } }
private func parse(_ show: Any, _ keep: Any) -> WorkerNotices? {
    WorkerNotices.parse(try! JSONSerialization.data(withJSONObject: ["show": show, "keep": keep]))
}

/// The same answers as macOS: an ID is on screen once, and it can refuse a new one.
private final class Center {
    var screen: [String], posts: [String] = [], withdrawn: [String] = [], refuses = false
    init(_ screen: [String] = []) { self.screen = screen }
    func apply(_ wanted: WorkerNotices?) async -> Bool {
        do {
            try await wanted!.apply(present: screen, withdraw: { old in
                self.withdrawn += old
                self.screen.removeAll(where: old.contains)
            }, post: { notice in
                if self.refuses { throw CocoaError(.featureUnsupported) }
                self.posts.append(notice.id)
                self.screen.append(notice.id)
            })
            return true
        } catch { return false }
    }
}

@main
struct WorkerNoticesTests {
    static func main() async {
        check("a list", parse([notice(1)], [id(1), id(2)])?.show == [.init(id: id(1), thread: "t", text: "x")])
        check("nothing to show", parse([Any](), [Any]())?.keep == [])
        for (label, show, keep) in [
            ("an ID of a disk alert", [notice(1, ["id": "6F9619FF-8B86-4D01-B42D-00CF4FC964FF"])], ["6F9619FF-8B86-4D01-B42D-00CF4FC964FF"]),
            ("an ID of a worktree notice", [Any](), ["cleanup-6F9619FF-8B86-4D01-B42D-00CF4FC964FF"]), ("an ID without a UUID", [Any](), ["approval-x"]),
            ("one that is not kept", [notice(1)], [id(2)]), ("the same one twice", [notice(1), notice(1)], [id(1)]),
            ("no text", [notice(1, ["text": ""])], [id(1)]), ("a long text", [notice(1, ["text": String(repeating: "x", count: 401)])], [id(1)]),
            ("a long title", [notice(1, ["thread": String(repeating: "x", count: 101)])], [id(1)]), ("a wrong type", [notice(1, ["text": 1])], [id(1)]),
            ("a wrong list", "x", [id(1)]),
        ] as [(String, Any, Any)] { check("\(label) is refused", parse(show, keep) == nil) }
        for text in ["", "{", "[]", "{}", "{\"show\":[]}"] { check("'\(text)' is refused", WorkerNotices.parse(Data(text.utf8)) == nil) }

        let other = ["6F9619FF-8B86-4D01-B42D-00CF4FC964FF", "cleanup-6F9619FF-8B86-4D01-B42D-00CF4FC964FF"]
        var center = Center(other + [id(3), id(4)])
        check("success", await center.apply(parse([notice(1)], [id(1), id(4)])))
        check("one new, one old, one kept", center.posts == [id(1)] && center.withdrawn == [id(3)] && Set(center.screen) == Set(other + [id(1), id(4)]), center.screen)
        check("a repeat succeeds", await center.apply(parse([notice(1)], [id(1), id(4)])))
        check("a repeat shows nothing again", center.posts == [id(1)] && center.withdrawn == [id(3)], center.posts)
        check("all clear", await center.apply(parse([Any](), [Any]())))
        check("only its own are withdrawn", center.screen == other, center.screen)
        center = Center([id(3)])
        center.refuses = true
        check("a refusal is a failure", await !center.apply(parse([notice(1)], [id(1)])))
        check("the old one goes even then", center.screen.isEmpty, center.screen)
        check("without a new one, a refusal does not matter", await center.apply(parse([Any](), [Any]())))
        print("Worker notices: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
