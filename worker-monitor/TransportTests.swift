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
                CREATE TABLE orchestration_v2_projection_threads(thread_id, archived_at, deleted_at, payload_json);
                CREATE TABLE orchestration_v2_projection_runs(run_id, thread_id, ordinal, status, completed_at, payload_json);
                CREATE TABLE orchestration_v2_projection_provider_threads(provider_thread_id, thread_id, last_run_ordinal, updated_at, payload_json);
                CREATE TABLE orchestration_v2_projection_turn_items(thread_id, run_id, type, status, updated_at, payload_json);
                CREATE TABLE orchestration_v2_projection_messages(thread_id, role, created_at, payload_json);
                CREATE TABLE orchestration_v2_projection_subagents(thread_id, child_thread_id, subagent_id, origin, status, started_at, updated_at, payload_json);
                CREATE TABLE orchestration_v2_projection_runtime_requests(runtime_request_id, thread_id, status, created_at);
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
            }, approvals: { _ in nil }).deliver()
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
        func approvals(_ pages: [[String: Any]], questions: [[String]] = [[]], runs: [String] = ["r1"], lead: String = "lead", home: String = "mac",
                       _ change: @escaping (String, Request) -> Reply?? = { _, _ in nil }) async -> ([String: Int]?, [String], [Request]) {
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
            let found = await MCPClient(origin: server.origin, token: "tok").approvals(environment: "wsl", thread: "t2", home: home, lead: lead, runs: runs)
            return (found, server.requests.map(step), server.requests)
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
        for (request, limit) in zip(reads.filter { step($0) == "t3_thread_read" }, [1, 100]) {
            let read = arguments(request)
            check("linked arguments", NSDictionary(dictionary: read) == ["environmentId": "wsl", "threadId": "t2", "view": "activity", "limit": limit,
                                                                         "maxCharsPerItem": 1, "runLimit": 50], read)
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
        let reading = Task { await MCPClient(origin: slow.origin, token: "tok").approvals(environment: "wsl", thread: "t2", home: "mac", lead: "lead", runs: ["r1"]) }
        try await Task.sleep(for: .milliseconds(300))
        reading.cancel()
        let cut = await reading.value
        check("linked: out of time", cut == nil && Date().timeIntervalSince(began) < 2 && slow.requests.map(step).last == "DELETE", slow.requests.map(step))
        slow.stop()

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
                }, approvals: { _ in nil })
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
