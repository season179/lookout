// Run: swiftc -parse-as-library -warnings-as-errors -D STEERING_TESTS Transport.swift Steering.swift TransportTests.swift -o /tmp/transport-tests && /tmp/transport-tests
// Uses a fake T3 server on 127.0.0.1 and a temporary keychain file. Never contacts T3 or the login keychain.
import CryptoKit
import Foundation
import SQLite3

private struct Request { let method: String, path: String, headers: [String: String], body: Data }
private struct Reply {
    var status = 200, headers = ["Content-Type": "application/json"], body = Data()
    var hold = 0.0 // Seconds to keep the connection open after the body.
    var truncate = false
    static func json(_ object: Any, status: Int = 200) -> Reply {
        Reply(status: status, body: try! JSONSerialization.data(withJSONObject: object))
    }
}

/// One request per connection. A nil reply closes the connection without an answer.
private final class Server: @unchecked Sendable {
    let port: UInt16
    private let listener = socket(AF_INET, SOCK_STREAM, 0), lock = NSLock(), handler: (Request) -> Reply?
    private var seen: [Request] = []
    var requests: [Request] { lock.withLock { seen } }
    var origin: String { "http://127.0.0.1:\(port)" }

    init(_ handler: @escaping (Request) -> Reply?) {
        self.handler = handler
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let fd = listener
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(bind(fd, $0, length) == 0 && listen(fd, 16) == 0 && getsockname(fd, $0, &length) == 0)
            }
        }
        port = address.sin_port.byteSwapped
        Thread.detachNewThread { [self] in
            while case let client = accept(fd, nil, nil), client >= 0 { Thread.detachNewThread { self.serve(client) } }
        }
    }
    func stop() { shutdown(listener, SHUT_RDWR); close(listener) }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var on: Int32 = 1, data = Data(), chunk = [UInt8](repeating: 0, count: 65_536)
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        var head: [String] = [], headers: [String: String] = [:], body = Data()
        while true {
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                head = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                for line in head.dropFirst() {
                    let pair = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    headers[pair[0].lowercased()] = pair.count > 1 ? pair[1] : ""
                }
                body = data[end.upperBound...]
                if body.count >= Int(headers["content-length"] ?? "0")! { break }
            }
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return }
            data.append(contentsOf: chunk.prefix(count))
        }
        let first = head[0].components(separatedBy: " ")
        let request = Request(method: first[0], path: first[1], headers: headers, body: Data(body))
        lock.withLock { seen.append(request) }
        guard let reply = handler(request) else { return }
        var text = "HTTP/1.1 \(reply.status) X\r\nConnection: close\r\n"
        for (name, value) in reply.headers { text += "\(name): \(value)\r\n" }
        if reply.truncate { text += "Content-Length: \(reply.body.count + 9)\r\n" }
        let bytes = [UInt8](Data((text + "\r\n").utf8) + reply.body)
        // Small pieces, so that lines and characters cross packet borders.
        for start in stride(from: 0, to: bytes.count, by: 97) {
            _ = Array(bytes[start..<min(start + 97, bytes.count)]).withUnsafeBytes { Darwin.send(client, $0.baseAddress, $0.count, 0) }
        }
        Thread.sleep(forTimeInterval: reply.hold)
    }
}

private func object(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }
private func result(_ request: Request, _ value: Any) -> Reply { .json(["jsonrpc": "2.0", "id": object(request.body)["id"]!, "result": value]) }
private func content(_ request: Request, _ value: [String: Any], isError: Bool = false) -> Reply {
    result(request, ["isError": isError, "structuredContent": value, "content": [Any]()])
}
/// The step of the exchange: an MCP method, a tool name, or DELETE.
private func step(_ request: Request) -> String {
    let message = object(request.body), method = message["method"] as? String ?? request.method
    return method == "tools/call" ? (message["params"] as! [String: Any])["name"] as! String : method
}
private func arguments(_ request: Request) -> [String: Any] {
    (object(request.body)["params"] as? [String: Any])?["arguments"] as? [String: Any] ?? [:]
}
/// A failed tool call as T3 0.1.18 answers it: one JSON text, without structured content.
private func failure(_ code: String, _ message: String) -> (Request) -> Reply? {
    let tag = "OrchestratorMcpFailure", text = try! JSONSerialization.data(withJSONObject: ["_tag": tag, "code": code, "message": message])
    return { result($0, ["_meta": ["website.effect/toolError": ["kind": "failure", "tag": tag]], "isError": true,
                         "content": [["type": "text", "text": String(decoding: text, as: UTF8.self)]]]) }
}
private func receipt(_ delivery: String, run: String = "r1", thread: String = "t1") -> [String: Any] {
    ["threadId": thread, "messageId": "m1", "runId": run, "status": "running", "delivery": delivery]
}

/// The result of `t3_thread_read` in the shape of T3 0.1.17. Active: t1 runs r1, with a newer queued run.
/// Idle: r1 is completed and its worker still runs. `changes` replaces fields of the thread; a nil value removes one.
private func threadPage(idle: Bool, runs: [(String, String)]? = nil, _ changes: [String: Any?] = [:]) -> [String: Any] {
    var thread: [String: Any] = [
        "threadId": "t1", "title": "x", "status": idle ? "waiting" : "running", "latestRunId": idle ? "r1" : "r2",
        "activeRunId": idle ? NSNull() : "r1", "parentThreadId": NSNull(), "runtimeMode": "auto", "interactionMode": "default",
        "pendingRequestCount": 0, "archived": false, "settled": false, "settledAt": NSNull(), "snoozed": false, "snoozedUntil": NSNull(),
    ]
    if idle { thread["pendingBackgroundTasks"] = [["taskId": "n1", "kind": "subagent", "childThreadId": "t2"]] }
    for (name, value) in changes { thread[name] = value }
    let list = runs ?? (idle ? [("r1", "completed"), ("r0", "failed")] : [("r2", "queued"), ("r1", "running"), ("r0", "completed")])
    return ["thread": thread, "recentRuns": list.enumerated().map { ["runId": $1.0, "ordinal": 9 - $0, "status": $1.1] as [String: Any] },
            "items": [Any](), "nextPosition": NSNull(), "hasMore": false]
}

/// The result of `t3_thread_read` for a worker on a linked machine, in the shape that T3 0.1.18 gives an outside client.
/// By default t2 runs r1 for the lead "lead" on "mac", and waits for one approval. Titles and text are canaries.
private func workerPage(_ items: [[String: Any]], requests: Int = 1, questions: [String]? = nil, runs: [(String, String)] = [("r1", "waiting")],
                        active: String? = "r1", earlier: Int? = nil, _ changes: [String: Any?] = [:]) -> [String: Any] {
    var thread: [String: Any] = [
        "threadId": "t2", "title": "CANARY", "status": "waiting", "latestRunId": runs.first?.0 ?? NSNull(), "activeRunId": active ?? NSNull(),
        "parentThreadId": NSNull(), "delegatedFrom": ["environmentId": "mac", "threadId": "lead", "title": "CANARY"],
        "pendingRequestCount": requests, "archived": false, "settled": false, "snoozed": false,
    ]
    if let questions { thread["pendingQuestionRequestIds"] = questions }
    for (name, value) in changes { thread[name] = value }
    var page: [String: Any] = ["thread": thread, "recentRuns": runs.enumerated().map { ["runId": $1.0, "ordinal": 9 - $0, "status": $1.1] as [String: Any] },
                               "items": items, "nextPosition": NSNull(), "hasMore": false]
    if let earlier { page["earlierPosition"] = earlier }
    return page
}
/// The page with T3's own run fields. Times are seconds after 07:17. A nil time is null, as in a run that did not start or end.
private func timed(_ page: [String: Any], latest: String, _ runs: [(id: String, status: String, started: Int?, completed: Int?)]) -> [String: Any] {
    func stamp(_ second: Int?) -> Any { second.map { "2026-12-31T07:17:\($0 < 10 ? "0" : "")\($0).378Z" } ?? NSNull() }
    var page = page, thread = page["thread"] as! [String: Any]
    thread["latestRunId"] = latest
    page["thread"] = thread
    page["recentRuns"] = runs.enumerated().map { ["runId": $1.id, "ordinal": 9 - $0, "status": $1.status, "requestedAt": stamp(0),
                                                  "startedAt": stamp($1.started), "completedAt": stamp($1.completed)] as [String: Any] }
    return page
}
private func item(_ id: String, _ type: String = "approval_request", _ status: String = "waiting", run: String = "r1", at second: Int = 0,
                  _ changes: [String: Any?] = [:]) -> [String: Any] {
    var item: [String: Any] = [
        "position": 1, "visibility": "local", "sourceThreadId": "t2", "itemId": id, "runId": run, "messageId": NSNull(), "createdBy": NSNull(),
        "type": type, "status": status, "title": "CANARY", "text": "C", "textTruncated": true, "nextTextOffset": 1,
        "updatedAt": "2026-12-31T07:17:\(second < 10 ? "0" : "")\(second).060Z",
    ]
    for (name, value) in changes { item[name] = value }
    return item
}

/// The same numbers in every run (SplitMix64).
private struct Dice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
        return z ^ z >> 31
    }
}

/// An error of a T3 tool as T3 0.1.18 sends it.
private func toolError(_ code: String, _ message: String) -> [String: Any] {
    let tag = "OrchestratorMcpFailure", text = try! JSONSerialization.data(withJSONObject: ["_tag": tag, "code": code, "message": message])
    return ["_meta": ["website.effect/toolError": ["kind": "failure", "tag": tag]], "content": [["type": "text", "text": String(decoding: text, as: UTF8.self)]], "isError": true]
}

/// A T3 with the thread of `threadPage`. `change` replaces the reply of a step.
private func fakeT3(idle: Bool = false, _ change: @escaping (String, Request) -> Reply?? = { _, _ in nil }) -> Server {
    Server { request in
        let name = step(request)
        if let changed = change(name, request) { return changed }
        switch name {
        case "initialize":
            var reply = result(request, ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "serverInfo": ["name": "T3 Code"]])
            reply.headers["Mcp-Session-Id"] = "s1"
            return reply
        case "notifications/initialized", "DELETE": return Reply(status: 202)
        case "t3_thread_read":
            return content(request, threadPage(idle: idle))
        case "t3_thread_send": return content(request, receipt(arguments(request)["mode"] as? String == "steer" ? "steered" : "started"))
        default: return Reply(status: 404)
        }
    }
}

@main
struct TransportTests {
    static func main() async throws {
        var failures = 0, passed = 0
        func check(_ label: String, _ ok: Bool, _ detail: Any = "") {
            if ok { passed += 1 } else { failures += 1; print("FAIL: \(label) \(detail)") }
        }
        /// Sends to a changed fake T3. Returns the outcome, its steps and its requests.
        func deliver(run: String? = "r1", message: String = "检查 \"x\"\u{2028}y", id: String = "q1",
                     _ change: @escaping (String, Request) -> Reply?? = { _, _ in nil }) async -> (String, [String], [Request]) {
            let server = fakeT3(idle: run == nil, change)
            defer { server.stop() }
            let outcome = await MCPClient(origin: server.origin, token: "tok").deliver(thread: "t1", run: run, after: nil, message: message, requestID: id)
            return (outcome, server.requests.map(step), server.requests)
        }
        func on(_ name: String, _ reply: @escaping (Request) -> Reply?) -> (String, Request) -> Reply?? {
            { $0 == name ? .some(reply($1)) : nil }
        }

        // The complete exchange.
        let (steered, steps, requests) = await deliver()
        check("steer", steered == "steered", steered)
        check("steer steps", steps == ["initialize", "notifications/initialized", "t3_thread_read", "t3_thread_send", "DELETE"], steps)
        check("path and login", requests.allSatisfy { $0.path == "/mcp" && $0.headers["authorization"] == "Bearer tok" })
        check("session", requests.map { $0.headers["mcp-session-id"] ?? "" } == ["", "s1", "s1", "s1", "s1"])
        check("version header", requests.map { $0.headers["mcp-protocol-version"] ?? "" } == [""] + Array(repeating: "2025-06-18", count: 4))
        let (stateless, statelessSteps, statelessRequests) = await deliver(on("initialize") { result($0, ["protocolVersion": "2025-11-25"]) })
        check("no session", stateless == "steered" && statelessSteps == steps.dropLast(), statelessSteps)
        check("version without session", statelessRequests.map { $0.headers["mcp-protocol-version"] ?? "" } == [""] + Array(repeating: "2025-11-25", count: 3)
              && statelessRequests.allSatisfy { $0.headers["mcp-session-id"] == nil })
        check("steer arguments", arguments(requests[3]) as? [String: String]
              == ["threadId": "t1", "message": "检查 \"x\"\u{2028}y", "mode": "steer", "clientRequestId": "q1"], arguments(requests[3]))
        let (notified, leadSteps, leadRequests) = await deliver(run: nil)
        check("lead", notified == "notified" && leadSteps == steps, leadSteps)
        check("lead mode", arguments(leadRequests[3])["mode"] as? String == "queue")
        for request in [requests[2], leadRequests[2]] {
            let read = arguments(request)
            check("read arguments", Set(read.keys) == ["threadId", "limit", "maxCharsPerItem", "runLimit"] && read["threadId"] as? String == "t1"
                  && read["runLimit"] as? Int == 50, read)
        }

        // Every receipt: only an exact match counts as delivered.
        for run in ["r1", nil] as [String?] {
            for delivery in ["started", "queued", "steered", "restarted", ""] {
                for reached in ["r1", "r9"] {
                    for thread in ["t1", "t9"] {
                        let (outcome, _, _) = await deliver(run: run, on("t3_thread_send") { content($0, receipt(delivery, run: reached, thread: thread)) })
                        var expected = "uncertain"
                        if thread == "t1", run != nil, delivery == "steered", reached == "r1" { expected = "steered" }
                        if thread == "t1", run == nil, ["started", "queued"].contains(delivery) { expected = "notified" }
                        check("receipt \(run ?? "lead") \(delivery) \(reached) \(thread)", outcome == expected, outcome)
                    }
                }
            }
        }

        // The check just before a send. A message may go out only in exactly the expected state.
        func checkRead(_ label: String, idle: Bool, _ page: [String: Any], _ expected: String) async {
            let (outcome, steps, _) = await deliver(run: idle ? nil : "r1", on("t3_thread_read") { content($0, page) })
            let sent = ["steered", "notified"].contains(expected)
            check("\(idle ? "idle" : "active") \(label)", outcome == expected && steps.contains("t3_thread_send") == sent, "\(outcome) \(steps)")
        }
        let statuses = ["queued", "preparing", "starting", "running", "waiting", "completed", "interrupted", "failed", "cancelled", "rolled_back", "new"]
        let ended = ["completed", "interrupted", "failed", "cancelled", "rolled_back"]
        for idle in [false, true] {
            let delivered = idle ? "notified" : "steered"
            for bits in 0..<32 {
                let on = (0..<5).map { bits >> $0 & 1 == 1 }
                let changes: [String: Any?] = ["archived": on[0], "settled": on[1], "snoozed": on[2], "pendingRequestCount": on[3] ? 2 : 0,
                                               "readOnly": on[4] ? true : nil]
                await checkRead("flags \(on)", idle: idle, threadPage(idle: idle, changes), bits == 0 ? delivered : "refused")
            }
            await checkRead("writable", idle: idle, threadPage(idle: idle, ["readOnly": false]), delivered)
            for status in statuses + ["idle"] {
                let ready = idle ? ["completed", "waiting"].contains(status) : status == "running"
                await checkRead("status \(status)", idle: idle, threadPage(idle: idle, ["status": status]), ready ? delivered : "refused")
            }
            for run in ["r1", "r9", nil] as [String?] {
                let ready = run == (idle ? nil : "r1")
                await checkRead("active run \(run ?? "none")", idle: idle, threadPage(idle: idle, ["activeRunId": run ?? NSNull()]), ready ? delivered : "refused")
            }
            // A missing or wrong field proves nothing, so nothing may go out.
            for name in ["threadId", "status", "activeRunId", "latestRunId", "pendingRequestCount", "archived", "settled", "snoozed"] {
                await checkRead("without \(name)", idle: idle, threadPage(idle: idle, [name: nil]), "unavailable")
                await checkRead("wrong \(name)", idle: idle, threadPage(idle: idle, [name: ["x"]]), "unavailable")
            }
            await checkRead("wrong readOnly", idle: idle, threadPage(idle: idle, ["readOnly": "no"]), "unavailable")
            await checkRead("another thread", idle: idle, threadPage(idle: idle, ["threadId": "t9"]), "unavailable")
            for name in ["thread", "recentRuns"] {
                var page = threadPage(idle: idle)
                page[name] = nil
                await checkRead("without \(name)", idle: idle, page, "unavailable")
                page[name] = "x"
                await checkRead("wrong \(name)", idle: idle, page, "unavailable")
            }
            for bad in [["runId": "r1"], ["status": "running"], ["runId": 1, "status": "running"]] as [[String: Any]] {
                var page = threadPage(idle: idle)
                page["recentRuns"] = page["recentRuns"] as! [[String: Any]] + [bad]
                await checkRead("wrong run \(bad)", idle: idle, page, "unavailable")
            }
        }
        for newest in statuses {
            for older in statuses {
                let page = threadPage(idle: true, runs: [("r1", newest), ("r0", older)])
                await checkRead("runs \(newest), \(older)", idle: true, page, newest == "completed" && ended.contains(older) ? "notified" : "refused")
            }
        }
        await checkRead("newer run", idle: true, threadPage(idle: true, ["latestRunId": "r2"]), "refused")
        await checkRead("no runs", idle: true, threadPage(idle: true, runs: [], ["latestRunId": NSNull()]), "refused")
        await checkRead("newer running run", idle: false, threadPage(idle: false, runs: [("r2", "running"), ("r1", "running")]), "refused")
        await checkRead("ended run", idle: false, threadPage(idle: false, runs: [("r1", "completed")]), "refused")

        // T3 cancels a queued turn itself, for example when a worker's question was answered first. An idle lead can still
        // hear if its earlier run outlived that turn and T3 agrees which run is the latest. Any other cancelled run is a stop.
        for status in statuses {
            for (started, ends) in [(nil, 20), (15, 20), (nil, nil)] as [(Int?, Int?)] {
                for older in statuses {
                    for end in [19, 20, 21, nil] as [Int?] {
                        for latest in ["r1", "r2"] {
                            let page = timed(threadPage(idle: true), latest: latest, [("r2", status, started, ends), ("r1", older, 1, end), ("r0", "completed", 0, 1)])
                            let withdrawn = status == "cancelled" && started == nil && ends == 20 && older != "queued" && end != 19
                            let ready = withdrawn ? latest == "r1" && older == "completed" : latest == "r2" && status == "completed" && ended.contains(older)
                            await checkRead("\(status) \(started ?? -1)-\(ends ?? -1) after \(older) until \(end ?? -1), latest \(latest)", idle: true, page, ready ? "notified" : "refused")
                        }
                    }
                }
            }
        }
        let withdrawnTwice = [("r3", "cancelled", nil, 12), ("r2", "cancelled", nil, 11), ("r1", "completed", 1, 30)] as [(String, String, Int?, Int?)]
        await checkRead("two withdrawn turns", idle: true, timed(threadPage(idle: true), latest: "r1", withdrawnTwice), "notified")
        await checkRead("a queued turn before a withdrawn one", idle: true, timed(threadPage(idle: true), latest: "r1",
            [("r3", "cancelled", nil, 12), ("r2", "queued", nil, nil), ("r1", "completed", 1, 30)]), "refused")
        await checkRead("a withdrawn turn", idle: false, timed(threadPage(idle: false), latest: "r1", [("r2", "cancelled", nil, 12), ("r1", "running", 1, nil)]), "steered")
        for name in ["startedAt", "completedAt"] {
            for wrong in [nil, "x"] as [Any?] {
                var page = timed(threadPage(idle: true), latest: "r1", [("r2", "cancelled", nil, 12), ("r1", "completed", 1, 30)])
                var runs = page["recentRuns"] as! [[String: Any]]
                runs[0][name] = wrong
                page["recentRuns"] = runs
                await checkRead("a cancelled turn, \(name) \(wrong ?? "missing")", idle: true, page, "refused")
            }
        }

        let schema = """
            CREATE TABLE orchestration_v2_projection_threads(thread_id, archived_at, deleted_at, payload_json);
            CREATE TABLE orchestration_v2_projection_runs(run_id, thread_id, ordinal, status, completed_at, payload_json);
            CREATE TABLE orchestration_v2_projection_provider_threads(provider_thread_id, thread_id, last_run_ordinal, updated_at, payload_json);
            CREATE TABLE orchestration_v2_projection_turn_items(thread_id, run_id, type, status, updated_at, payload_json);
            CREATE TABLE orchestration_v2_projection_messages(thread_id, role, created_at, payload_json);
            CREATE TABLE orchestration_v2_projection_subagents(thread_id, child_thread_id, subagent_id, origin, status, started_at, updated_at, payload_json);
            CREATE TABLE orchestration_v2_projection_runtime_requests(runtime_request_id, thread_id, status, created_at);
            """

        // The whole path of a signal about an idle lead's own command: a report, the real policy with its own read of T3's
        // database, and the real check of the live thread. The database always ends with r1, and has no open assignment. So
        // the live thread is the only one to know what T3 did after that read.
        // `records` changes the database before the sweep.
        func wake(_ page: [String: Any], records: String = "") async throws -> (String, [Request]) {
            let folder = FileManager.default.temporaryDirectory.appending(path: "transport-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let now = Int(Date().timeIntervalSince1970), database = folder.appending(path: "t3.sqlite").path, report = folder.appending(path: "latest.json")
            var db: OpaquePointer?
            sqlite3_open(database, &db)
            let made = sqlite3_exec(db, """
                \(schema)
                INSERT INTO orchestration_v2_projection_threads VALUES('t1',NULL,NULL,'{}');
                INSERT INTO orchestration_v2_projection_runs VALUES('r0','t1',1,'failed',NULL,'{}'),('r1','t1',2,'completed','2026-12-31T07:18:00.000Z','{"providerThreadId":"p1"}');
                INSERT INTO orchestration_v2_projection_turn_items VALUES('t1','r1','command_execution','running','2026-12-31T07:17:00.000Z','{}');
                \(records)
                """, nil, nil, nil)
            sqlite3_close(db)
            check("synthetic database", made == SQLITE_OK)
            try JSONEncoder().encode(State(last: now - 15)).write(to: folder.appending(path: "steering.json"))
            try JSONSerialization.data(withJSONObject: [["id": "t1", "parent": "", "run": "r1", "code": "lead_command", "signal": "lead_command", "advice": "x",
                                                         "quiet": 900, "pending": 1, "observed": now, "checked": now, "lead_wait": 1] as [String: Any]]).write(to: report)
            let server = fakeT3(idle: true, on("t3_thread_read") { content($0, page) })
            defer { server.stop() }
            try await Steering(folder: folder, database: database, now: { now }, send: { thread, run, after, message, id in
                await MCPClient(origin: server.origin, token: "tok").deliver(thread: thread, run: run, after: after, message: message, requestID: id)
            }, look: { _, _ in nil }).deliver()
            let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [[String: Any]]
            return (rows?.first?["delivery"] as? String ?? "none", server.requests)
        }
        func tasks(_ kinds: String...) -> [[String: Any]] { kinds.map { ["taskId": "n-\($0)", "kind": $0] } }
        let signIn: [String: Any] = ["taskId": "n-sign-in", "kind": "command", "awaited": true, "needsUserAction": true]
        let newer = [("r2", "completed"), ("r1", "completed"), ("r0", "failed")]
        let wakes: [(label: String, page: [String: Any], expected: String)] = [
            ("the open command", threadPage(idle: true, ["pendingBackgroundTasks": tasks("command")]), "notified"),
            ("other background work", threadPage(idle: true, ["pendingBackgroundTasks": tasks("command", "monitor", "background_task")]), "notified"),
            ("no list of background work", threadPage(idle: true, ["pendingBackgroundTasks": nil]), "notified"),
            ("no list in a completed thread", threadPage(idle: true, ["status": "completed", "pendingBackgroundTasks": nil]), "notified"),
            ("a newer turn that ended", threadPage(idle: true, runs: newer, ["status": "completed", "latestRunId": "r2", "pendingBackgroundTasks": nil]), "refused"),
            ("a newer turn that left a command", threadPage(idle: true, runs: newer, ["latestRunId": "r2", "pendingBackgroundTasks": tasks("command")]), "refused"),
            ("a pending subagent", threadPage(idle: true, ["pendingBackgroundTasks": tasks("subagent")]), "refused"),
            ("a subagent beside the command", threadPage(idle: true, ["pendingBackgroundTasks": tasks("command", "subagent")]), "refused"),
            ("work that waits for the user", threadPage(idle: true, ["pendingBackgroundTasks": [signIn]]), "refused"),
            ("the command beside work that waits for the user", threadPage(idle: true, ["pendingBackgroundTasks": tasks("command", "monitor") + [signIn]]), "refused"),
            ("work that no longer waits for the user", threadPage(idle: true, ["pendingBackgroundTasks": [signIn.merging(["needsUserAction": false]) { $1 }]]), "notified"),
        ] + ([NSNull(), "x", [1], [["taskId": "n1"]], [["taskId": "n1", "kind": 1]], [["taskId": "n1", "kind": "command", "needsUserAction": "x"]]] as [Any]).map { wrong in
            ("a damaged list \(wrong)", threadPage(idle: true, ["pendingBackgroundTasks": wrong]), "unavailable")
        }
        for (label, page, expected) in wakes {
            let (outcome, requests) = try await wake(page), steps = requests.map(step), sends = requests.filter { step($0) == "t3_thread_send" }.map(arguments)
            check("idle lead's command: \(label)", outcome == expected && steps.contains("t3_thread_read") && sends.count == (expected == "notified" ? 1 : 0), "\(outcome) \(steps)")
            check("idle lead's command: message for \(label)", sends.allSatisfy { $0["threadId"] as? String == "t1" && $0["mode"] as? String == "queue"
                && ($0["message"] as? String)?.hasPrefix("[Lookout]\nYour last turn ended with a command still open") == true }, sends)
            // Any other new turn is about a worker or an approval, so a later run or a pending subagent does not matter.
            await checkRead("other new turn, \(label)", idle: true, page, "notified")
        }
        // What only T3's database shows. T3 0.1.18 tells an outside client neither that work waits for the user, nor that a
        // secret or a link was requested. The live thread therefore looks ready in each case.
        func list(_ tasks: String) -> String {
            "INSERT INTO orchestration_v2_projection_provider_threads VALUES('p1','t1',2,'2026-12-31T07:18:00.000Z','{\"pendingBackgroundTasks\":[\(tasks)]}');"
        }
        func request(_ type: String, _ status: String, _ age: Int) -> String {
            "INSERT INTO orchestration_v2_projection_turn_items VALUES('t1','r1','\(type)','\(status)',strftime('%Y-%m-%dT%H:%M:%fZ','now','-\(age) seconds'),'{}');"
        }
        let plain = #"{"taskId":"b1","kind":"command","awaited":true}"#, forUser = #"{"taskId":"b2","kind":"command","awaited":true,"needsUserAction":true}"#
        let stored: [(label: String, records: String, expected: String)] = [
            ("an ordinary command in the list", list(plain), "notified"), ("work that waits for the user", list(forUser), "held"),
            ("the command beside work that waits for the user", list("\(plain),\(forUser)"), "held"),
        ] + ["secret_request", "link_request"].flatMap { type in [
            ("an open \(type)", request(type, "waiting", 950), "held"), ("a \(type) that closed a second ago", request(type, "completed", 1), "held"),
            ("a \(type) that closed before the quiet time", request(type, "completed", 950), "notified"),
        ] }
        for (label, records, expected) in stored {
            let (outcome, requests) = try await wake(threadPage(idle: true, ["pendingBackgroundTasks": tasks("command")]), records: records)
            check("idle lead's command, stored: \(label)", outcome == expected && requests.contains { step($0) == "t3_thread_send" } == (expected == "notified"), "\(outcome) \(requests.map(step))")
        }

        // Rejections before the send. Nothing may reach the send tool.
        let early: [(String, String, (String, Request) -> Reply??)] = [
            ("no access", "refused", on("t3_thread_read") { content($0, ["code": "capability_denied", "message": ""], isError: true) }),
            ("failed read", "unavailable", on("t3_thread_read") { content($0, ["code": "orchestration_error", "message": ""], isError: true) }),
            ("empty read", "unavailable", on("t3_thread_read") { result($0, ["content": [Any]()]) }),
            ("session ended", "unavailable", on("t3_thread_read") { _ in Reply(status: 404) }),
            ("expired login", "unavailable", on("initialize") { _ in .json(["error": "invalid_mcp_credential"], status: 401) }),
            ("unknown version", "unavailable", on("initialize") { result($0, ["protocolVersion": "2099-01-01"]) }),
            ("not T3", "unavailable", on("initialize") { _ in Reply(body: Data("<html>".utf8)) }),
        ]
        for (label, expected, change) in early {
            let (outcome, steps, _) = await deliver(change)
            check(label, outcome == expected && !steps.contains("t3_thread_send"), "\(outcome) \(steps)")
        }
        for (label, message, id) in [("blank message", " \n", "q1"), ("long message", String(repeating: "a", count: 120_001), "q1"), ("no request ID", "x", "")] {
            let (outcome, steps, _) = await deliver(message: message, id: id)
            check(label, outcome == "refused" && steps.isEmpty, "\(outcome) \(steps)")
        }

        // Failures of the send itself.
        func tool(_ code: String) -> (Request) -> Reply? { { content($0, ["code": code, "message": ""], isError: true) } }
        func rpc(_ code: Int) -> (Request) -> Reply? { { .json(["jsonrpc": "2.0", "id": object($0.body)["id"]!, "error": ["code": code, "message": ""]]) } }
        let late: [(String, String, (Request) -> Reply?)] = [
            ("open question", "refused", tool("thread_not_sendable")), ("above access", "refused", tool("capability_denied")),
            ("late failure", "uncertain", tool("orchestration_error")), ("new failure", "uncertain", tool("something_new")),
            ("unnamed failure", "uncertain", { result($0, ["isError": true, "content": [Any]()]) }),
            ("success marked as error", "uncertain", { content($0, receipt("steered"), isError: true) }),
            ("invalid parameters", "refused", rpc(-32602)), ("internal error", "uncertain", rpc(-32603)),
            ("login ended", "unavailable", { _ in Reply(status: 401) }), ("session ended", "refused", { _ in Reply(status: 404) }),
            ("server error", "uncertain", { _ in Reply(status: 500) }), ("dropped", "uncertain", { _ in nil }),
            ("cut reply", "uncertain", { var cut = content($0, receipt("steered")); cut.body.removeLast(5); cut.truncate = true; return cut }),
            ("answer to another request", "uncertain", { _ in .json(["jsonrpc": "2.0", "id": 99, "result": ["structuredContent": receipt("steered")]]) }),
        ]
        for (label, expected, reply) in late {
            let (outcome, _, _) = await deliver(on("t3_thread_send", reply))
            check(label, outcome == expected, outcome)
        }

        // T3 0.1.18 sends its errors as text with a mark, without structured content. Two of them mean that the login has less
        // access than the thread. T3 finds that out before it sends, or after the access changed during the call. Only the
        // first is certain. Everything else that is new or damaged may have been sent.
        func failure(_ code: String, _ message: String, _ change: @escaping ([String: Any]) -> [String: Any] = { $0 }) -> (Request) -> Reply? {
            { result($0, change(toolError(code, message))) }
        }
        let denial = #"Thread "t1" runs in full-access/default, above this caller's auto-accept-edits/default limit. For linked calls, this limit is also capped by the link's approved access. CANARY"#
        let linkDenial = #"Thread "t1" runs in full-access/default, above the environment link's approved auto access, not the caller's own mode. CANARY"#
        let raced = "Thread t1 now runs in full-access/default mode, above this caller's. Its user changed it while this call ran."
        let codes = ["runtime_mode_escalation_denied", "interaction_mode_escalation_denied"]
        var shapes: [(label: String, expected: String, reply: (Request) -> Reply?)] = codes.flatMap { code in [
            ("\(code) before the send", "denied", failure(code, denial)), ("\(code) of a link", "denied", failure(code, linkDenial)),
            ("\(code) during the send", "uncertain", failure(code, raced)),
            ("\(code) of another thread", "uncertain", failure(code, denial.replacingOccurrences(of: #""t1""#, with: #""t9""#))),
            ("\(code) of a longer thread ID", "uncertain", failure(code, denial.replacingOccurrences(of: #""t1""#, with: #""t1x""#))),
            ("\(code) with other text", "uncertain", failure(code, "x " + denial)), ("\(code) without text", "uncertain", failure(code, "")),
            ("\(code) without the mark", "uncertain", failure(code, denial) { $0.filter { $0.key != "_meta" } }),
            ("\(code) with another mark", "uncertain", failure(code, denial) { $0.merging(["_meta": ["website.effect/toolError": ["tag": "Other"]]]) { $1 } }),
            ("\(code) not as an error", "uncertain", failure(code, denial) { $0.merging(["isError": false]) { $1 } }),
            ("\(code) in two parts", "uncertain", failure(code, denial) { page in
                page.merging(["content": (page["content"] as! [Any]) + (page["content"] as! [Any])]) { $1 } }),
            ("\(code) as damaged text", "uncertain", failure(code, denial) { $0.merging(["content": [["type": "text", "text": "{"]]]) { $1 } }),
            ("\(code) in the old shape", "uncertain", { content($0, ["code": code, "message": denial], isError: true) }),
        ] }
        shapes += [("another code with that text", "uncertain", failure("something_new", denial)), ("a late failure", "uncertain", failure("orchestration_error", denial))]
        shapes += ["capability_denied", "invalid_request", "parent_not_active", "run_not_found", "thread_not_found", "thread_not_sendable"].map {
            ("\($0) in the new shape", "refused", failure($0, "CANARY"))
        }
        for run in ["r1", nil] as [String?] {
            for (label, expected, reply) in shapes {
                let (outcome, _, _) = await deliver(run: run, on("t3_thread_send", reply))
                check("\(run ?? "lead"): \(label)", outcome == expected, outcome)
            }
        }
        for code in codes + ["orchestration_error"] {
            let (outcome, steps, _) = await deliver(on("t3_thread_read", failure(code, denial)))
            check("\(code) at the read", outcome == "unavailable" && !steps.contains("t3_thread_send"), "\(outcome) \(steps)")
        }
        let (missing, _, _) = await deliver(on("t3_thread_read", failure("thread_not_found", "CANARY")))
        check("a missing thread in the new shape", missing == "refused", missing)

        // An event stream that stays open, with other messages before the answer.
        for newline in ["\n", "\r\n"] {
            let began = Date()
            let (outcome, _, _) = await deliver { _, request in
                guard let id = object(request.body)["id"], step(request) == "t3_thread_send" else { return nil }
                let answer = String(decoding: result(request, ["structuredContent": receipt("steered"), "isError": false]).body, as: UTF8.self)
                let cut = answer.index(after: answer.firstIndex(of: ",")!)
                let lines = [": ping", "", "event: message", #"data: {"jsonrpc":"2.0","method":"notifications/message","params":{"x":"\#u{2028}"}}"#, "",
                             #"data: {"jsonrpc":"2.0","id":\#(id),"method":"ping"}"#, "", "id: 7", "data: " + answer[..<cut], "data:" + answer[cut...], "", ""]
                return Reply(headers: ["Content-Type": "text/event-stream; charset=utf-8"], body: Data(lines.joined(separator: newline).utf8), hold: 4)
            }
            let took = Date().timeIntervalSince(began)
            check("event stream", outcome == "steered" && took < 2, "\(outcome) \(took)")
        }

        // The login never follows a redirect, and a stopped server is unavailable.
        let other = fakeT3()
        for name in ["initialize", "t3_thread_send"] {
            let (outcome, _, _) = await deliver(on(name) { _ in Reply(status: 307, headers: ["Location": other.origin + "/mcp"]) })
            check("redirect \(name)", outcome == (name == "initialize" ? "unavailable" : "uncertain") && other.requests.isEmpty, outcome)
        }
        other.stop()
        let stopped = await MCPClient(origin: other.origin, token: "tok").deliver(thread: "t1", run: "r1", after: nil, message: "x", requestID: "q1")
        check("stopped server", stopped == "unavailable", stopped)

        // The approvals of a worker on a linked machine. `pages` answers each read in turn, and then its last page repeats.
        // `questions` does the same for the exact list of open questions.
        let noon = 1_798_701_420 // 2026-12-31T07:17:00Z
        func look(_ pages: [[String: Any]], questions: [[String]] = [[]], runs: [String] = ["r1"], known: [String]? = nil, lead: String = "lead", home: String = "mac", again: Bool = false,
                  _ change: @escaping (String, Request) -> Reply?? = { _, _ in nil }) async -> (RemoteReading?, [String], [Request]) {
            final class Reads: @unchecked Sendable { var count = 0, lists = 0; let lock = NSLock() }
            let reads = Reads()
            let server = fakeT3 { name, request in
                if let changed = change(name, request) { return changed }
                if name == "t3_pending_request" {
                    let index = reads.lock.withLock { reads.lists += 1; return reads.lists - 1 }
                    return content(request, ["requestIds": questions[min(index, questions.count - 1)]])
                }
                guard name == "t3_thread_read" else { return nil }
                let index = reads.lock.withLock { reads.count += 1; return reads.count - 1 }
                return content(request, pages[min(index, pages.count - 1)])
            }
            defer { server.stop() }
            let found = await MCPClient(origin: server.origin, token: "tok").look(environment: "wsl", thread: "t2", home: home, lead: lead, runs: runs, known: known ?? runs, again: again)
            return (found, server.requests.map(step), server.requests)
        }
        func approvals(_ pages: [[String: Any]], questions: [[String]] = [[]], runs: [String] = ["r1"], lead: String = "lead", home: String = "mac",
                       _ change: @escaping (String, Request) -> Reply?? = { _, _ in nil }) async -> ([String: Int]?, [String], [Request]) {
            let (found, steps, requests) = await look(pages, questions: questions, runs: runs, lead: lead, home: home, change)
            return (found?.approvals, steps, requests)
        }
        func checkApprovals(_ label: String, _ pages: [[String: Any]], questions: [[String]] = [[]], runs: [String] = ["r1"], _ expected: [String: Int]?) async {
            let (found, steps, _) = await approvals(pages, questions: questions, runs: runs)
            check("linked: \(label)", found == expected && steps.allSatisfy { $0 != "t3_thread_send" }, "\(String(describing: found)) \(steps)")
        }
        let one = workerPage([item("a1", at: 5)])
        let (open, readSteps, reads) = await approvals([one])
        check("linked approval", open == ["a1": noon + 5], open ?? [:])
        check("linked steps", readSteps == ["initialize", "notifications/initialized", "t3_thread_read", "t3_pending_request", "t3_thread_read", "t3_pending_request", "DELETE"], readSteps)
        check("linked login", reads.allSatisfy { $0.path == "/mcp" && $0.headers["authorization"] == "Bearer tok" })
        for request in reads where step(request) == "t3_pending_request" {
            check("linked questions are only listed", arguments(request) as? [String: String] == ["action": "list", "environmentId": "wsl", "threadId": "t2"], arguments(request))
        }
        for (request, (limit, text)) in zip(reads.filter { step($0) == "t3_thread_read" }, [(40, 400), (100, 1)]) {
            let read = arguments(request)
            check("linked arguments", NSDictionary(dictionary: read) == ["environmentId": "wsl", "threadId": "t2", "view": "activity", "limit": limit,
                                                                         "maxCharsPerItem": text, "runLimit": 50], read)
        }
        let (idle, idleSteps, _) = await approvals([workerPage([item("a1", "approval_request", "completed")], requests: 0)])
        check("nothing pending takes one read", idle == [:] && idleSteps.filter { $0 == "t3_thread_read" }.count == 1, idleSteps)

        // A count alone proves no approval, and neither does an item alone.
        await checkApprovals("an open item without a request", [workerPage([item("a1")], requests: 0)], [:])
        await checkApprovals("a request without an item", [workerPage([item("c1", "command_execution", "running")])], [:])
        await checkApprovals("only a question", [workerPage([item("q1", "user_input_request")], questions: ["q"])], [:])
        await checkApprovals("a question that does not stop the worker", [workerPage([item("q1", "user_input_request")])], questions: [["q"]], [:])
        await checkApprovals("another kind of request", [workerPage([item("s1", "secret_request"), item("l1", "link_request")], requests: 2)], [:])
        await checkApprovals("a question beside an approval", [workerPage([item("a1"), item("q1", "user_input_request")], requests: 2, questions: ["q"])], questions: [["q"]], ["a1": noon])
        // An item proves nothing by itself: old questions hide no approval, and an old approval is not a question's request.
        let oldQuestion = item("q0", "user_input_request"), oldApproval = item("a0"), question = item("q1", "user_input_request")
        await checkApprovals("an old question and a newer approval", [workerPage([oldQuestion, item("a1", at: 3)])], ["a1": noon + 3])
        for listed in [["q"], nil] {
            await checkApprovals("an old question, an open one and an approval, listed \(listed ?? [])",
                                 [workerPage([oldQuestion, question, item("a1", at: 3)], requests: 2, questions: listed)], questions: [["q"]], ["a1": noon + 3])
        }
        await checkApprovals("an old approval and a question on an older page",
                             [workerPage([oldApproval], earlier: 9), workerPage([oldApproval], earlier: 9), workerPage([question])], questions: [["q"]], [:])
        await checkApprovals("an old approval, an open one and a question", [workerPage([oldApproval, question, item("a1", at: 3)], requests: 2)], questions: [["q"]], ["a1": noon + 3])
        await checkApprovals("more questions than requests", [workerPage([oldApproval])], questions: [["q", "p"]], [:])
        let (asking, askingSteps, _) = await approvals([workerPage([oldApproval])], questions: [["q"]])
        check("only questions take no more pages", asking == [:] && askingSteps.filter { $0 == "t3_thread_read" }.count == 1, askingSteps)
        // An approval cleared and a question opened between the reads, so the count is the same.
        await checkApprovals("a question replaced the approval", [one], questions: [[], ["q"]], nil)
        await checkApprovals("the questions changed", [workerPage([item("a1")], requests: 2)], questions: [["q"], ["p"]], nil)
        await checkApprovals("another request came between the reads", [one, workerPage([item("a1"), question], requests: 2)], nil)
        await checkApprovals("two approvals", [workerPage([item("a1", at: 1), item("a2", at: 2)], requests: 2)], ["a1": noon + 1, "a2": noon + 2])
        await checkApprovals("an item that outlived its request", [workerPage([item("a1"), item("a2")])], ["a2": noon])
        for status in ["pending", "running", "waiting", "completed", "cancelled", "failed", "interrupted", "new"] {
            await checkApprovals("item \(status)", [workerPage([item("a1", "approval_request", status)])], ["pending", "running", "waiting"].contains(status) ? ["a1": noon] : [:])
        }
        for (label, changes) in [("inherited", ["visibility": "inherited"]), ("synthetic", ["visibility": "synthetic"]), ("another thread's", ["sourceThreadId": "t9"]),
                                 ("an earlier run's", ["runId": "r0"]), ("no run's", ["runId": NSNull()])] as [(String, [String: Any?])] {
            await checkApprovals("\(label) approval", [workerPage([item("a1", "approval_request", "waiting", changes)])], [:])
        }
        await checkApprovals("a stopped run", [workerPage([item("a1"), item("i1", "run_interrupt_request", "completed")])], [:])
        await checkApprovals("an earlier stop", [workerPage([item("i1", "run_interrupt_request", "completed", run: "r0"), item("a1")])], ["a1": noon])

        // The active run must belong to an open assignment: its own run, or a later one of the same worker.
        for status in statuses {
            let active = ["preparing", "starting", "running", "waiting"].contains(status)
            await checkApprovals("run \(status)", [workerPage([item("a1")], runs: [("r1", status)])], active ? ["a1": noon] : [:])
        }
        let later = workerPage([item("a1", run: "r2")], runs: [("r3", "queued"), ("r2", "waiting"), ("r1", "completed")], active: "r2")
        // A turn that was cancelled in the queue leaves the run below it active. One that was cancelled later is a stop.
        func withdrawn(_ runs: [(id: String, status: String, started: Int?, completed: Int?)], active: String?) -> [String: Any] {
            timed(workerPage([item("a1")], active: active), latest: active ?? "r2", runs)
        }
        let working = ("r1", "waiting", 1, nil) as (String, String, Int?, Int?)
        await checkApprovals("a withdrawn turn above the run", [withdrawn([("r2", "cancelled", nil, 9), working], active: "r1")], ["a1": noon])
        await checkApprovals("withdrawn and queued turns above the run", [withdrawn([("r4", "queued", nil, nil), ("r3", "cancelled", nil, 9), ("r2", "cancelled", nil, 8), working], active: "r1")], ["a1": noon])
        await checkApprovals("only a withdrawn follow-up is open", [withdrawn([("r2", "cancelled", nil, 9), working], active: "r1")], runs: ["r2"], [:])
        await checkApprovals("a turn that started and was cancelled", [withdrawn([("r2", "cancelled", 5, 9), working], active: "r1")], [:])
        await checkApprovals("a turn cancelled after the run ended", [withdrawn([("r2", "cancelled", nil, 9), ("r1", "completed", 1, 8)], active: nil)], [:])
        await checkApprovals("a withdrawn turn and an ended run", [withdrawn([("r2", "cancelled", nil, 9), ("r1", "interrupted", 1, 9)], active: nil)], [:])
        await checkApprovals("a later run of the assignment", [later], ["a1": noon])
        await checkApprovals("a follow-up that started", [later], runs: ["r1", "r2"], ["a1": noon])
        await checkApprovals("a follow-up that is still queued", [later], runs: ["r3"], [:])
        await checkApprovals("an assignment without a run", [later], runs: [], ["a1": noon])
        await checkApprovals("an unknown run", [later], runs: ["r9"], nil)
        await checkApprovals("another active run", [workerPage([item("a1")], active: "r9")], nil)
        await checkApprovals("no active run", [workerPage([item("a1")], active: nil)], nil)
        await checkApprovals("no runs", [workerPage([item("a1")], runs: [])], [:])
        await checkApprovals("an archived worker", [workerPage([item("a1")], ["archived": true])], [:])

        // Whatever is missing or wrong leaves the approvals unknown. That is not the same as none.
        for name in ["threadId", "delegatedFrom", "archived", "pendingRequestCount", "activeRunId"] {
            await checkApprovals("without \(name)", [workerPage([item("a1")], [name: nil])], nil)
            await checkApprovals("wrong \(name)", [workerPage([item("a1")], [name: ["x"]])], nil)
        }
        await checkApprovals("wrong questions", [workerPage([item("a1")], ["pendingQuestionRequestIds": 1])], nil)
        for name in ["thread", "recentRuns", "items"] {
            for wrong in [nil, "x"] as [Any?] {
                var page = one
                page[name] = wrong
                await checkApprovals("page \(name) \(wrong ?? "missing")", [page], nil)
            }
        }
        for name in ["itemId", "type", "status", "visibility", "sourceThreadId", "updatedAt"] {
            await checkApprovals("item without \(name)", [workerPage([item("a1", "approval_request", "waiting", [name: nil])])], nil)
        }
        await checkApprovals("item with a damaged time", [workerPage([item("a1", "approval_request", "waiting", ["updatedAt": "x"])])], nil)
        for (label, lead, home) in [("another lead", "lead9", "mac"), ("another Mac", "lead", "mac9")] {
            let (found, _, _) = await approvals([one], lead: lead, home: home)
            check("linked: \(label)", found == nil, found ?? [:])
        }
        let broken: [(String, (String, Request) -> Reply??)] = [
            ("machine offline", on("t3_thread_read") { content($0, ["code": "orchestration_error", "message": ""], isError: true) }),
            ("thread missing", on("t3_thread_read") { content($0, ["code": "thread_not_found", "message": ""], isError: true) }),
            ("no access", on("t3_thread_read") { content($0, ["code": "capability_denied", "message": ""], isError: true) }),
            ("page marked as error", on("t3_thread_read") { content($0, one, isError: true) }),
            ("no list of questions", on("t3_pending_request") { content($0, ["code": "invalid_request", "message": ""], isError: true) }),
            ("a T3 without the list", on("t3_pending_request") { .json(["jsonrpc": "2.0", "id": object($0.body)["id"]!, "error": ["code": -32602, "message": ""]]) }),
            ("an empty list reply", on("t3_pending_request") { content($0, [:]) }), ("a damaged list", on("t3_pending_request") { content($0, ["requestIds": [1]]) }),
            ("a dropped list", on("t3_pending_request") { _ in nil }),
            ("expired login", on("initialize") { _ in Reply(status: 401) }), ("dropped", on("t3_thread_read") { _ in nil }),
        ]
        for (label, change) in broken {
            let (found, _, _) = await approvals([one], change)
            check("linked: \(label)", found == nil, found ?? [:])
        }

        // Older pages, up to six. Each one must describe the same worker in the same state.
        let work = item("c1", "command_execution", "running")
        for depth in 1...7 {
            let small = workerPage([work], earlier: 900)
            let pages = [small] + (1..<depth).map { workerPage([work], earlier: 900 - $0) } + [workerPage([item("a1"), work], earlier: 1)]
            let (found, steps, sent) = await approvals(pages)
            check("approval on page \(depth)", found == (depth <= 6 ? ["a1": noon] : nil), "\(String(describing: found)) \(steps)")
            check("page positions \(depth)", sent.filter { step($0) == "t3_thread_read" }.map { arguments($0)["beforePosition"] as? Int }
                  == [nil, nil] + (1..<min(depth, 6)).map { 900 - $0 }, steps)
        }
        await checkApprovals("the last page has none", [workerPage([work], earlier: 9), workerPage([work], earlier: 8), workerPage([work])], [:])
        await checkApprovals("one of two found in time", [workerPage([item("a1")], requests: 2, earlier: 9)], ["a1": noon])
        await checkApprovals("the run changed between pages", [workerPage([work], earlier: 9), workerPage([work], earlier: 8),
            workerPage([item("a1", run: "r2")], runs: [("r2", "waiting"), ("r1", "completed")], active: "r2")], nil)
        await checkApprovals("the approval cleared between pages", [workerPage([work], earlier: 9), workerPage([work], earlier: 8), workerPage([work], requests: 0)], [:])

        // The caller ran out of time. The read ends at once and still closes its session.
        let slow = fakeT3 { name, _ in name == "t3_thread_read" ? .some(Reply(headers: ["Content-Type": "text/event-stream"], hold: 5)) : nil }
        let began = Date()
        let reading = Task { await MCPClient(origin: slow.origin, token: "tok").look(environment: "wsl", thread: "t2", home: "mac", lead: "lead", runs: ["r1"], known: ["r1"], again: false) }
        try await Task.sleep(for: .milliseconds(300))
        reading.cancel()
        let cut = await reading.value
        check("linked: out of time", cut == nil && Date().timeIntervalSince(began) < 2 && slow.requests.map(step).last == "DELETE", slow.requests.map(step))
        slow.stop()

        // What the worker does, from the same first page. The command and its background task are as on 2 January 2027.
        func activity(_ page: [String: Any], runs: [String] = ["r1"], known: [String]? = nil) async -> RemoteActivity? { await look([page], runs: runs, known: known).0?.activity }
        func show(_ found: RemoteActivity?) -> String { found.map { "\($0)" } ?? "nothing" }
        func page(_ items: [[String: Any]] = [], _ runs: [(String, String)] = [("r1", "running")], tasks: [[String: Any]] = [], earlier: Int? = nil,
                  with changes: [String: Any?] = [:]) -> [String: Any] {
            let active = runs.first { ["preparing", "starting", "running", "waiting"].contains($0.1) }?.0
            return workerPage(items, requests: 0, runs: runs, active: active, earlier: earlier,
                              ["projectId": "p", "pendingBackgroundTasks": tasks.isEmpty ? nil : tasks].merging(changes) { $1 })
        }
        let long = "node%3At2%3Atool%3Acall_7f", waiting: [String: Any] = ["kind": "command", "taskId": "call_7f", "runId": "r1", "awaited": true]
        let stuck = item(long, "command_execution", "running", at: 26, ["commandInput": "CANARY command that T3 cut sho"])
        let talk = item("m1", "assistant_message", "completed", at: 50), point = item("p1", "checkpoint", "completed", at: 50)
        let (incident, incidentSteps, incidentReads) = await look([page([stuck, talk, point], [("r1", "completed")], tasks: [waiting])])
        check("activity: the incident", incident?.activity == RemoteActivity(project: "p", run: "r1", phase: .completed, items: [
            .init(id: long, run: "r1", position: 1, kind: .command, status: "running", updated: (noon + 26) * 1000 + 60),
            .init(id: "m1", run: "r1", position: 1, kind: .talk, status: "completed", updated: (noon + 50) * 1000 + 60),
        ], first: 1, last: 1, tasks: [.init(id: "call_7f", run: "r1", awaited: true)]), show(incident?.activity))
        check("activity: no extra request for it", incident?.approvals == [:] && incidentSteps == ["initialize", "notifications/initialized", "t3_thread_read", "DELETE"], incidentSteps)
        check("activity: one bounded page", incidentReads.filter { step($0) == "t3_thread_read" }.allSatisfy { arguments($0)["limit"] as? Int == 40 }, incidentSteps)

        // The state of the run. T3's fields must agree, or nothing is known. Approvals stand on their own.
        for status in statuses {
            for active in ["r1", nil] as [String?] {
                for latest in ["r1", "r0"] {
                    let found = await activity(page([], [("r1", status), ("r0", "completed")], with: ["activeRunId": active ?? NSNull(), "latestRunId": latest]))
                    let over = ended.contains(status), open = ["preparing", "starting", "running", "waiting"].contains(status)
                    let phase: RemoteActivity.Phase? = switch status {
                    case "queued", "preparing", "starting": .unstarted
                    case "running", "waiting": .active
                    case "completed": .completed
                    case "new": nil
                    default: .failed
                    }
                    let agrees = status == "queued" ? active == nil : over ? active == nil && latest == "r1" : open && active == "r1"
                    check("activity: run \(status), active \(active ?? "none"), latest \(latest)", found?.phase == (agrees ? phase : nil), show(found))
                    if let found { check("activity: stop \(status)", found.waits == (["interrupted", "cancelled", "rolled_back"].contains(status) ? .interrupted : nil), show(found)) }
                }
            }
        }
        typealias Turns = [(String, String)]
        let turns: [(label: String, runs: Turns, open: [String], run: String?, phase: RemoteActivity.Phase?, waits: Hold?)] = [
            ("a later run of the assignment", [("r2", "running"), ("r1", "completed")], ["r1"], "r2", .active, nil),
            ("a follow-up that is still queued", [("r2", "queued"), ("r1", "running")], ["r1", "r2"], "r1", .active, nil),
            ("only the queued follow-up is open", [("r2", "queued"), ("r1", "running")], ["r2"], "r1", .active, .newerRun),
            ("a follow-up that does not start", [("r2", "queued"), ("r1", "completed")], ["r2"], "r2", .unstarted, nil),
            ("the oldest queued run comes first", [("r3", "queued"), ("r2", "queued"), ("r1", "completed")], ["r2", "r3"], "r2", .unstarted, nil),
            ("somebody else's queued run", [("r2", "queued"), ("r1", "completed")], ["r1"], "r2", .unstarted, .newerRun),
            ("an assignment without a run", [("r1", "running")], [], "r1", .active, .unclear),
            ("an unknown run", [("r1", "running")], ["r9"], nil, nil, nil), ("no runs", [], ["r1"], nil, nil, nil),
        ]
        for (label, runs, open, run, phase, waits) in turns {
            let found = await activity(page([], runs), runs: open)
            check("activity: \(label)", found?.run == run && found?.phase == phase && found?.waits == waits, show(found))
        }
        // A follow-up without a run: `known` has the others. What the worker does must belong to one of those.
        let mixed: [(label: String, runs: Turns, tasks: [[String: Any]], run: String, phase: RemoteActivity.Phase, waits: Hold?)] = [
            ("the known run works", [("r1", "running")], [], "r1", .active, nil), ("the known run did not start", [("r1", "starting")], [], "r1", .unstarted, nil),
            ("the known run waits for a command", [("r1", "completed")], [waiting], "r1", .completed, nil),
            ("the known run ended, so the follow-up is next", [("r1", "completed")], [], "r1", .completed, .newerRun), ("the known run failed", [("r1", "failed")], [], "r1", .failed, .newerRun),
            ("a later run, maybe of the follow-up", [("r2", "running"), ("r1", "completed")], [], "r2", .active, .unclear),
            ("a queued run, maybe of the follow-up", [("r2", "queued"), ("r1", "completed")], [], "r2", .unstarted, .newerRun),
            ("a queued run behind the known one", [("r2", "queued"), ("r1", "running")], [], "r1", .active, nil),
        ]
        for (label, runs, tasks, run, phase, waits) in mixed {
            let found = await activity(page([], runs, tasks: tasks), runs: [], known: ["r1"])
            check("activity: a follow-up without a run, \(label)", found?.run == run && found?.phase == phase && found?.waits == waits, show(found))
        }
        let skipped = timed(page([], [("r1", "completed")]), latest: "r1", [("r2", "cancelled", nil, 9), ("r1", "completed", 1, 20)])
        let passed2 = await activity(skipped)
        check("activity: a withdrawn turn", passed2?.run == "r1" && passed2?.phase == .completed && passed2?.waits == nil, show(passed2))

        // Each reason to wait. The same item in an earlier run, or after it closed, is none.
        func call(_ name: String, _ status: String = "running", run: String = "r1", input: String = "{}", cut: Bool = false) -> [String: Any] {
            let text = #"{"toolName":"\#(name)","input":\#(input)"# + (cut ? "" : #","output":null}"#)
            return item("t-\(name)", "dynamic_tool", status, run: run, ["text": text, "textTruncated": cut])
        }
        func task(_ kind: String, _ changes: [String: Any] = [:]) -> [String: Any] { ["kind": kind, "taskId": "b1", "runId": "r1", "awaited": true].merging(changes) { $1 } }
        let userWait = #"{"taskIds":["b1"],"waiting":true,"needsUserAction":true}"#
        var reasons: [(label: String, page: [String: Any], waits: Hold?)] = [
            ("nothing", page(), nil), ("archived", page(with: ["archived": true]), .closed), ("snoozed", page(with: ["snoozed": true]), .closed), ("settled", page(with: ["settled": true]), .closed),
            ("settled after the run", page([], [("r1", "completed")], with: ["settled": true]), nil),
            ("settled after a failure", page([], [("r1", "failed")], with: ["settled": true]), nil),
            ("settled with a queued run", page([], [("r1", "queued"), ("r0", "completed")], with: ["settled": true]), .closed),
            ("settled with a command", page([], [("r1", "completed")], tasks: [waiting], with: ["settled": true]), .closed),
            ("a request", page(with: ["pendingRequestCount": 1]), .request), ("a wait for a thread", page(with: ["blockedOnThreadWait": true]), .delegates),
            ("a background command", page(tasks: [waiting]), nil), ("a background subagent", page(tasks: [waiting, task("subagent")]), .delegates),
            ("a monitor", page(tasks: [waiting, task("monitor")]), .monitor), ("other background work", page(tasks: [waiting, task("background_task")]), .otherWork),
            ("a new kind of work", page(tasks: [task("new")]), .otherWork), ("work for the user", page(tasks: [task("command", ["needsUserAction": true])]), .needsUser),
            ("a wait for the user", page([call("t3_background_wait", "completed", input: userWait)], tasks: [waiting]), .needsUser),
            ("a wait that T3 cut short", page([call("mcp__t3-code__t3_background_wait", "completed", input: "{", cut: true)], tasks: [waiting]), .needsUser),
            ("a wait for the user, then an ordinary one", page([call("t3_background_wait", "completed", input: userWait), call("t3-code.t3_background_wait", "completed")], tasks: [waiting]), nil),
            ("a wait for the user that is over", page([call("t3_background_wait", "completed", input: userWait)]), nil),
            ("a stopped run", page([item("i1", "run_interrupt_request", "completed")]), .interrupted), ("an earlier stop", page([item("i1", "run_interrupt_request", "completed", run: "r0")]), nil),
            ("an open subagent", page([item("s1", "subagent", "running")]), .delegates), ("a finished subagent", page([item("s1", "subagent", "completed")]), nil),
            ("an old request item", page([item("q1", "user_input_request")]), nil),
        ]
        for name in ["t3_thread_wait", "mcp__t3-code__delegate_task", "t3-code-direct.task_status", "wait_agent"] {
            reasons.append(("an open \(name)", page([call(name)]), .delegates))
            reasons.append(("a finished \(name)", page([call(name, "completed")]), nil))
            reasons.append(("an earlier \(name)", page([call(name, run: "r0")]), nil))
        }
        for type in ["secret_request", "link_request", "handoff_request", "feedback_request"] {
            reasons.append(("an open \(type)", page([item("s1", type)]), .needsUser))
            reasons.append(("a closed \(type)", page([item("s1", type, "completed")]), nil))
        }
        for (label, page, waits) in reasons {
            let found = await activity(page)
            check("activity: \(label)", found != nil && found?.waits == waits, show(found))
        }

        // Items: what counts as work, and a command only if T3 shows all of it.
        let kinds: [(type: String, kind: RemoteActivity.Kind?)] = [
            ("command_execution", .command), ("file_change", .work), ("file_search", .work), ("web_search", .work), ("compaction", .work), ("new", .work), ("assistant_message", .talk),
            ("reasoning", .talk), ("todo_list", .talk), ("user_message", .direction), ("checkpoint", nil), ("notification", nil), ("system_notice", nil), ("error", nil), ("handoff", nil),
        ]
        for (type, kind) in kinds {
            let found = await activity(page([item("x1", type, "completed", at: 7)]))
            check("activity: \(type)", found?.items.map(\.kind) == (kind.map { [$0] } ?? []), show(found))
        }
        for (name, kind) in [("t3-code.Run manage_task", .talk), ("read_file", .work), ("task_status_report", .work)] as [(String, RemoteActivity.Kind)] {
            let found = await activity(page([call(name, "completed")]))
            check("activity: \(name)", found?.items.map(\.kind) == [kind], show(found))
        }
        for (label, changes, command) in [
            ("a whole command", ["commandInput": "make", "textTruncated": false], "make"), ("a long output", ["commandInput": "make", "commandOutput": "CANARY"], "make"),
            ("a cut command", ["commandInput": "make"], nil), ("no command", ["textTruncated": false], nil),
        ] as [(String, [String: Any?], String?)] {
            let found = await activity(page([item("c1", "command_execution", "completed", changes)]))
            check("activity: \(label)", found?.items.map(\.command) == [command], show(found))
        }
        for changes in [["visibility": "inherited"], ["sourceThreadId": "t9"]] as [[String: Any?]] {
            let found = await activity(page([item("c1", "command_execution", "running", changes)]))
            check("activity: not this thread's item", found?.items.isEmpty == true, show(found))
        }
        for (label, items, earlier, whole) in [
            ("one page", [stuck], nil, true), ("more pages", [stuck], 9, false), ("an earlier run before it", [item("c0", "command_execution", "completed", run: "r0"), stuck], 9, false),
        ] as [(String, [[String: Any]], Int?, Bool)] {
            let found = await activity(page(items, [("r1", "running"), ("r0", "completed")], earlier: earlier))
            check("activity: \(label)", found?.complete == whole, show(found))
        }

        // A missing or wrong field hides the activity. It does not hide the approvals, which do not need it.
        for name in ["archived", "snoozed", "settled", "pendingRequestCount", "activeRunId", "threadId", "delegatedFrom"] {
            for wrong in [nil, ["x"]] as [Any?] {
                let found = await activity(page([stuck], with: [name: wrong]))
                check("activity: \(name) \(wrong ?? "missing")", found == nil, show(found))
            }
        }
        for wrong in [1, [1], [["kind": "command"]], [["taskId": "b1"]], [["kind": "command", "taskId": "b1", "awaited": "x"]]] as [Any] {
            let (found, _, _) = await look([page([stuck], with: ["pendingBackgroundTasks": wrong])])
            check("activity: a damaged list \(wrong)", found?.activity == nil && found?.approvals == [:], show(found?.activity))
        }
        for name in ["itemId", "position", "type", "status", "visibility", "sourceThreadId", "updatedAt"] {
            let (found, _, _) = await look([page([item("c1", "command_execution", "running", [name: nil])])])
            check("activity: an item without \(name)", found?.activity == nil && found?.approvals == [:], show(found?.activity))
        }
        let unnamed = await activity(page(tasks: [["kind": "command", "taskId": "b1"]], with: ["projectId": nil]))
        check("activity: a task without a run, no project", unnamed?.tasks == [.init(id: "b1", run: nil, awaited: false)] && unnamed?.project == "", show(unnamed))

        // The second look: no approvals, and up to three pages back. Then the newest page again, because only that one shows
        // what happened meanwhile. This thread answers as T3 does: a position is the place of an item among all items, and a
        // page also ends after a number of bytes. `sizes` has the items that fit, for each read.
        struct Thread { var items: [[String: Any]], runs = [("r1", "running")], tasks: [[String: Any]] = [], changes: [String: Any?] = [:] }
        func more(_ thread: Thread, _ sizes: [Int], runs: [String] = ["r1"], then: [Int: (inout Thread) -> Void] = [:]) async -> (found: RemoteActivity?, last: Thread, reads: [[String: Any]]) {
            final class Live: @unchecked Sendable { var thread: Thread, count = 0; let lock = NSLock(); init(_ thread: Thread) { self.thread = thread } }
            let live = Live(thread)
            let (found, steps, sent) = await look([], runs: runs, again: true) { name, request in
                guard name == "t3_thread_read" else { return nil }
                return live.lock.withLock {
                    then[live.count]?(&live.thread)
                    live.count += 1
                    let now = live.thread, all = now.items.enumerated().map { $1.merging(["position": $0]) { $1 } }, arguments = arguments(request)
                    let before = all.prefix(arguments["beforePosition"] as? Int ?? all.count)
                    let shown = before.suffix(min(arguments["limit"] as! Int, sizes[min(live.count, sizes.count) - 1]))
                    return content(request, page(Array(shown), now.runs, tasks: now.tasks, earlier: shown.count < before.count ? shown.startIndex : nil, with: now.changes))
                }
            }
            let reads = sent.filter { step($0) == "t3_thread_read" }.map(arguments)
            check("second look: only bounded reads", found?.approvals == nil && !steps.contains("t3_pending_request") && reads.count <= 4 && reads.allSatisfy { $0["limit"] as? Int == 100 }, steps)
            return (found?.activity, live.thread, reads)
        }
        func edits(_ range: ClosedRange<Int>) -> [[String: Any]] { range.map { item("f\($0)", "file_change", "completed", at: 30) } }
        func ids(_ found: RemoteActivity?) -> [String] { found?.items.map(\.id) ?? [] }
        func at(_ reads: [[String: Any]]) -> [Int?] { reads.map { $0["beforePosition"] as? Int } }

        // Pages of ten items. Two pages share one item, so the second page brings nine more.
        for (count, before, complete) in [(10, [nil], true), (11, [nil, 2, nil], true), (19, [nil, 10, nil], true), (20, [nil, 11, 2, nil], true),
                                          (28, [nil, 19, 10, nil], true), (29, [nil, 20, 11, nil], false)] as [(Int, [Int?], Bool)] {
            let whole = [stuck] + edits(1...count - 1), (found, _, reads) = await more(Thread(items: whole), [10])
            check("second look: \(count) items", found?.complete == complete && ids(found) == whole.suffix(28).map { $0["itemId"] as! String } && found?.last == count - 1
                  && found?.first == count - min(count, 28), show(found))
            check("second look: positions for \(count) items", at(reads) == before, reads)
        }

        // The same pages reach back into earlier runs. Their stops and waits are over, but a command can still be open.
        for (closing, now, before, complete) in [(14, 45, [nil, 11, nil], true), (14, 3, [nil], true), (60, 60, [nil, 72, 23, nil], true), (14, 200, [nil, 166, 117, nil], false)] as [(Int, Int, [Int?], Bool)] {
            let old = [stuck] + (1...closing).map { item("e\($0)", $0 % 7 == 3 ? "run_interrupt_request" : $0 % 2 == 0 ? "assistant_message" : "checkpoint", "completed", at: 30) }
            let new = (1...now).map { item("n\($0)", $0 % 2 == 0 ? "assistant_message" : "file_change", "completed", run: "r2", at: 40) }
            let (found, _, reads) = await more(Thread(items: old + new, runs: [("r2", "running"), ("r1", "completed")]), [50], runs: ["r1", "r2"])
            check("second look: \(now) items after an earlier run", found?.run == "r2" && found?.waits == nil && found?.complete == complete && at(reads) == before
                  && found?.items.contains { $0.id == long && $0.run == "r1" && $0.isOpen } == complete, "\(at(reads)) \(show(found))")
        }

        // What happens between the reads is in the answer.
        let fifteen = Thread(items: [stuck] + edits(1...14))
        let (moved, _, _) = await more(fifteen, [10], then: [2: { $0.runs = [("r1", "completed")] }])
        check("second look: the run ended between pages", moved?.phase == .completed && moved?.items.count == 15, show(moved))
        var counted = fifteen
        counted.tasks = [waiting]
        let (cleared, _, _) = await more(counted, [10], then: [2: { $0.tasks = [] }])
        check("second look: the background command ended between pages", cleared?.tasks.isEmpty == true, show(cleared))
        let (asked2, _, _) = await more(fifteen, [10], then: [2: { $0.changes["pendingRequestCount"] = 1 }])
        check("second look: a request came between pages", asked2?.waits == .request, show(asked2))
        for read in 0...2 {
            let (other, _, _) = await more(fifteen, [10], then: [read: { $0.changes["delegatedFrom"] = NSNull() }, read + 1: { $0.changes = [:] }])
            check("second look: another lead on page \(read)", other == nil, show(other))
        }
        let (fresh, _, _) = await more(fifteen, [10], then: [2: { $0.items[14] = item("f14", "command_execution", "failed", at: 50); $0.items += edits(15...15) }])
        check("second look: the newest page shows the latest state", fresh?.items.suffix(2).map(\.status) == ["failed", "completed"] && fresh?.items.count == 16, show(fresh))

        // A hundred items, with one that matters at place 50. New items or longer output move the start of the newest page past it.
        let stop = item("i50", "run_interrupt_request", "completed", at: 30), known = item("i50", "command_execution", "running", at: 30, ["commandInput": "pnpm check", "textTruncated": false])
        for (note, at, seen) in [("a stop", stop, { $0?.waits == .interrupted }), ("a command", known, { $0?.items.contains { $0.id == "i50" && $0.command == "pnpm check" } == true })] as [(String, [String: Any], (RemoteActivity?) -> Bool)] {
            let whole = Thread(items: [stuck] + edits(1...49) + [at] + edits(51...99))
            for grown in [0, 1, 2, 20, 49] {
                for sizes in [[50], [50, 50, 49 - grown / 2]] {
                    for read in [1, 2, 3] {
                        let (found, last, _) = await more(whole, sizes, then: [read: { $0.items += edits(100...100 + grown) }])
                        check("second look: \(note) at the edge, \(grown + 1) more before read \(read), \(sizes)", seen(found) && found?.complete == true && found?.items.count == last.items.count || grown == 49 && found == nil, show(found))
                    }
                }
            }
            // Without a shared item, something between two pages can be missing.
            let breaks: [(String, [Int], [Int: (inout Thread) -> Void])] = [
                ("more than a page is new", [50], [2: { $0.items += edits(100...160) }]),
                ("an older run got an item", [50], [1: { $0.items.insert(item("late", "file_change", "completed", at: 50), at: 20) }]),
                ("an older run got an item at the end", [50], [2: { $0.items.insert(item("late", "file_change", "completed", at: 50), at: 20) }]),
                ("the user took the last turn back", [50], [1: { $0.items.removeLast(60) }]),
                ("an item disappeared", [50], [2: { $0.items.remove(at: 20) }]),
                ("nothing is left", [50], [2: { $0.items = [] }]),
                // These cancel each other out before the next read, so only the two pages themselves show it.
                ("an item came and went", [50, 50, 49], [1: { $0.items.insert(item("late", "file_change", "completed", at: 50), at: 20) }, 2: { $0.items.remove(at: 20) }]),
                ("items went and came back", [50, 50, 49], [1: { $0.items.remove(at: 20); $0.items.removeLast(49) }, 2: { $0.items = whole.items }]),
            ]
            for (why, sizes, then) in breaks {
                let (found, _, _) = await more(whole, sizes, then: then)
                check("second look: \(note), \(why)", found == nil, show(found))
            }
        }

        // Any growth, any cuts: the answer is nothing, or every item of the final thread from some place on.
        var dice = Dice(state: 20_270_102), nothing = 0
        for round in 1...150 {
            let count = Int.random(in: 1...60, using: &dice), sizes = (0...4).map { _ in Int.random(in: 2...25, using: &dice) }
            func some(_ id: String) -> [String: Any] {
                [item(id, "file_change", "completed"), item(id, "checkpoint", "completed"), item(id, "assistant_message", "completed"), item(id, "command_execution", "running"),
                 item(id, "run_interrupt_request", "completed")][[0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 4].randomElement(using: &dice)!]
            }
            var then: [Int: (inout Thread) -> Void] = [:], grown = 0, mixed = false
            for read in 1...3 where Bool.random(using: &dice) {
                let new = (0..<Int.random(in: 0...6, using: &dice)).map { some("n\(read)-\($0)") }, late = Int.random(in: 0..<12, using: &dice), spot = Int.random(in: 0..<count, using: &dice)
                grown += new.count
                if late < 2 { mixed = true }
                then[read] = { thread in
                    thread.items += new
                    if late == 0 { thread.items.insert(item("late\(read)", "file_change", "completed"), at: spot) }
                    if late == 1 { thread.items.remove(at: min(spot, thread.items.count - 1)) }
                }
            }
            let (found, last, reads) = await more(Thread(items: (0..<count).map { some("s\($0)") }), sizes, then: then)
            let note = "second look, seed 20270102, round \(round)"
            guard let found else {
                // The last page must begin with an item that an earlier page showed.
                let size = sizes[reads.count - 1], shown = sizes.prefix(reads.count - 1).reduce(2 - reads.count, +)
                nothing += 1
                check("\(note): nothing without a reason", mixed || size <= grown || size > grown + shown, "\(count) \(sizes) \(grown) \(at(reads))")
                continue
            }
            let tail = last.items.enumerated().dropFirst(found.first), skipped = ["checkpoint"]
            let expected = tail.filter { !skipped.contains($0.element["type"] as! String) }
            check("\(note): a gap", found.last == last.items.count - 1 && found.items.map(\.id) == expected.map { $0.element["itemId"] as! String } && found.items.map(\.position) == expected.map(\.offset)
                  && found.complete == (found.first == 0) && (found.waits == .interrupted) == tail.contains { $0.element["type"] as! String == "run_interrupt_request" }, "\(count) \(sizes) \(at(reads)) \(show(found))")
        }
        check("second look: most rounds have an answer", (1..<75).contains(nothing), nothing)

        // The whole path on 2 January 2027: T3's answers as they were, the real reads, the real policy and the real send. The
        // worker's command hung at 07:38:26, and its turn ended at 07:38:50 to wait for it. The lead resumed by itself at 07:44:41.
        func moment(_ time: String) -> Int { Int(try! Date("2027-01-02T\(time)Z", strategy: .iso8601).timeIntervalSince1970) }
        func replay(from first: String = "07:37:05", to last: String = "07:53:00", older: Int = 0, followUp: Bool = false, turns: ((Int) -> [String: Any])? = nil, _ reply: @escaping (Request) -> Reply?) async throws -> (sends: [(at: Int, arguments: [String: Any])], reads: [String: Int], scans: Int, history: String) {
            final class Clock: @unchecked Sendable { var now = 0, sends: [(at: Int, arguments: [String: Any])] = [], reads: [String: Int] = [:]; let lock = NSLock() }
            let folder = FileManager.default.temporaryDirectory.appending(path: "transport-\(UUID().uuidString)"), clock = Clock()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let database = folder.appending(path: "t3.sqlite").path, state = folder.appending(path: "steering.json")
            var db: OpaquePointer?
            sqlite3_open(database, &db)
            defer { sqlite3_close(db) }
            func sql(_ text: String) { check("synthetic database", sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK) }
            sql("""
                \(schema)
                INSERT INTO orchestration_v2_projection_threads VALUES('t1',NULL,NULL,'{}');
                INSERT INTO orchestration_v2_projection_runs VALUES('r46','t1',46,'completed','2027-01-02T07:30:00.000Z','{}'),('r47','t1',47,'completed','2027-01-02T07:35:00.000Z','{}');
                INSERT INTO orchestration_v2_projection_subagents VALUES('t1',NULL,'node:task:0a1b2c3d','app_owned','running','2027-01-02T07:29:00.000Z','2027-01-02T07:29:00.000Z',
                  '{"status":"running","result":null,"remoteChild":{"environmentId":"wsl","threadId":"t2","runId":"r1","title":"CANARY"}}');
                """)
            if followUp {
                sql("""
                    INSERT INTO orchestration_v2_projection_subagents VALUES('t1',NULL,'node:task:4e5f6a7b','app_owned','pending',NULL,'2027-01-02T07:38:40.000Z',
                      '{"status":"pending","result":null,"remoteChild":{"environmentId":"wsl","threadId":"t2","runId":null,"title":"CANARY"}}');
                    """)
            }
            func stamp(_ time: String) -> [String: Any?] { ["updatedAt": "2027-01-02T\(time)Z"] }
            let edit = item("f65", "file_change", "completed", at: 0, stamp("07:38:20.100"))
            let hung = item("node%3At2%3Atool%3Acall_7f", "command_execution", "running", at: 0, stamp("07:38:26.621").merging(["commandInput": "CANARY long comm"]) { $1 })
            let failed = item("node%3At2%3Atool%3Acall_7f", "command_execution", "failed", at: 0, stamp("07:50:32.000").merging(["commandInput": "CANARY long comm"]) { $1 })
            let says = item("m67", "assistant_message", "completed", at: 0, stamp("07:38:49.000")), saved = item("p68", "checkpoint", "completed", at: 0, stamp("07:38:50.400"))
            let owner: [String: Any?] = ["delegatedFrom": ["environmentId": "mac", "threadId": "t1", "title": "CANARY"]]
            // The task and the steps before them, oldest first.
            let start = (0..<older).map { item("s\($0)", $0 == 0 ? "user_message" : "file_change", "completed", at: 0, stamp("07:3\($0 / 20):\(10 + $0 % 20 * 2).000")) }
            /// One page as T3 cuts it: the newest items before a position, up to the limit, and where the next older page starts.
            /// T3 also ends a page after about 30,000 bytes. That is after 50 items here.
            func cut(_ whole: [String: Any], _ arguments: [String: Any]) -> [String: Any] {
                var all = start + (whole["items"] as! [[String: Any]]), page = whole
                for index in all.indices { all[index]["position"] = index }
                let earlier = all.prefix(arguments["beforePosition"] as? Int ?? all.count), shown = earlier.suffix(min(arguments["limit"] as! Int, 50))
                page["items"] = Array(shown)
                if shown.count < earlier.count { page["earlierPosition"] = shown.startIndex }
                return page
            }
            func worker(_ now: Int) -> [String: Any] {
                if now < moment("07:38:26") { return page([edit], with: owner) }
                if now < moment("07:38:50") { return page([edit, hung], with: owner) }
                if now < moment("07:50:21") { return page([edit, hung, says, saved], [("r1", "completed")], tasks: [waiting], with: owner) }
                return page([edit, now < moment("07:50:32") ? hung : failed, says, saved, item("u69", "user_message", "completed", run: "r2", at: 0, stamp("07:50:21.000"))],
                            [("r2", "running"), ("r1", "completed")], with: owner)
            }
            let server = fakeT3 { name, request in
                clock.lock.withLock {
                    let arguments = arguments(request)
                    if name == "t3_thread_send" { clock.sends.append((clock.now, arguments)); return .some(reply(request)) }
                    guard name == "t3_thread_read" else { return nil }
                    clock.reads[arguments["threadId"] as? String ?? "", default: 0] += 1
                    if arguments["environmentId"] as? String == "wsl" { return content(request, cut(turns?(clock.now) ?? worker(clock.now), arguments)) }
                    let busy = clock.now >= moment("07:44:41"), turns = [("r47", "completed"), ("r46", "completed")]
                    return content(request, threadPage(idle: !busy, runs: busy ? [("r48", "running")] + turns : turns,
                                                       busy ? ["latestRunId": "r48", "activeRunId": "r48"] : ["latestRunId": "r47"]))
                }
            }
            defer { server.stop() }
            var scans = 0, resumed = false
            for now in stride(from: moment(first), to: moment(last), by: 15) {
                clock.lock.withLock { clock.now = now }
                if turns != nil, now == moment(first) {
                    sql("""
                        INSERT INTO orchestration_v2_projection_subagents VALUES('t1',NULL,'node:task:4e5f6a7b','app_owned','running','2027-01-02T07:29:00.000Z','2027-01-02T07:29:00.000Z',
                          '{"status":"running","result":null,"remoteChild":{"environmentId":"wsl","threadId":"t2","runId":"r2","title":"CANARY"}}');
                        """)
                }
                if !resumed, now >= moment("07:44:41") {
                    resumed = true
                    sql("INSERT INTO orchestration_v2_projection_runs VALUES('r48','t1',48,'running',NULL,'{\"startedAt\":\"2027-01-02T07:44:41.000Z\"}')")
                }
                try Data("[]".utf8).write(to: folder.appending(path: "latest.json"))
                try await Steering(folder: folder, database: database, now: { now }, send: { thread, run, after, message, id in
                    await MCPClient(origin: server.origin, token: "tok").deliver(thread: thread, run: run, after: after, message: message, requestID: id)
                }, look: { worker, again in
                    await MCPClient(origin: server.origin, token: "tok").look(environment: worker.environment, thread: worker.thread, home: "mac", lead: worker.lead, runs: worker.runs, known: worker.known, again: again)
                }).deliver()
                scans += 1
            }
            return (clock.sends, clock.reads, scans, String(decoding: try Data(contentsOf: state), as: UTF8.self))
        }
        let wake2 = try await replay { content($0, receipt("started", run: "r48")) }
        let woke = wake2.sends.first?.at ?? 0, told = wake2.sends.first?.arguments["message"] as? String ?? ""
        check("incident: one wake about 300 s after the turn ended", wake2.sends.count == 1 && (moment("07:43:50")...moment("07:44:10")).contains(woke), wake2.sends)
        check("incident: a new turn of the lead", wake2.sends.first?.arguments["threadId"] as? String == "t1" && wake2.sends.first?.arguments["mode"] as? String == "queue", wake2.sends)
        check("incident: the message", told.contains("- Worker 0a1b2c3d on a linked machine: turn ended to wait for a command in the background") && !told.contains("CANARY"), told)
        check("incident: one read for each scan, and one more before the wake", wake2.reads == ["t2": wake2.scans + 1, "t1": 1], wake2.reads)
        check("incident: nothing private in the history", wake2.history.contains("notified") && !wake2.history.contains("CANARY") && !wake2.history.contains("call_7f"), wake2.history)
        // The same with the 68 items that the thread had. The task is the first one, so only the second look finds it.
        for first in ["07:37:05", "07:38:00", "07:38:55"] {
            let paged = try await replay(from: first, older: 65) { content($0, receipt("started", run: "r48")) }
            let at = paged.sends.first?.at ?? 0
            check("incident with 68 items, first look at \(first): one wake", paged.sends.count == 1 && (moment("07:43:50")...moment("07:44:10")).contains(at), paged.sends)
            check("incident with 68 items: one second look with two pages", paged.reads == ["t2": paged.scans + 3, "t1": 1], paged.reads)
        }
        // A follow-up waited meanwhile, and T3 had no run for it yet.
        let queued2 = try await replay(older: 65, followUp: true) { content($0, receipt("started", run: "r48")) }
        check("incident with a follow-up that waits: one wake", queued2.sends.count == 1 && (moment("07:43:50")...moment("07:44:10")).contains(queued2.sends.first?.at ?? 0), queued2.sends)
        // The command hangs in the first run, and the lead hears about it. Then the worker closes that run with 14 items, and its next
        // run adds more and falls silent. T3's pages hold 50 items here, and the command is the first one.
        func nextRun(_ count: Int, _ type: String, ends: String? = nil, updated: String = "07:58:00", prints: String? = nil) -> (Int) -> [String: Any] {
            func stamp(_ time: String) -> [String: Any?] { ["updatedAt": "2027-01-02T\(time).000Z"] }
            return { now in
                let over = ends.map { now >= moment($0) } ?? false
                let hung = item(long, "command_execution", over ? "completed" : "running", at: 0, stamp(over ? updated : prints ?? "07:38:26"))
                let owner: [String: Any?] = ["delegatedFrom": ["environmentId": "mac", "threadId": "t1", "title": "CANARY"]]
                if now < moment("07:45:00") { return page([hung], with: owner) }
                let closing = (1...14).map { item("e\($0)", $0 % 2 == 0 ? "assistant_message" : "checkpoint", "completed", at: 0, stamp("07:45:00")) }
                let next = (1...count).map { item("n\($0)", type, "completed", run: "r2", at: 0, stamp("07:45:01")) }
                return page([hung] + closing + next, [("r2", "running"), ("r1", "completed")], with: owner)
            }
        }
        for (count, type, ends, updated, sends) in [
            (45, "file_change", nil, "", 1), (45, "assistant_message", nil, "", 1), (200, "assistant_message", nil, "", 1), (200, "file_change", nil, "", 2),
            (45, "file_change", "07:58:00", "07:58:00", 2), (45, "file_change", "07:58:00", "07:38:26", 2), (45, "assistant_message", "07:58:00", "07:20:00", 2), (3, "file_change", "07:58:00", "07:20:00", 2),
        ] as [(Int, String, String?, String, Int)] {
            let run = try await replay(from: "07:38:00", to: "08:10:00", turns: nextRun(count, type, ends: ends, updated: updated)) { content($0, receipt("steered", run: "r48")) }
            let note = "next run with \(count) \(type), the old command \(ends.map { _ in "ended, updated \(updated)" } ?? "open")", after = run.sends.dropFirst().first.map { $0.at - moment(ends ?? "07:45:00") }
            check("\(note): messages", run.sends.count == sends && (after.map { (300...615).contains($0) } ?? true), run.sends.map { $0.at - moment("07:45:00") })
            check("\(note): reads", run.reads["t2"]! - run.scans <= 4 * 10, "\(run.reads) \(run.scans)")
        }
        // T3's list of background tasks is all that shows the command, because 200 items hide it. Once the list is empty, it has ended.
        for (type, silent) in [("file_change", 300), ("assistant_message", 300)] {
            let open = nextRun(200, type), before = page([item(long, "command_execution", "running", at: 0, ["updatedAt": "2027-01-02T07:38:26.000Z"])], [("r1", "completed")], tasks: [waiting],
                                                         with: ["delegatedFrom": ["environmentId": "mac", "threadId": "t1", "title": "CANARY"]])
            let run = try await replay(from: "07:38:00", to: "08:20:00", turns: { now in
                var found = now < moment("07:45:00") ? before : open(now)
                if now >= moment("07:45:00"), now < moment("07:58:00") {
                    var thread = found["thread"] as! [String: Any]
                    thread["pendingBackgroundTasks"] = [waiting]
                    found["thread"] = thread
                }
                return found
            }) { content($0, receipt("steered", run: "r48")) }
            let after = run.sends.map { $0.at - moment("07:58:00") }
            check("a listed command behind 200 \(type)", after.count == 2 && after[0] < 0 && (silent...silent + 15).contains(after[1]), after)
        }
        // Lookout starts after the next run has hidden the command. It prints every minute until 08:00, or ends at 07:50:45.
        for prints in [true, false] {
            let run = try await replay(from: "07:46:00", to: "08:20:00", turns: { now in
                let last = prints ? min(now / 60 * 60, moment("08:00:00")) : moment("07:50:45"), time = String(format: "%02d:%02d:%02d", last / 3600 % 24, last / 60 % 60, last % 60)
                return nextRun(45, "file_change", ends: prints ? nil : "07:50:45", updated: time, prints: prints ? time : nil)(now)
            }) { content($0, receipt("steered", run: "r48")) }
            let after = run.sends.map { $0.at - moment(prints ? "08:00:00" : "07:50:45") }
            check("a command that Lookout never saw, prints \(prints)", after.count == 1 && (300...615).contains(after[0]), after)
        }
        // Lookout's login has less access than the lead. The history says so, and holds nothing of T3's text.
        let refusal = try await replay(failure("runtime_mode_escalation_denied", denial))
        check("incident: access denied, three tries", refusal.sends.count == 3 && zip(refusal.sends.dropFirst(), refusal.sends).allSatisfy { $0.at - $1.at == 120 }, refusal.sends.map(\.at))
        check("incident: access denied in the history", refusal.history.contains(#""outcome":"denied""#)
              && !refusal.history.contains("CANARY") && !refusal.history.contains("full-access"), refusal.history)
        // The access may have changed during the send, so the message may have arrived.
        let unclear = try await replay(failure("runtime_mode_escalation_denied", raced))
        check("incident: an unclear refusal is final", unclear.sends.count == 1 && unclear.history.contains(#""outcome":"uncertain""#), unclear.history)

        // Discovery trusts only the recorded process on the recorded port.
        let files = FileManager.default, home = files.temporaryDirectory.appendingPathComponent("transport-\(UUID().uuidString)")
        try files.createDirectory(at: home.appendingPathComponent(".t3/userdata"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }
        func origin(_ runtime: String) throws -> String? {
            try Data(runtime.utf8).write(to: home.appendingPathComponent(".t3/userdata/server-runtime.json"))
            return LocalT3.origin(home: home.path)
        }
        let live = fakeT3(), pid = getpid()
        defer { live.stop() }
        check("running T3", try origin(#"{"version":1,"pid":\#(pid),"port":\#(live.port),"origin":"http://example.com"}"#) == live.origin)
        for bad in [#"{"version":1,"pid":\#(getppid()),"port":\#(live.port)}"#, #"{"version":1,"pid":\#(pid),"port":\#(other.port)}"#,
                    #"{"version":2,"pid":\#(pid),"port":\#(live.port)}"#, #"{"version":1,"pid":\#(pid),"port":"\#(live.port)"}"#,
                    #"{"version":1,"pid":\#(pid),"port":99999}"#, "{"] {
            check("untrusted runtime \(bad)", try origin(bad) == nil)
        }
        check("no T3", LocalT3.origin(home: home.path + "/none") == nil)
        for (text, id) in [("mac-1\n", "mac-1"), (" \n", nil)] as [(String, String?)] {
            try Data(text.utf8).write(to: home.appendingPathComponent(".t3/userdata/environment-id"))
            check("this Mac's ID", LocalT3.environment(home: home.path) == id)
        }
        check("no ID", LocalT3.environment(home: home.path + "/none") == nil)

        // Keychain, in a temporary file.
        let keychain = home.appendingPathComponent("test.keychain-db").path
        let make = try Process.run(URL(fileURLWithPath: "/usr/bin/security"), arguments: ["create-keychain", "-p", "x", keychain])
        make.waitUntilExit()
        for token in ["first.tok_en-1", String(repeating: "aB3-_.~+/=", count: 200)] {
            try LocalT3.save(token, for: live.origin, keychain: keychain)
            check("saved login", LocalT3.token(for: live.origin, keychain: keychain) == token)
        }
        check("login of another address", LocalT3.token(for: "http://127.0.0.1:1", keychain: keychain) == nil)
        for bad in ["", "a\"b", "a b", "a\nb"] {
            check("unsafe token", (try? LocalT3.save(bad, for: live.origin, keychain: keychain)) == nil)
        }
        check("unsafe tokens changed nothing", LocalT3.token(for: live.origin, keychain: keychain)?.count == 2000)

        // The OAuth login. The closure plays the browser.
        func login(scope: String = "orchestration:read orchestration:operate", foreign: Bool = false, wait: TimeInterval = 5,
                   answers: @escaping ([String: String]) -> [String]) async -> (Result<String, Error>, [Request], [String: String]) {
            final class Box: @unchecked Sendable { var origin = "", page: [String: String] = [:] }
            let box = Box()
            func form(_ text: String) -> [String: String] {
                Dictionary(uniqueKeysWithValues: (URLComponents(string: "?" + text)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            }
            let server = Server { request in
                switch request.path {
                case "/.well-known/oauth-authorization-server":
                    let base = box.origin + "/oauth/mcp/"
                    return .json(["issuer": box.origin, "authorization_endpoint": base + "authorize", "registration_endpoint": base + "register",
                                  "token_endpoint": foreign ? "http://127.0.0.1:1/token" : base + "token"])
                case "/oauth/mcp/register": return .json(["client_id": "client.sig"])
                case "/oauth/mcp/token":
                    let sent = form(String(decoding: request.body, as: UTF8.self)), page = box.page
                    let proof = Data(SHA256.hash(data: Data(sent["code_verifier", default: ""].utf8))).base64EncodedString()
                        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                    let ok = proof == page["code_challenge"] && sent["code"] == "good&code" && sent["redirect_uri"] == page["redirect_uri"]
                        && sent["client_id"] == "client.sig" && sent["grant_type"] == "authorization_code" && sent["resource"] == box.origin + "/mcp"
                    return ok ? .json(["access_token": "issued", "token_type": "Bearer", "expires_in": 2_592_000, "scope": scope]) : .json(["error": "invalid_grant"], status: 400)
                default: return Reply(status: 404)
                }
            }
            defer { server.stop() }
            box.origin = server.origin
            let outcome: Result<String, Error>
            do {
                outcome = .success(try await authorize(origin: server.origin, wait: wait) { url in
                    box.page = form(url.query(percentEncoded: true) ?? "")
                    box.page["path"] = url.path
                    var page = box.page
                    page["issuer"] = server.origin
                    let urls = answers(page).compactMap(URL.init(string:))
                    Task { for url in urls { _ = try? await URLSession.shared.data(from: url) } }
                })
            } catch { outcome = .failure(error) }
            return (outcome, server.requests, box.page)
        }
        func back(_ page: [String: String], _ query: String, state: String? = nil, issuer: String? = nil) -> String {
            "\(page["redirect_uri"]!)?\(query)&state=\(state ?? page["state"]!)&iss=\((issuer ?? page["issuer"]!).addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)"
        }
        let (token, sent, page) = await login { page in
            [page["redirect_uri"]!.replacingOccurrences(of: "/callback", with: "/favicon.ico"), back(page, "code=forged", state: "wrong"),
             back(page, "code=forged", issuer: "http://127.0.0.1:1"), back(page, "code=good%26code")]
        }
        check("login", (try? token.get()) == "issued", token)
        check("approval page", page["path"] == "/oauth/mcp/authorize" && page["response_type"] == "code" && page["code_challenge_method"] == "S256", page)
        let client = object(sent.first { $0.path.hasSuffix("register") }?.body ?? Data())
        check("registration", client["redirect_uris"] as? [String] == [page["redirect_uri"]!] && client["token_endpoint_auth_method"] as? String == "none", client)
        let (_, _, next) = await login(wait: 0.2) { _ in [] }
        check("fresh secrets", page["state"]!.count == 43 && page["state"] != next["state"] && page["code_challenge"] != next["code_challenge"])
        for (label, outcome) in [
            ("denied", await login { [back($0, "error=access_denied")] }), ("forged only", await login(wait: 0.5) { [back($0, "code=good%26code", state: "x")] }),
            ("bad code", await login { [back($0, "code=other")] }), ("read-only", await login(scope: "orchestration:read") { [back($0, "code=good%26code")] }),
        ] {
            check(label, (try? outcome.0.get()) == nil, outcome.0)
        }
        let (foreign, asked, opened) = await login(foreign: true) { [back($0, "code=good%26code")] }
        check("foreign address", (try? foreign.get()) == nil && asked.count == 1 && opened.isEmpty, "\(asked.map(\.path)) \(opened)")

        // T3's own code for an unconfirmed send. It explains the outcome and never changes it.
        let receiptCodes: [(label: String, reply: (Request) -> Reply?, expected: String?)] = [
            ("0.1.18", failure("orchestration_error", "x"), "uncertain:orchestration_error"),
            ("0.1.17", { content($0, ["code": "orchestration_error", "message": ""], isError: true) }, "uncertain:orchestration_error"),
            ("no code", { result($0, ["isError": true, "content": [["type": "text", "text": "orchestration_error"]]]) }, "uncertain"),
            ("no content", { result($0, ["isError": true, "content": [Any]()]) }, "uncertain"),
            ("lost reply", { _ in nil }, "uncertain"), ("server error", { _ in Reply(status: 500) }, "uncertain"),
            ("another receipt", { content($0, receipt("steered", run: "r9")) }, "uncertain"),
            ("success", { content($0, receipt("steered")) }, "steered"),
        ]
        for (label, reply, expected) in receiptCodes {
            let server = fakeT3(on("t3_thread_send", reply)), client = MCPClient(origin: server.origin, token: "tok")
            let outcome = client.explained(await client.deliver(thread: "t1", run: "r1", after: nil, message: "x", requestID: "q1"))
            check("code: \(label)", outcome == expected, outcome)
            server.stop()
        }
        let readFails = fakeT3(on("t3_thread_read", failure("orchestration_error", "x"))), reader = MCPClient(origin: readFails.origin, token: "tok")
        let unread = reader.explained(await reader.deliver(thread: "t1", run: "r1", after: nil, message: "x", requestID: "q1"))
        check("code: a certain failure has none", unread == "unavailable", unread)
        readFails.stop()

        // The program that stands in for Lookout.app. It keeps its arguments and input, and then does what `body` says.
        let scratch = FileManager.default.temporaryDirectory.appending(path: "mac-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        func app(_ body: String) throws -> URL {
            let file = scratch.appending(path: "app-\(UUID().uuidString)")
            try "#!/bin/bash\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file
        }
        let log = scratch.appending(path: "log").path, keeps = "echo \"$#:$*\" >> '\(log)'; cat >> '\(log)'; echo >> '\(log)'"
        func logged() -> [String] {
            defer { try? FileManager.default.removeItem(atPath: log) }
            return ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let notice = MacNotice(id: "approval-1", thread: "检查 \"x\"", text: "y")
        check("app: shown", MacAlert.show([notice], keep: ["approval-1", "approval-2"], app: try app(keeps)))
        let lines = logged(), wanted = object(Data((lines.last ?? "").utf8))
        check("app: arguments", lines.first == "1:--worker-notices" && lines.count == 2, lines)
        check("app: input", wanted["show"] as? [[String: String]] == [["id": "approval-1", "thread": "检查 \"x\"", "text": "y"]]
              && wanted["keep"] as? [String] == ["approval-1", "approval-2"], wanted)
        // An app of an older version refuses the option at once. Its closed input must not end this process.
        let many = (0..<20_000).map { "approval-\($0)" }
        for (label, body) in [("refuses", "exit 64"), ("ends without reading", "exec <&-; exit 1"), ("crashes", "kill -9 $$")] {
            check("app: \(label)", !MacAlert.show([notice], keep: many, app: try app(body)))
        }
        check("app: missing", !MacAlert.show([notice], keep: [], app: scratch.appending(path: "none")))
        let clock = ContinuousClock(), took = try clock.measure {
            check("app: hangs", !MacAlert.show([notice], keep: many, app: try app("trap '' TERM; exec sleep 30"), limit: 0.5))
        }
        check("app: time limit", took < .seconds(5), took)
        // A program that outlives the app can hold its input open, unread. That must not extend the time limit.
        let held = try clock.measure {
            check("app: held input", !MacAlert.show([notice], keep: many, app: try app("exec 3<&0; sleep 6 <&3 & exec sleep 30"), limit: 0.5))
        }
        check("app: time limit with a held input", held < .seconds(4), held)

        // The incident of 2 January 2027, from T3's database to the app. T3 rejected the message to the lead, because that
        // thread has more access than Lookout's login. The worker's approval stayed open and nobody heard about it.
        func replay(idle: Bool, sweeps: Int = 3, _ reply: @escaping (Request) -> Reply?) async throws -> (incident: Incident?, sends: Int, tools: Set<String>, shown: [String]) {
            let folder = scratch.appending(path: UUID().uuidString), database = folder.appending(path: "t3.sqlite").path
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var db: OpaquePointer?, now = Int(Date().timeIntervalSince1970)
            sqlite3_open(database, &db)
            let made = sqlite3_exec(db, """
                CREATE TABLE orchestration_v2_projection_threads(thread_id, archived_at, deleted_at, payload_json);
                CREATE TABLE orchestration_v2_projection_runs(run_id, thread_id, ordinal, status, completed_at, payload_json);
                CREATE TABLE orchestration_v2_projection_provider_threads(provider_thread_id, thread_id, last_run_ordinal, updated_at, payload_json);
                CREATE TABLE orchestration_v2_projection_turn_items(thread_id, run_id, type, status, updated_at, payload_json);
                CREATE TABLE orchestration_v2_projection_messages(thread_id, role, created_at, payload_json);
                CREATE TABLE orchestration_v2_projection_subagents(thread_id, child_thread_id, subagent_id, origin, status, started_at, completed_at, updated_at, completion_delivery_state, payload_json);
                CREATE TABLE orchestration_v2_projection_runtime_requests(runtime_request_id, thread_id, status, created_at);
                INSERT INTO orchestration_v2_projection_threads VALUES('t1',NULL,NULL,'{"title":"Slow thread"}'),
                  ('w1',NULL,NULL,'{"lineage":{"parentThreadId":"t1","relationshipToParent":"subagent","rootThreadId":"t1"}}');
                INSERT INTO orchestration_v2_projection_runs VALUES('r1','t1',1,'\(idle ? "completed" : "running")',NULL,'{}'),('w1-r1','w1',1,'waiting',NULL,'{}');
                INSERT INTO orchestration_v2_projection_subagents VALUES('t1','w1','s1','provider_native','running','2027-01-02T08:14:42.405Z',NULL,'2027-01-02T08:14:42.405Z',NULL,'{}');
                INSERT INTO orchestration_v2_projection_runtime_requests VALUES('a1','w1','pending','2027-01-02T08:15:56.957Z');
                INSERT INTO orchestration_v2_projection_turn_items VALUES('w1','w1-r1','approval_request','waiting','2027-01-02T08:15:56.957Z','{"requestId":"a1"}');
                """, nil, nil, nil)
            sqlite3_close(db)
            check("synthetic incident", made == SQLITE_OK)
            let server = fakeT3(idle: idle, on("t3_thread_send", reply)), state = folder.appending(path: "steering.json"), program = try app(keeps)
            defer { server.stop() }
            for _ in 0..<sweeps {
                try JSONSerialization.data(withJSONObject: [["id": "w1", "parent": "t1", "run": "w1-r1", "code": "waiting_input", "signal": "waiting_input", "advice": "x",
                                                             "observed": now, "checked": now, "approval_age": 5] as [String: Any]]).write(to: folder.appending(path: "latest.json"))
                let time = now
                var steering = Steering(folder: folder, database: database, now: { time }, send: { thread, run, after, message, id in
                    let client = MCPClient(origin: server.origin, token: "tok")
                    return client.explained(await client.deliver(thread: thread, run: run, after: after, message: message, requestID: id))
                }, look: { _, _ in nil })
                steering.notify = { MacAlert.show($0, keep: $1, app: program) }
                try await steering.deliver()
                now += 15
            }
            let saved = try JSONDecoder().decode(State.self, from: Data(contentsOf: state)), steps = server.requests.map(step)
            return (saved.incidents["a1|approval"], steps.count { $0 == "t3_thread_send" }, Set(steps.filter { $0.hasPrefix("t3_") }), logged().filter { $0.hasPrefix("{") })
        }
        let rejected = failure("runtime_mode_escalation_denied", "Thread \"t1\" runs in full-access/default, above this caller's auto/default limit. For linked calls, this limit is also capped by the link's approved access. This call does not create an approval request. Have the user act directly in the target thread through an authorized client.")
        for idle in [false, true] {
            let note = "incident, \(idle ? "idle" : "active") lead"
            let (found, sends, tools, shown) = try await replay(idle: idle, rejected)
            check("\(note): not delivered", found?.reached == false && sends == 1, found as Any)
            check("\(note): T3's code", found?.outcome != "uncertain" || found?.reason == "runtime_mode_escalation_denied", found as Any)
            check("\(note): only the read and the send", tools == ["t3_thread_read", "t3_thread_send"], tools)
            let list = object(Data((shown.first ?? "").utf8))["show"] as? [[String: String]]
            check("\(note): shown once", shown.count == 1 && list?.count == 1 && list?.first?["thread"] == "Slow thread" && found?.notice?.shown == true, shown)
            let good = try await replay(idle: idle) { content($0, receipt(idle ? "started" : "steered")) }
            check("\(note): an accepted message shows nothing", good.incident?.reached == true && good.sends == 1 && good.shown.isEmpty, good)
            let lost = try await replay(idle: idle) { _ in nil }
            check("\(note): a lost reply", lost.incident?.outcome == "uncertain" && lost.incident?.reason == nil && lost.sends == 1 && lost.shown.count == 1, lost)
        }

        print("\(passed) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
