import AppKit
import CryptoKit
import Foundation

/// Sends one message to a thread on this Mac's T3 Code server through its MCP tool `t3_thread_send`.
/// The `t3 thread send` command is not an alternative: it can queue a turn or answer an open question.
struct SteeringTransport {
    /// With `run`, steers that run only. Without it, starts a new turn on an idle lead.
    /// Both first check the thread in T3 again, because the caller's view can be old.
    /// - steered: T3 confirmed delivery into `run`.
    /// - notified: T3 started or queued the new turn.
    /// - unavailable: not sent. T3 is not running, its reply is not valid, or the login is missing or expired.
    /// - refused: not sent. The thread is no longer ready for the message, or T3 rejected it.
    /// - uncertain: possibly sent. Repeating the call with the same `requestID` cannot deliver it twice.
    static func send(thread: String, run: String?, message: String, requestID: String) async -> String {
        guard let origin = LocalT3.origin(), let token = LocalT3.token(for: origin) else { return "unavailable" }
        return await MCPClient(origin: origin, token: token)
            .deliver(thread: thread, run: run, message: message, requestID: requestID)
    }

    /// Opens T3's approval page in the browser and saves the login for this T3 address. T3 ends a login after 30 days.
    static func login() async throws {
        guard let origin = LocalT3.origin() else { throw LoginError("T3 Code is not running on this Mac.") }
        let token = try await authorize(origin: origin) { url in
            guard NSWorkspace.shared.open(url) else { throw LoginError("Could not open the browser.") }
        }
        try LocalT3.save(token, for: origin)
    }
}

struct LoginError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// MARK: - The local server and its login

enum LocalT3 {
    /// The address of the running server. Nil unless the process that T3 recorded still owns the port,
    /// so another program that takes the port after T3 stops never gets the login.
    static func origin(home: String? = ProcessInfo.processInfo.environment["HOME"]) -> String? {
        guard let home, let data = FileManager.default.contents(atPath: home + "/.t3/userdata/server-runtime.json"),
              let runtime = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              runtime["version"] as? Int == 1, let pid = runtime["pid"] as? Int32, pid > 1,
              let port = runtime["port"] as? UInt16, port > 0, listens(pid, on: port) else { return nil }
        return "http://127.0.0.1:\(port)"
    }

    private static func listens(_ pid: Int32, on port: UInt16) -> Bool {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * stride))
        return files.prefix(max(0, Int(used)) / stride).contains { file in
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET),
                  proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return false }
            let tcp = info.psi.soi_proto.pri_tcp
            let address = tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr
            return tcp.tcpsi_state == Int32(TSI_S_LISTEN)
                && UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport).byteSwapped == port
                && (address == INADDR_LOOPBACK.bigEndian || address == INADDR_ANY)
        }
    }

    // The `security` tool owns the Keychain item. An item owned by this program would open a password
    // dialog in the background after each rebuild. `keychain` is a file for tests; nil is the login keychain.
    private static let service = "local.t3-worker-monitor.t3"

    static func token(for origin: String, keychain: String? = nil) -> String? {
        let arguments = ["find-generic-password", "-w", "-s", service, "-a", origin] + (keychain.map { [$0] } ?? [])
        guard let token = security(arguments)?.trimmingCharacters(in: .newlines), isToken(token) else { return nil }
        return token
    }

    static func save(_ token: String, for origin: String, keychain: String? = nil) throws {
        // Standard input keeps the token out of the process list.
        let command = "add-generic-password -U -s \"\(service)\" -a \"\(origin)\" -w \"\(token)\""
            + (keychain.map { " \"\($0)\"" } ?? "") + "\n"
        guard isToken(token), security(["-i"], input: command, limit: 60) != nil,
              self.token(for: origin, keychain: keychain) == token else {
            throw LoginError("Could not save the T3 login in Keychain.")
        }
    }

    /// The bearer token alphabet. It has no quote, space or line break.
    private static func isToken(_ text: String) -> Bool {
        text.range(of: "^[A-Za-z0-9._~+/=-]+$", options: .regularExpression) != nil
    }

    /// Stops after `limit` seconds. A locked keychain opens a dialog, which must not block the background job.
    private static func security(_ arguments: [String], input: String = "", limit: TimeInterval = 3) -> String? {
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) { if process.isRunning { process.terminate() } }
        try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try? stdin.fileHandleForWriting.close()
        let output = try? stdout.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(decoding: output ?? Data(), as: UTF8.self) : nil
    }
}

// MARK: - HTTP

/// Requests go straight to the given address: no proxy, redirect, cookie or cache.
private enum Direct {
    static let web: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration)
    }()

    final class Delegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    /// One login request. Any answer other than a JSON object with status 2xx is an error.
    static func json(_ url: String, body: Data? = nil, type: String = "application/json") async throws -> [String: Any] {
        guard let url = URL(string: url) else { throw LoginError("T3 gave an invalid login address.") }
        var request = URLRequest(url: url)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await web.data(for: request, delegate: Delegate())
        guard let status = (response as? HTTPURLResponse)?.statusCode, 200..<300 ~= status,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LoginError("T3 did not accept the login request to \(url.path).")
        }
        return object
    }
}

// MARK: - MCP

final class MCPClient {
    private enum Failure: Error { case http(Int), rpc(Int), tool(String), invalidReply }

    private let origin: String, token: String
    private var session: String?, version: String?, lastID = 0

    init(origin: String, token: String) {
        self.origin = origin
        self.token = token
    }

    func deliver(thread: String, run: String?, message: String, requestID: String) async -> String {
        guard !thread.isEmpty, !message.allSatisfy(\.isWhitespace), message.utf16.count <= 120_000,
              !requestID.isEmpty, requestID.utf16.count <= 256 else { return "refused" }
        let outcome: String
        do {
            try await open()
            if try await isReady(thread, run: run) {
                outcome = await dispatch(thread: thread, run: run, message: message, requestID: requestID)
            } else {
                outcome = "refused"
            }
        } catch Failure.tool(let code) where Self.refusals.contains(code) {
            outcome = "refused"
        } catch {
            outcome = "unavailable" // Nothing was sent yet.
        }
        if session != nil { _ = try? await exchange("DELETE", nil, timeout: 1) }
        return outcome
    }

    /// Tool errors that T3 raises before it stores a message. Others, such as `orchestration_error`, can follow the store.
    private static let refusals: Set = ["capability_denied", "invalid_request", "parent_not_active", "run_not_found",
                                        "thread_not_found", "thread_not_sendable"]

    private func open() async throws {
        let hello = try await call("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                                                  "clientInfo": ["name": "t3-worker-monitor", "version": "1"]])
        guard let agreed = hello["protocolVersion"] as? String, ["2025-06-18", "2025-11-25"].contains(agreed) else {
            throw Failure.invalidReply
        }
        version = agreed
        _ = try await exchange("POST", ["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    /// The send tool steers whichever run is active and queues behind a busy one, so the expected state is checked here.
    /// Throws when any field is missing or has another type.
    private func isReady(_ thread: String, run: String?) async throws -> Bool {
        let page = try await tool("t3_thread_read", ["threadId": thread, "limit": 1, "maxCharsPerItem": 1, "runLimit": 50])
        guard let state = page["thread"] as? [String: Any], state["threadId"] as? String == thread,
              let status = state["status"] as? String, let active = state["activeRunId"], active is String || active is NSNull,
              let latest = state["latestRunId"], latest is String || latest is NSNull,
              let requests = state["pendingRequestCount"] as? Int, let archived = state["archived"] as? Bool,
              let settled = state["settled"] as? Bool, let snoozed = state["snoozed"] as? Bool,
              let readOnly = (state["readOnly"] ?? false) as? Bool, // T3 omits it for a thread that takes messages.
              let list = page["recentRuns"] as? [[String: Any]] else { throw Failure.invalidReply }
        let runs = try list.map { item in // Newest first, with queued runs.
            guard let id = item["runId"] as? String, let status = item["status"] as? String else { throw Failure.invalidReply }
            return (id: id, status: status)
        }
        // A message to a thread with an open request could be taken as the answer.
        guard requests == 0, !archived, !settled, !snoozed, !readOnly else { return false }
        if let run {
            return status == "running" && active as? String == run && runs.first { $0.status == "running" }?.id == run
        }
        // A lead whose worker still runs has the status "waiting" after its own run completes. Its runs show that it is idle.
        return ["completed", "waiting"].contains(status) && active is NSNull
            && runs.first?.status == "completed" && runs.first?.id == latest as? String
            && runs.allSatisfy { ["completed", "failed", "interrupted", "cancelled", "rolled_back"].contains($0.status) }
    }

    private func dispatch(thread: String, run: String?, message: String, requestID: String) async -> String {
        do {
            let receipt = try await tool("t3_thread_send", ["threadId": thread, "message": message, "clientRequestId": requestID,
                                                            "mode": run == nil ? "queue" : "steer"], timeout: 10)
            guard receipt["threadId"] as? String == thread, let reached = receipt["runId"] as? String,
                  let delivery = receipt["delivery"] as? String else { return "uncertain" }
            if let run { return delivery == "steered" && reached == run ? "steered" : "uncertain" }
            return ["started", "queued"].contains(delivery) ? "notified" : "uncertain"
        } catch Failure.http(401) {
            return "unavailable"
        } catch let error as URLError where error.code == .cannotConnectToHost {
            return "unavailable"
        } catch Failure.http(400..<500), Failure.rpc(-32602 ... -32600), Failure.rpc(-32700) {
            return "refused"
        } catch Failure.tool(let code) where Self.refusals.contains(code) {
            return "refused"
        } catch {
            return "uncertain"
        }
    }

    private func tool(_ name: String, _ arguments: [String: Any], timeout: TimeInterval = 3) async throws -> [String: Any] {
        let result = try await call("tools/call", ["name": name, "arguments": arguments], timeout: timeout)
        let content = result["structuredContent"] as? [String: Any]
        if let code = content?["code"] as? String { throw Failure.tool(code) }
        guard let content, result["isError"] as? Bool != true else { throw Failure.invalidReply }
        return content
    }

    private func call(_ method: String, _ parameters: [String: Any], timeout: TimeInterval = 3) async throws -> [String: Any] {
        lastID += 1
        let reply = try await exchange("POST", ["jsonrpc": "2.0", "id": lastID, "method": method, "params": parameters],
                                       id: lastID, timeout: timeout)
        if let error = reply?["error"] as? [String: Any] { throw Failure.rpc(error["code"] as? Int ?? 0) }
        guard let result = reply?["result"] as? [String: Any] else { throw Failure.invalidReply }
        return result
    }

    /// One HTTP exchange. With `id`, returns the JSON-RPC answer to it as soon as it arrives, from a JSON or an SSE body.
    private func exchange(_ method: String, _ body: [String: Any]?, id: Int? = nil, timeout: TimeInterval = 3) async throws -> [String: Any]? {
        guard let url = URL(string: origin + "/mcp") else { throw Failure.invalidReply }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        // Both are nil until T3 answers `initialize`. A server without sessions still needs the version.
        request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
        request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
        let (bytes, response) = try await Direct.web.bytes(for: request, delegate: Direct.Delegate())
        guard let http = response as? HTTPURLResponse else { throw Failure.invalidReply }
        guard 200..<300 ~= http.statusCode else { throw Failure.http(http.statusCode) }
        session = session ?? http.value(forHTTPHeaderField: "Mcp-Session-Id")
        guard let id else { return nil }

        func answer(_ text: Data) -> [String: Any]? {
            guard let message = try? JSONSerialization.jsonObject(with: text) as? [String: Any],
                  message["method"] == nil, message["id"] as? Int == id else { return nil }
            return message
        }
        let events = http.mimeType == "text/event-stream"
        var line = Data(), text = Data(), size = 0
        for try await byte in bytes {
            size += 1
            guard size <= 4 << 20 else { throw Failure.invalidReply }
            guard events else { text.append(byte); continue }
            guard byte == UInt8(ascii: "\n") else { line.append(byte); continue }
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
            if line.isEmpty { // The end of one event.
                if let message = answer(text) { return message }
                text.removeAll()
            } else if line.starts(with: Data("data:".utf8)) {
                text.append(line.dropFirst(5))
            }
            line.removeAll()
        }
        guard let message = answer(text) else { throw Failure.invalidReply }
        return message
    }
}

// MARK: - OAuth

/// MCP's OAuth login: register a client, approve it in the browser, then trade the one-time code with PKCE.
func authorize(origin: String, wait: TimeInterval = 300, open: (URL) throws -> Void) async throws -> String {
    let server = try await Direct.json(origin + "/.well-known/oauth-authorization-server")
    func endpoint(_ name: String) throws -> String {
        guard server["issuer"] as? String == origin, let url = server[name] as? String, url.hasPrefix(origin + "/") else {
            throw LoginError("T3 gave a login address outside \(origin).")
        }
        return url
    }
    let approval = try endpoint("authorization_endpoint"), exchange = try endpoint("token_endpoint")
    let callback = try CallbackServer()
    let redirect = "http://127.0.0.1:\(callback.port)/callback"
    let client = try await Direct.json(endpoint("registration_endpoint"), body: JSONSerialization.data(withJSONObject: [
        "client_name": "Lookout worker monitor", "redirect_uris": [redirect], "grant_types": ["authorization_code"],
        "response_types": ["code"], "token_endpoint_auth_method": "none",
    ] as [String: Any]))
    guard let clientID = client["client_id"] as? String else { throw LoginError("T3 did not register the monitor.") }

    func query(_ items: KeyValuePairs<String, String>) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return items.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
    }
    let verifier = randomText(), state = randomText()
    let page = approval + "?" + query([
        "response_type": "code", "client_id": clientID, "redirect_uri": redirect, "state": state, "resource": origin + "/mcp",
        "scope": "orchestration:read orchestration:operate", "code_challenge_method": "S256",
        "code_challenge": base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))),
    ])
    guard let url = URL(string: page) else { throw LoginError("T3 gave an invalid login address.") }
    try open(url)
    let code = try await callback.code(state: state, issuer: origin, wait: wait)

    let grant = try await Direct.json(exchange, body: Data(query([
        "grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "client_id": clientID,
        "code_verifier": verifier, "resource": origin + "/mcp",
    ]).utf8), type: "application/x-www-form-urlencoded")
    guard let token = grant["access_token"] as? String, (grant["token_type"] as? String)?.lowercased() == "bearer" else {
        throw LoginError("T3 did not issue a login.")
    }
    guard (grant["scope"] as? String)?.split(separator: " ").contains("orchestration:operate") == true else {
        throw LoginError("Read-only access cannot send messages. Log in again and choose the access level of your threads.")
    }
    return token
}

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private func randomText() -> String { base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })) }

/// Listens on 127.0.0.1 only, for the browser's return from the approval page.
final class CallbackServer: @unchecked Sendable { // Immutable after init.
    let port: UInt16
    private let listener: Int32

    init() throws {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let fd = listener
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        port = address.sin_port.byteSwapped
        guard ready else { throw LoginError("Could not listen for the login.") } // deinit closes the socket.
    }

    deinit { close(listener) }

    func code(state: String, issuer: String, wait: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try self.receive(state: state, issuer: issuer, until: Date() + wait) })
            }
        }
    }

    private func receive(state: String, issuer: String, until end: Date) throws -> String {
        while true {
            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            let left = end.timeIntervalSinceNow
            guard left > 0 else { throw LoginError("The login was not approved in time.") }
            guard poll(&ready, 1, Int32(left * 1000) + 1) > 0 else { continue }
            let browser = accept(listener, nil, nil)
            guard browser >= 0 else { continue }
            defer { close(browser) }
            var limit = timeval(tv_sec: 2, tv_usec: 0), on: Int32 = 1
            setsockopt(browser, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(browser, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var head = Data(), chunk = [UInt8](repeating: 0, count: 4096)
            while head.count < 16_384, head.range(of: Data("\r\n\r\n".utf8)) == nil {
                let count = recv(browser, &chunk, chunk.count, 0)
                guard count > 0 else { break }
                head.append(contentsOf: chunk.prefix(count))
            }
            let target = String(decoding: head.prefix { $0 != 13 }, as: UTF8.self).split(separator: " ")
            let page = target.count == 3 && target[0] == "GET" ? URLComponents(string: String(target[1])) : nil
            func value(_ name: String) -> String? { page?.queryItems?.first { $0.name == name }?.value }
            func reply(_ status: String, _ text: String) {
                let answer = Data(("HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(text.utf8.count)\r\n"
                    + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n\(text)").utf8)
                _ = answer.withUnsafeBytes { Darwin.send(browser, $0.baseAddress, $0.count, 0) }
            }
            // Any local page can reach this port, so ignore requests without this login's state.
            guard page?.path == "/callback", value("state") == state, value("iss") == issuer else {
                reply("404 Not Found", "Not found.")
                continue
            }
            guard let code = value("code"), !code.isEmpty else {
                reply("200 OK", "The login was not approved. You can close this page.")
                throw LoginError("The login was not approved in T3.")
            }
            reply("200 OK", "Approved. Return to the terminal.")
            return code
        }
    }
}
