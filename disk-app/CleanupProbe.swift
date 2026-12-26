// Finds Clove clones that wait for cleanup, and what still uses them. It only reads. It never runs clove, whose commands have side effects.
import Foundation

/// Lists every live clone. It inspects processes, T3 and Docker only for a clone that is pending, that failed in this
/// scan, or whose ID is in `recheck`. Other clones have no holders and unknown activity.
///
/// `complete` covers the clone list and the log. Missing evidence about one clone makes only its activity unknown.
/// The first scan (`previousLog` nil) starts at the end of the log, so old failures are not reported.
func probeCleanup(home: URL, now: Int, previousLog: CleanupCursor?, recheck: Set<String> = []) -> CleanupSample {
    probeCleanup(home: home, previousLog: previousLog, recheck: recheck, sources: .live)
}

/// Where evidence comes from. Every source returns nil when it cannot give a full answer.
struct CleanupSources {
    /// Local volumes: mount point to device number.
    var mounts: () -> [String: UInt32]?
    /// Processes with a reference to each of the given volumes, by mount point.
    var users: ([String: UInt32]) -> [String: [CleanupUser]]?
    /// The folder of each T3 thread that is working or waits for an answer.
    var threads: (_ home: String) -> [String]?
    /// The Mac folders that running containers mount.
    var containers: (_ home: String) -> [CleanupMount]?
}

struct CleanupUser: Equatable {
    var pid: Int
    var app: String
    var workingDirectory = false
    var files = 0
    var writing = 0  // Open files that it can write.
    var folders = 0
    var other = 0
    /// A background app that runs apart from any shell or editor and was not given this folder.
    var shared = false

    var incidental: Bool { shared && workingDirectory && files + writing + folders + other == 0 }

    var reference: String {
        func count(_ n: Int, _ one: String, _ many: String) -> String? { n == 0 ? nil : n == 1 ? "1 \(one)" : "\(n) \(many)" }
        return [workingDirectory ? "working directory" : nil, count(writing, "file open for writing", "files open for writing"),
                count(files, "open file", "open files"),
                count(folders, "open folder", "open folders"), count(other, "other reference", "other references")]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

struct CleanupMount: Equatable {
    let container: String
    let source: String
}

func probeCleanup(home: URL, previousLog: CleanupCursor?, recheck: Set<String>, sources: CleanupSources) -> CleanupSample {
    guard let root = realPath(home.path) else { return CleanupSample(observations: [], complete: false, log: previousLog) }
    var (clones, complete) = cloneList(root, known: recheck)
    let log = CleanupLog.read(root + "/.clove/logs/dev.clove.prs.log", from: previousLog)
    let failed = Set(clones.filter(log.failed).map(\.id))
    let targets = clones.filter { $0.pending || failed.contains($0.id) || recheck.contains($0.id) }

    var evidence = CleanupEvidence()
    if !targets.isEmpty {
        evidence.threads = sources.threads(root)?.map(pathParts)
        evidence.containers = sources.containers(root)?.map { ($0.container, pathParts($0.source)) }
        evidence.mounts = sources.mounts()
        if let mounts = evidence.mounts {
            // Only a mount point selects one volume. The home volume itself is never a target.
            let volumes = mounts.filter { mount, _ in mount != "/" && !contains(mount, root) && targets.contains { $0.mount == mount } }
            evidence.users = volumes.isEmpty ? [:] : sources.users(volumes)
            // A volume that changed during the check has no usable answer.
            let after = sources.mounts()
            evidence.unstable = Set(volumes.filter { after?[$0.key] != $0.value }.keys)
        }
    }

    let checked = Set(targets.map(\.id))
    let observations = clones.compactMap { clone -> CleanupObservation? in
        guard checked.contains(clone.id) else { return clone.observation(failed: false, [], .unknown, "Not checked. No cleanup is waiting.") }
        // Clove can finish, cancel or request the cleanup, or reuse the name, during the scan.
        var clone = clone
        switch readClone(root, repo: clone.repo, name: clone.name) {
        case .clone(let current) where current.id == clone.id: clone = current
        case .clone, .absent: return nil
        case .damaged, .unidentified: complete = false  // Unreadable data does not prove that the clone is gone.
        }
        let (users, activity, detail) = evidence.judge(clone)
        let holders = users.prefix(50).map { CleanupHolder(pid: $0.pid, app: $0.app, reference: $0.reference) }
        return clone.observation(failed: failed.contains(clone.id), holders, activity, detail)
    }
    return CleanupSample(observations: observations, complete: complete && log.readable, log: log.cursor)
}

// MARK: - What the evidence means

struct CleanupEvidence {
    var mounts: [String: UInt32]?
    var users: [String: [CleanupUser]]?
    var unstable: Set<String> = []
    // Paths are split once per scan, because each is compared with every target.
    var threads: [[String]]?
    var containers: [(container: String, source: [String])]?

    /// Proof of work wins: a T3 run, a container mount or a file open for writing. Without it, one missing source means unknown. Only incidental references are likely idle.
    fileprivate func judge(_ clone: CleanupClone) -> ([CleanupUser], CleanupActivity, String) {
        let mounted = mounts?[clone.mount] != nil
        let seen = mounts == nil || unstable.contains(clone.mount) ? nil : mounted ? users?[clone.mount] ?? (users == nil ? nil : []) : []
        let holders = (seen ?? []).sorted { $0.pid < $1.pid }

        let folder = pathParts(clone.mount)
        let working = (threads ?? []).filter { $0.starts(with: folder) }.count
        let inside = names((containers ?? []).filter { $0.source.starts(with: folder) }.map(\.container))
        let writers = names(holders.filter { $0.writing > 0 }.map(\.app))
        if working > 0 || !inside.isEmpty || !writers.isEmpty {
            return (holders, .active, [
                working > 0 ? "T3 has \(working == 1 ? "1 thread" : "\(working) threads") at work in this folder." : nil,
                inside.isEmpty ? nil : "Running containers mount this folder: \(inside).",
                writers.isEmpty ? nil : "Files here are open for writing in: \(writers).",
            ].compactMap { $0 }.joined(separator: " "))
        }
        let missing = [seen == nil ? "open files" : nil, threads == nil ? "T3 activity" : nil,
                       containers == nil ? "Docker containers" : nil].compactMap { $0 }
        guard missing.isEmpty else {
            return (holders, .unknown, "Lookout could not check \(missing.joined(separator: " or ")). The folder may be in use.")
        }

        let around = names((containers ?? []).filter { folder.starts(with: $0.source) }.map(\.container))
        if !around.isEmpty {
            return (holders, .uncertain, "Running containers mount a parent of this folder and may use it: \(around).")
        }
        let quiet = "Found no T3 work or container mount here."
        guard !holders.isEmpty else {
            return ([], .uncertain, (mounted ? "Found no process that uses this folder. Lookout cannot see processes of other users. "
                : "The volume of this folder is not mounted. ") + quiet)
        }
        if holders.allSatisfy(\.incidental) {
            return (holders, .likely, "Used only as a working directory, by background apps without a terminal: "
                + "\(names(holders.map(\.app))). They have no file or folder open here. \(quiet)")
        }
        let possible = names(holders.filter { !$0.incidental }.map(\.app))
        return (holders, .uncertain, "Possible work or unsaved changes in: \(possible). \(quiet)")
    }
}

private func names(_ all: [String]) -> String {
    let unique = Set(all).sorted()
    return unique.prefix(5).joined(separator: ", ") + (unique.count > 5 ? " and \(unique.count - 5) more" : "")
}

/// The folder names in a path. A path is a folder or is below it when its parts start with the parts of the folder.
/// The default macOS file system ignores case.
private func pathParts(_ path: String) -> [String] { path.lowercased().split(separator: "/").map(String.init) }

private func contains(_ folder: String, _ path: String) -> Bool { pathParts(path).starts(with: pathParts(folder)) }

// MARK: - Clones

private struct CleanupClone {
    let id: String, repo: String, name: String
    let path: String  // As Clove wrote it, also in its log.
    let mount: String  // With symlinks resolved, as the kernel reports it.
    let pending: Bool

    func observation(failed: Bool, _ holders: [CleanupHolder], _ activity: CleanupActivity, _ detail: String) -> CleanupObservation {
        CleanupObservation(id: id, repo: repo, name: name, path: path, pending: pending, failed: failed,
                           holders: holders, activity: activity, detail: detail)
    }
}

private enum CleanupEntry {
    case clone(CleanupClone)
    case absent
    case unidentified  // The folder has no metadata or ID. Clove can leave a half-made clone.
    case damaged
}

/// `known` holds IDs from earlier scans. If one is missing, an unidentified folder in its repository can be that clone.
private func cloneList(_ home: String, known: Set<String>) -> (clones: [CleanupClone], complete: Bool) {
    let top = home + "/.clove/repos"
    guard let repos = folderNames(top, limit: 256) else { return ([], errno == ENOENT) }
    var found: [CleanupClone] = [], complete = true, unidentified: Set<String> = []
    for repo in repos {
        guard let names = folderNames("\(top)/\(repo)/clones", limit: 1024) else {
            if errno != ENOENT { complete = false }
            continue
        }
        for name in names {
            switch readClone(home, repo: repo, name: name) {
            case .clone(let clone): found.append(clone)
            case .absent: break
            case .unidentified: unidentified.insert(repo)
            case .damaged: complete = false
            }
        }
    }
    let lost = known.subtracting(found.map(\.id))
    if lost.contains(where: { id in unidentified.contains { id.hasPrefix($0 + "/") } }) { complete = false }
    return (found, complete)
}

private func readClone(_ home: String, repo: String, name: String) -> CleanupEntry {
    struct Meta: Decodable { let mount: String?, path: String, created_at: Int }
    let folder = "\(home)/.clove/repos/\(repo)/clones/\(name)"
    let metaFile = readFile(folder + "/meta.json", limit: 1 << 20), idFile = readFile(folder + "/id", limit: 256)
    var info = stat()
    // Clove writes an ordinary file. Anything else in its place is not a request.
    let requested = fstatat(AT_FDCWD, folder + "/remove-when-free.json", &info, AT_SYMLINK_NOFOLLOW_ANY) == 0
    if requested ? info.st_mode & S_IFMT != S_IFREG : errno != ENOENT { return .damaged }
    let nameless = [metaFile, idFile].contains { if case .missing = $0 { true } else { false } }
    if nameless {
        guard lstat(folder, &info) == 0 else { return errno == ENOENT ? .absent : .damaged }
        return requested ? .damaged : .unidentified
    }
    guard case .data(let metaData) = metaFile, case .data(let idData) = idFile,
          let meta = try? JSONDecoder().decode(Meta.self, from: metaData) else { return .damaged }
    let id = String(decoding: idData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let path = meta.mount ?? meta.path
    guard !id.isEmpty, id.count <= 64, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
          path.hasPrefix("/"), path.utf8.count < Int(PATH_MAX), plainText(path, path.count) == path else { return .damaged }
    return .clone(CleanupClone(id: "\(repo)/\(id)/\(meta.created_at)", repo: repo, name: name, path: path,
                               mount: realPath(path) ?? path, pending: requested))
}

// MARK: - Log

private struct CleanupLog {
    static let limit = 1 << 20

    var readable = true
    var cursor: CleanupCursor?
    var kept: [String: Set<String>] = [:]  // Clone name to the lines of its failed ejects.

    /// The name alone can repeat in another repository, so the path must match too.
    func failed(_ clone: CleanupClone) -> Bool {
        kept[clone.name]?.contains { $0.contains("diskutil eject \(clone.path) failed") } ?? false
    }

    /// Reads whole lines after the cursor, at most 1 MB per scan. A later scan continues from there.
    static func read(_ path: String, from previous: CleanupCursor?) -> CleanupLog {
        var log = CleanupLog(cursor: previous)
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            // Inode 0 means no log yet, so everything in the next log is new.
            if errno == ENOENT { log.cursor = CleanupCursor(inode: 0, offset: 0) } else { log.readable = false }
            return log
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { log.readable = false; return log }
        let inode = UInt64(info.st_ino), size = UInt64(info.st_size)
        guard let previous else { log.cursor = CleanupCursor(inode: inode, offset: size); return log }
        // A replaced or shortened log starts again.
        let start = previous.inode == inode && previous.offset <= size ? previous.offset : 0
        var bytes = [UInt8](repeating: 0, count: Int(min(size - start, UInt64(limit))))
        let count = pread(fd, &bytes, bytes.count, off_t(start))
        guard count >= 0 else { log.readable = false; return log }
        let end = bytes[..<count].lastIndex(of: 10).map { $0 + 1 } ?? (count == limit ? count : 0)
        log.cursor = CleanupCursor(inode: inode, offset: start + UInt64(end))
        for line in bytes[..<end].split(separator: 10) { log.add(String(decoding: line, as: UTF8.self)) }
        return log
    }

    private mutating func add(_ line: String) {
        let text = line.trimmingCharacters(in: .whitespaces)
        let keptMark = "! auto-prune kept ", prunedMark = "✓ auto-pruned "
        if text.hasPrefix(keptMark), let colon = text.range(of: ": "), text.contains("diskutil eject ") {
            kept[String(text[..<colon.lowerBound].dropFirst(keptMark.count)), default: []].insert(text)
        } else if text.hasPrefix(prunedMark) {
            // An earlier failure belongs to the removed clone, not to a new one with the same name.
            for name in text.dropFirst(prunedMark.count).components(separatedBy: ", ") { kept[name] = nil }
        }
    }
}
