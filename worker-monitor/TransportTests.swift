// Run: swiftc -parse-as-library -warnings-as-errors Transport.swift TransportTests.swift -o /tmp/transport-tests && /tmp/transport-tests
// Uses a fake T3 server on 127.0.0.1 and a temporary keychain file. Never contacts T3 or the login keychain.
import CryptoKit
import Foundation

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
            let outcome = await MCPClient(origin: server.origin, token: "tok").deliver(thread: "t1", run: run, message: message, requestID: id)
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
        let stopped = await MCPClient(origin: other.origin, token: "tok").deliver(thread: "t1", run: "r1", message: "x", requestID: "q1")
        check("stopped server", stopped == "unavailable", stopped)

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

        print("\(passed) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
