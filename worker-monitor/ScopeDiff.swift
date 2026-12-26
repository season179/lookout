import Foundation

private let checkpoint = #"^refs/t3/orchestration-v2/checkpoints(/[A-Za-z0-9_-]+)+\z"#

/// Changed lines per path (from the repository root) between a T3 checkpoint and the files now in the worktree.
/// Includes committed, staged, unstaged and untracked work, but not ignored files. Binary files count 0 lines.
/// nil means unknown, never "no change". The time limit covers all Git calls together.
/// The path list stops at 64 KiB. That is at least 63 files, so the 16-file threshold is already met there,
/// and the totals of a larger change are a lower bound.
func scopeDiff(folder: String, ref: String, limit: TimeInterval = 5) -> [String: Int]? {
    let files = FileManager.default, end = Date(timeIntervalSinceNow: limit)
    var isFolder: ObjCBool = false
    guard limit > 0, folder.hasPrefix("/"), files.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue,
          ref.range(of: checkpoint, options: .regularExpression) != nil else { return nil }
    // Git writes its index and objects here, never in the repository.
    let scratch = files.temporaryDirectory.appendingPathComponent("lookout-scope-\(UUID().uuidString)")
    defer { try? files.removeItem(at: scratch) }

    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
    environment.merge(["GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0",
                       "GIT_LITERAL_PATHSPECS": "1"]) { $1 }
    var config = ["core.fsmonitor": "false", "core.hooksPath": "/dev/null", "core.splitIndex": "false",
                  "core.bigFileThreshold": "4m", "diff.autoRefreshIndex": "true"]
    func git(_ arguments: [String], in directory: String, max: Int = 1 << 20, partial: Bool = false) -> [String]? {
        environment["GIT_CONFIG_COUNT"] = String(config.count)
        for (n, item) in config.enumerated() {
            environment["GIT_CONFIG_KEY_\(n)"] = item.key
            environment["GIT_CONFIG_VALUE_\(n)"] = item.value
        }
        return run(arguments, in: directory, environment, max: max, partial: partial, until: end)
    }

    // A repository can name programs that Git runs on file content or index writes. Turn each one off.
    guard let names = git(["config", "--list", "--name-only", "-z"], in: folder) else { return nil }
    for name in names {
        guard let dot = name.lastIndex(of: ".") else { continue }
        let section = name[..<dot]
        if section.hasPrefix("filter.") {
            config["\(section).clean"] = ""
            config["\(section).process"] = ""
            config["\(section).required"] = "false"
        } else if section.hasPrefix("hook.") {
            config["\(section).enabled"] = "false"
        }
    }
    guard let paths = git(["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-path", "index",
                           "--git-path", "objects"], in: folder)?.first?.split(separator: "\n").map(String.init),
          paths.count == 3 else { return nil }
    let index = scratch.appendingPathComponent("index").path, objects = scratch.appendingPathComponent("objects").path
    do {
        try files.createDirectory(atPath: objects, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if files.fileExists(atPath: paths[1]) { try files.copyItem(atPath: paths[1], toPath: index) }
    } catch { return nil }
    // Git splits unquoted alternate directories at colons, even inside a folder name.
    let source = paths[2].replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    environment.merge(["GIT_INDEX_FILE": index, "GIT_OBJECT_DIRECTORY": objects,
                       "GIT_ALTERNATE_OBJECT_DIRECTORIES": "\"\(source)\""]) { $1 }

    // A checkpoint also holds files that were untracked then. Mark untracked files in the copied index,
    // so that one diff compares them too. Otherwise each unchanged one looks deleted.
    let diff = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-relative", "--no-color",
                "--ignore-submodules=dirty", "-z"]
    guard git(["add", "--intent-to-add", "--", "."], in: paths[0]) != nil,
          let changed = git(diff + ["--name-only", ref, "--"], in: paths[0], max: 1 << 16, partial: true) else { return nil }
    if changed.isEmpty { return [:] }
    var result = Dictionary(changed.map { ($0, 0) }) { first, _ in first }
    // Slow or unreadable file contents cannot invalidate the list of changed paths.
    guard let counts = git(diff + ["--numstat", ref, "--"] + changed, in: paths[0]) else { return result }
    for line in counts {
        let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count == 3 else { return nil }
        result[String(fields[2])] = (Int(fields[0]) ?? 0) + (Int(fields[1]) ?? 0)
    }
    return result
}

/// Runs Git without a shell and returns its NUL-separated output. Too much output is an error, unless a partial list is enough.
private func run(_ arguments: [String], in directory: String, _ environment: [String: String], max: Int, partial: Bool,
                 until end: Date) -> [String]? {
    let process = Process(), output = Pipe(), exited = DispatchSemaphore(value: 0)
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.terminationHandler = { _ in exited.signal() }
    guard (try? process.run()) != nil else { return nil }
    // Every lock is in the scratch folder, so a kill leaves nothing behind in the repository.
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    let input = output.fileHandleForReading.fileDescriptor
    var data = Data(), buffer = [UInt8](repeating: 0, count: 1 << 16)
    while data.count <= max {
        var ready = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
        let left = end.timeIntervalSinceNow
        guard left > 0, poll(&ready, 1, Int32(left * 1000) + 1) > 0 else { return nil }
        let count = read(input, &buffer, buffer.count)
        guard count >= 0 else { return nil }
        if count == 0 {
            guard exited.wait(timeout: .now() + Swift.max(0, end.timeIntervalSinceNow)) == .success,
                  process.terminationStatus == 0 else { return nil }
            return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        }
        data.append(contentsOf: buffer[..<count])
    }
    return partial ? data.prefix(max).split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) } : nil
}
