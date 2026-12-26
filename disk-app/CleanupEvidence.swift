// Read-only evidence about what uses a folder: open files, T3 threads and Docker mounts. Each source has a time and size limit.
import Darwin
import Foundation
import SQLite3

extension CleanupSources {
    static let live = CleanupSources(mounts: localVolumes, users: volumeUsers, threads: workingThreads, containers: containerMounts)
}

// MARK: - Files

enum CleanupFile {
    case data(Data)
    case missing
    case unreadable
}

/// Reads one small regular file. A symlink anywhere in the path is refused.
func readFile(_ path: String, limit: Int) -> CleanupFile {
    let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return errno == ENOENT ? .missing : .unreadable }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return .unreadable }
    var bytes = [UInt8](repeating: 0, count: limit + 1), count = 0
    while count <= limit {
        let n = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress! + count, limit + 1 - count) }
        if n < 0 { return .unreadable }
        if n == 0 { break }
        count += n
    }
    return count <= limit ? .data(Data(bytes[..<count])) : .unreadable
}

/// The real folders in a folder, sorted. Nil, with errno set, if it cannot be read in full.
func folderNames(_ path: String, limit: Int) -> [String]? {
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    guard let folder = fdopendir(fd) else { close(fd); return nil }
    defer { closedir(folder) }
    var found: [String] = [], seen = 0
    errno = 0
    while let entry = readdir(folder) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
        }
        seen += 1
        guard seen <= limit * 2 else { errno = EFBIG; return nil }
        if entry.pointee.d_type == DT_DIR, !name.hasPrefix(".") { found.append(name) }
    }
    guard errno == 0 else { return nil }
    guard found.count <= limit else { errno = EFBIG; return nil }
    return found.sorted()
}

func realPath(_ path: String) -> String? {
    guard let real = realpath(path, nil) else { return nil }
    defer { free(real) }
    return String(cString: real)
}

/// Names come from other programs: keep them on one line, visible and short.
func plainText(_ text: String, _ limit: Int = 60) -> String {
    let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
    let clean = String(String.UnicodeScalarView(text.unicodeScalars.map { hidden.contains($0.properties.generalCategory) ? "?" : $0 }))
    return clean.count > limit ? clean.prefix(limit - 1) + "…" : clean
}

private func text<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

/// Runs a system tool. Nil after a timeout, a signal or too much output. It can stop only the process it started.
func runTool(_ tool: String, _ arguments: [String], seconds: Double, limit: Int = 4 << 20) -> (status: Int32, output: Data)? {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/empty", "LC_ALL": "C"]
    process.currentDirectoryURL = URL(fileURLWithPath: "/")
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    let ended = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in ended.signal() }
    guard (try? process.run()) != nil else { return nil }
    let deadline = DispatchTime.now() + seconds
    let fd = pipe.fileHandleForReading.fileDescriptor
    var output = Data(), buffer = [UInt8](repeating: 0, count: 65536), finished = false
    while !finished, output.count <= limit {
        let left = Double(deadline.uptimeNanoseconds) - Double(DispatchTime.now().uptimeNanoseconds)
        guard left > 0 else { break }
        var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&wait, 1, Int32(left / 1e6) + 1)
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0 else { break }
        let n = read(fd, &buffer, buffer.count)
        if n < 0 { break }
        if n == 0 { finished = true } else { output.append(contentsOf: buffer[..<n]) }
    }
    if finished, ended.wait(timeout: deadline) == .success {
        return process.terminationReason == .exit ? (process.terminationStatus, output) : nil
    }
    process.terminate()
    if ended.wait(timeout: .now() + 1) == .timedOut, process.isRunning { kill(process.processIdentifier, SIGKILL) }
    return nil
}

// MARK: - Open files

private func localVolumes() -> [String: UInt32]? {
    let expected = getfsstat(nil, 0, MNT_NOWAIT)
    guard expected > 0 else { return nil }
    var table = Array<statfs>(repeating: Darwin.statfs(), count: Int(expected) + 16)
    let count = getfsstat(&table, Int32(table.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
    guard count > 0, count < table.count else { return nil }
    let local = table[..<Int(count)].filter { $0.f_flags & UInt32(MNT_LOCAL) != 0 }
    return Dictionary(local.map { (text($0.f_mntonname), UInt32(bitPattern: $0.f_fsid.val.0)) }, uniquingKeysWith: { $1 })
}

private func volumeUsers(_ volumes: [String: UInt32]) -> [String: [CleanupUser]]? {
    // lsof exits with 1 when a volume has no users, and also after an error. Its row for this process proves that it ran.
    let me = getpid()
    guard let result = runTool("/usr/sbin/lsof", ["-nP", "-w", "+c", "0", "-F", "pcfatD", "-p", "\(me)", "--"] + volumes.keys.sorted(), seconds: 5),
          result.status == 0 || result.status == 1,
          let rows = parseOpenFiles(String(decoding: result.output, as: UTF8.self)), rows.contains(where: { $0.pid == me }) else { return nil }
    let mounts = Dictionary(volumes.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
    var users: [String: [Int: CleanupUser]] = [:]
    var described: [Int: ProcessFacts?] = [:]
    for row in rows {
        guard let device = row.device, let mount = mounts[device] else { continue }
        let facts = described[row.pid] ?? ProcessFacts(row.pid, command: row.command)
        described[row.pid] = .some(facts)
        var user = users[mount]?[row.pid] ?? CleanupUser(
            pid: row.pid, app: facts?.label ?? plainText(row.command), shared: facts?.isSharedService(apartFrom: mount) ?? false)
        switch (row.descriptor, row.type) {
        case ("cwd", _): user.workingDirectory = true
        case (_, "DIR"): user.folders += 1
        case (_, "REG"): if ["w", "u"].contains(row.access) { user.writing += 1 } else { user.files += 1 }
        default: user.other += 1
        }
        users[mount, default: [:]][row.pid] = user
    }
    return users.mapValues { Array($0.values) }
}

struct OpenFile: Equatable {
    let pid: Int, command: String, descriptor: String
    var access = "", type = "", device: UInt32?
}

/// Reads `lsof -F pcfatD`. Nil if the output does not have that shape.
func parseOpenFiles(_ output: String) -> [OpenFile]? {
    var rows: [OpenFile] = [], pid: Int?, command = ""
    for line in output.split(separator: "\n") {
        let value = String(line.dropFirst())
        switch line.first {
        case "p":
            guard let number = Int(value) else { return nil }
            (pid, command) = (number, "")
        case "c": command = value
        case "f":
            guard let pid else { return nil }
            rows.append(OpenFile(pid: pid, command: command, descriptor: value))
        case "a" where !rows.isEmpty: rows[rows.count - 1].access = value
        case "t" where !rows.isEmpty: rows[rows.count - 1].type = value
        case "D" where !rows.isEmpty:
            guard value.hasPrefix("0x"), let device = UInt32(value.dropFirst(2), radix: 16) else { return nil }
            rows[rows.count - 1].device = device
        default: return nil
        }
    }
    return rows
}

// MARK: - Processes

struct ProcessFacts {
    let pid: Int, parent: Int, terminal: Bool, executable: String
    let label: String

    /// Nil if the process ended, or if its number now belongs to another program.
    init?(_ pid: Int, command: String) {
        guard let info = Self.info(pid), let path = Self.path(pid) else { return nil }
        let short = text(info.pbi_comm)
        guard !short.isEmpty, command.hasPrefix(short) || short.hasPrefix(command) else { return nil }
        (self.pid, parent, executable) = (pid, Int(info.pbi_ppid), path)
        terminal = info.e_tdev != 0 && info.e_tdev != UInt32.max
        var name = appBundle(path).map(\.name) ?? programName(path)
        if appBundle(path) == nil {
            // A tool such as a language server is easier to find by the app that started it.
            var next = parent
            for _ in 0..<16 where next > 1 {
                if let host = Self.path(next).flatMap(appBundle) { name += " (in \(host.name))"; break }
                next = Self.info(next).map { Int($0.pbi_ppid) } ?? 0
            }
        }
        label = plainText(name)
    }

    /// A menu bar or background app that launchd owns, without a terminal, and without the folder in its arguments.
    /// Editors, their helpers, shells and dev servers fail at least one of these tests.
    func isSharedService(apartFrom folder: String) -> Bool {
        guard parent == 1, !terminal, let bundle = appBundle(executable), bundle.isMain,
              case .data(let data) = readFile(bundle.path + "/Contents/Info.plist", limit: 1 << 20),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              ["LSUIElement", "LSBackgroundOnly"].contains(where: { isTrue(plist[$0]) }),
              let arguments = Self.arguments(pid) else { return false }
        return !arguments.contains { $0.range(of: folder, options: .caseInsensitive) != nil }
    }

    private func isTrue(_ value: Any?) -> Bool { (value as? NSNumber)?.boolValue ?? (value as? NSString)?.boolValue ?? false }

    private static func info(_ pid: Int) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(Int32(pid), PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private static func path(_ pid: Int) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath(Int32(pid), &buffer, UInt32(buffer.count))
        return count > 0 ? String(decoding: buffer[..<Int(count)], as: UTF8.self) : nil
    }

    /// Arguments can hold secrets. They are compared here and never leave this file.
    private static func arguments(_ pid: Int) -> [String]? {
        var name = [CTL_KERN, KERN_PROCARGS2, Int32(pid)], size = 1 << 20
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return nil }
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        // The layout is: argument count, program path, zero padding, arguments, environment.
        guard count > 0, let pathEnd = bytes[4..<size].firstIndex(of: 0),
              let first = bytes[pathEnd..<size].firstIndex(where: { $0 != 0 }) else { return nil }
        let all = bytes[first..<size].split(separator: 0, maxSplits: count, omittingEmptySubsequences: false)
        return all.count >= count ? all.prefix(count).map { String(decoding: $0, as: UTF8.self) } : nil
    }
}

/// The innermost app around an executable. `isMain` is false for a tool that the app only carries.
func appBundle(_ executable: String) -> (path: String, name: String, isMain: Bool)? {
    let parts = executable.components(separatedBy: "/")
    guard let at = parts.indices.last(where: { parts[$0].hasSuffix(".app") && $0 + 1 < parts.count && parts[$0 + 1] == "Contents" }) else { return nil }
    return (parts[...at].joined(separator: "/"), String(parts[at].dropLast(4)), parts.count == at + 4 && parts[at + 2] == "MacOS")
}

/// Some tools name the executable after its version, as in `claude/versions/2.1.0`. Use the tool's folder instead.
func programName(_ executable: String) -> String {
    let parts = executable.split(separator: "/").map(String.init)
    let useful = parts.last { part in
        !["bin", "versions", "Versions", "Current"].contains(part) && !part.allSatisfy { $0.isNumber || ".-_".contains($0) }
    }
    return useful ?? parts.last ?? "Unknown program"
}

// MARK: - T3

/// Threads with a run that has not ended, or with a question that waits for an answer.
func workingThreads(_ home: String) -> [String]? {
    let folder = home + "/.t3/userdata", file = folder + "/statev2.sqlite"
    var info = stat()
    if lstat(folder, &info) != 0 { return errno == ENOENT ? [] : nil }  // T3 is not installed.
    guard lstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          let path = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
    // Without a write-ahead log, no program has the database open. Otherwise share the log without writing to it.
    let closed = lstat(file + "-wal", &info) != 0 && errno == ENOENT
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_NOMUTEX
    guard sqlite3_open_v2("file:\(path)?mode=ro&" + (closed ? "immutable=1" : "readonly_shm=1"), &database, flags, nil) == SQLITE_OK
    else { return nil }
    sqlite3_busy_timeout(database, 1000)
    var deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
    return withUnsafeMutablePointer(to: &deadline) { limit in
        sqlite3_progress_handler(database, 10_000, { DispatchTime.now().uptimeNanoseconds > $0!.load(as: UInt64.self) ? 1 : 0 }, limit)
        defer { sqlite3_progress_handler(database, 0, nil, nil) }
        // An unknown run status counts as work.
        let query = """
            SELECT coalesce(nullif(json_extract(t.payload_json, '$.worktreePath'), ''), p.workspace_root)
            FROM orchestration_v2_projection_threads t LEFT JOIN projection_projects p ON p.project_id = t.project_id
            WHERE t.deleted_at IS NULL AND t.thread_id IN (
              SELECT thread_id FROM orchestration_v2_projection_runs
              WHERE status NOT IN ('completed', 'failed', 'cancelled', 'interrupted', 'rolled_back')
              UNION SELECT thread_id FROM orchestration_v2_projection_runtime_requests WHERE status = 'pending')
            LIMIT 1001
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { return nil }
        var paths: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                // A thread without any folder cannot be matched, so the answer is not complete.
                guard paths.count < 1000, let value = sqlite3_column_text(statement, 0) else { return nil }
                let path = String(cString: value)
                paths.append(realPath(path) ?? path)
            case SQLITE_DONE: return paths
            default: return nil
            }
        }
    }
}

// MARK: - Docker

/// Asks each local engine through its own socket. No Docker context or network address is used.
private func containerMounts(_ home: String) -> [CleanupMount]? {
    let candidates = [home + "/.orbstack/run/docker.sock", home + "/.docker/run/docker.sock", home + "/.colima/default/docker.sock",
                      "/var/run/docker.sock"]
    var all: [CleanupMount] = []
    // All engines share one budget. Leave time for open files and saving the report.
    let deadline = DispatchTime.now() + 4
    for socket in Set(candidates.compactMap(realPath)).sorted() {
        guard let running = engineAnswers(socket) else { return nil }
        guard running else { continue }
        guard let containers = dockerGet(socket, "containers/json", deadline), let volumes = dockerGet(socket, "volumes", deadline),
              let mounts = parseContainerMounts(containers: containers, volumes: volumes) else { return nil }
        all += mounts.map { CleanupMount(container: $0.container, source: localPath($0.source)) }
    }
    return all
}

/// False when no engine listens on the socket. Nil when that is not certain.
private func engineAnswers(_ path: String) -> Bool? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8), room = MemoryLayout.size(ofValue: address.sun_path)
    guard bytes.count < room else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
    defer { close(fd) }
    let status = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if status == 0 { return true }
    return errno == ECONNREFUSED || errno == ENOENT ? false : nil
}

private func dockerGet(_ socket: String, _ resource: String, _ deadline: DispatchTime) -> Data? {
    let left = (Double(deadline.uptimeNanoseconds) - Double(DispatchTime.now().uptimeNanoseconds)) / 1e9
    guard left > 0 else { return nil }
    let result = runTool("/usr/bin/curl", ["-q", "-fsS", "--noproxy", "*", "--proto", "=http", "--max-time", "5", "--max-filesize", "4194304",
                                           "--unix-socket", socket, "http://localhost/" + resource], seconds: left)
    return result?.status == 0 ? result?.output : nil
}

/// Finds bind mounts, and local volumes that are bind mounts. Nil if an answer does not have the expected shape.
func parseContainerMounts(containers: Data, volumes: Data) -> [CleanupMount]? {
    struct Container: Decodable {
        struct Mount: Decodable { let `Type`: String, Source: String?, Name: String? }
        let Id: String, Names: [String]?, Mounts: [Mount]
    }
    struct Volumes: Decodable {
        struct Volume: Decodable { let Name: String, Options: [String: String]? }
        let Volumes: [Volume]?
    }
    guard let found = try? JSONDecoder().decode([Container].self, from: containers),
          let named = try? JSONDecoder().decode(Volumes.self, from: volumes) else { return nil }
    let devices = Dictionary((named.Volumes ?? []).compactMap { volume in volume.Options?["device"].map { (volume.Name, $0) } },
                             uniquingKeysWith: { a, _ in a })
    var result: [CleanupMount] = []
    for container in found {
        let name = plainText(container.Names?.first.map { String($0.drop { $0 == "/" }) } ?? String(container.Id.prefix(12)))
        for mount in container.Mounts {
            if mount.Type == "bind" {
                guard let source = mount.Source, source.hasPrefix("/") else { return nil }
                result.append(CleanupMount(container: name, source: source))
            } else if let device = mount.Name.flatMap({ devices[$0] }), device.hasPrefix("/") {
                result.append(CleanupMount(container: name, source: device))
            }
        }
    }
    return result
}

/// Docker Desktop puts a prefix before Mac paths. A mount source can also be a symlink.
private func localPath(_ source: String) -> String {
    let prefix = "/host_mnt/"
    let path = source.hasPrefix(prefix) ? String(source.dropFirst(prefix.count - 1)) : source
    return realPath(path) ?? path
}
