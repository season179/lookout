// Finds folders that gained new files between two times, from the file-event history that macOS keeps.
// Best effort. It never reports deleted files, growth of older files, swap or snapshots.
import CoreServices
import Foundation

struct RecentGroup: Codable, Equatable {
    let name: String
    let bytes: Int
}

struct RecentReport: Codable, Equatable {
    let groups: [RecentGroup]
    /// True when the search is known to have skipped or lost something. False does not prove the list is complete.
    let partial: Bool
}

struct RecentRoot {
    let path: String  // Absolute, with no symlinks.
    let label: String
    let depth: Int  // Folder levels to show below the label.
    var ownedOnly = false
    var skipped: [String] = []  // Folders below the root that are never opened or inspected.
}

/// Returns the encoded report for files born from `start` to `end` (Unix seconds, inclusive), or nil on failure.
func recentFiles(start: Int64, end: Int64) -> Data? {
    guard let roots = recentRoots(), let report = recentReport(roots: roots, start: start, end: end) else { return nil }
    return try? JSONEncoder().encode(report)
}

/// The user's home and temporary folders. Folders that macOS guards with a privacy prompt are skipped.
private func recentRoots() -> [RecentRoot]? {
    func real(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
    guard let user = getpwuid(getuid()), let home = real(String(cString: user.pointee.pw_dir)), home != "/" else { return nil }
    let library = [
        "Accounts", "Application Support/AddressBook", "Application Support/CallHistoryDB",
        "Application Support/CallHistoryTransactions", "Application Support/CloudDocs",
        "Application Support/com.apple.TCC", "Application Support/FileProvider", "Application Support/Knowledge",
        "Application Support/MobileSync", "Autosave Information", "Biome", "Calendars", "CloudStorage", "Containers",
        "Cookies", "Daemon Containers", "DuetExpertCenter", "Group Containers", "HomeKit", "IdentityServices", "Mail",
        "Messages", "Metadata/CoreSpotlight", "Mobile Documents", "PersonalizationPortrait", "Reminders", "Safari",
        "Sharing", "StatusKit", "Suggestions", "Trial", "Weather",
    ].map { "Library/" + $0 }
    var roots = [
        RecentRoot(path: home, label: "~", depth: 3,
                   skipped: ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", ".Trash"] + library),
        RecentRoot(path: "/private/tmp", label: "/tmp", depth: 2, ownedOnly: true),
        RecentRoot(path: "/private/var/tmp", label: "/var/tmp", depth: 2, ownedOnly: true),
    ]
    for (key, label) in [(_CS_DARWIN_USER_TEMP_DIR, "Temporary files"), (_CS_DARWIN_USER_CACHE_DIR, "Temporary caches")] {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(key, &buffer, buffer.count) > 0, let path = real(String(cString: buffer)) else { continue }
        roots.append(RecentRoot(path: path, label: label, depth: 2, ownedOnly: true))
    }
    return roots
}

/// Searches `roots`, which must not overlap. The first root chooses the volume.
func recentReport(roots: [RecentRoot], start: Int64, end: Int64, budget: Double = 5) -> RecentReport? {
    guard start > 0, end >= start, budget > 0, let first = roots.first else { return nil }
    let began = DispatchTime.now()
    var volume = stat()
    guard lstat(first.path, &volume) == 0 else { return nil }
    let device = volume.st_dev
    let usable = roots.filter { var s = stat(); return lstat($0.path, &s) == 0 && s.st_dev == device }
    // The history keeps events, not times. macOS returns an event ID safely before `start`; birth times do the rest.
    let since = FSEventsGetLastEventIdForDeviceBeforeTime(device, CFAbsoluteTime(start))
    guard since > 0, FSEventsCopyUUIDForDevice(device) != nil,
          let history = readHistory(usable.map(\.path), since: since, deadline: began + budget * 0.7) else { return nil }

    var search = RecentSearch(roots: usable, device: device, start: Int(start), end: Int(end), deadline: began + budget)
    search.partial = history.partial || usable.count < roots.count
    let events = history.paths.sorted { $0.key < $1.key }  // A stable order gives a hard-linked file one stable folder.
    for (path, flags) in events where !search.expired() { search.inspect(path, flags) }
    // A renamed folder has one event; the files inside it have none at their new path.
    for (path, flags) in events where flags & folder != 0 && flags & renamed != 0 {
        if search.expired() { break }
        search.walk(path)
    }
    let groups = search.totals.map { RecentGroup(name: $0.key, bytes: $0.value) }
        .sorted { ($1.bytes, $0.name) < ($0.bytes, $1.name) }
    return RecentReport(groups: Array(groups.prefix(10)), partial: search.partial)
}

private let created = UInt32(kFSEventStreamEventFlagItemCreated)
private let renamed = UInt32(kFSEventStreamEventFlagItemRenamed)
private let folder = UInt32(kFSEventStreamEventFlagItemIsDir)
private let linked = UInt32(kFSEventStreamEventFlagItemIsHardlink | kFSEventStreamEventFlagItemCloned)

private struct RecentSearch {
    let roots: [RecentRoot], device: dev_t, start: Int, end: Int, deadline: DispatchTime
    var totals: [String: Int] = [:]
    var partial = false
    private var seen: Set<UInt64> = []

    init(roots: [RecentRoot], device: dev_t, start: Int, end: Int, deadline: DispatchTime) {
        (self.roots, self.device, self.start, self.end, self.deadline) = (roots, device, start, end, deadline)
    }

    mutating func expired() -> Bool {
        guard DispatchTime.now() >= deadline else { return false }
        partial = true
        return true
    }

    /// Returns the root and the names below it, or nil outside the roots and in skipped folders.
    private mutating func locate(_ path: String, _ flags: UInt32) -> (RecentRoot, [Substring])? {
        guard let root = roots.first(where: { path.hasPrefix($0.path + "/") }) else { return nil }
        let rest = path.dropFirst(root.path.count + 1)
        if root.skipped.contains(where: { rest == $0 || rest.hasPrefix($0 + "/") }) {
            if flags & (created | renamed) != 0 { partial = true }
            return nil
        }
        return (root, rest.split(separator: "/"))
    }

    /// Reads attributes only. A symlink anywhere in the path makes the call fail, so nothing leaves the roots.
    private mutating func attributes(_ path: String) -> stat? {
        var s = stat()
        if fstatat(AT_FDCWD, path, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0 { return s.st_dev == device ? s : nil }
        if ![ENOENT, ENOTDIR, ELOOP].contains(errno) { partial = true }
        return nil
    }

    mutating func inspect(_ path: String, _ flags: UInt32) {
        guard let (root, names) = locate(path, flags), let s = attributes(path), s.st_mode & S_IFMT == S_IFREG,
              !root.ownedOnly || s.st_uid == getuid() else { return }
        let born = s.st_birthtimespec.tv_sec
        if born < start {
            // Unpacking an archive can give a new file an old birth time. Admit the doubt; do not guess.
            if flags & created != 0, flags & linked == 0, (start...end).contains(s.st_ctimespec.tv_sec) { partial = true }
            return
        }
        guard born <= end, s.st_blocks > 0 else { return }
        guard s.st_mtimespec.tv_sec <= end else { partial = true; return }  // Its size at `end` is unknown.
        guard seen.insert(s.st_ino).inserted else { return }
        let shown = names.dropLast().prefix(root.depth).map(readable)
        totals[([root.label] + shown).joined(separator: "/"), default: 0] += Int(s.st_blocks) * 512
    }

    mutating func walk(_ top: String) {
        guard locate(top, renamed) != nil, let s = attributes(top), s.st_mode & S_IFMT == S_IFDIR,
              let name = strdup(top) else { return }
        defer { free(name) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [name, nil]
        guard let tree = fts_open(&arguments, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { partial = true; return }
        defer { fts_close(tree) }
        while !expired(), let entry = fts_read(tree) {
            let path = String(cString: entry.pointee.fts_path)
            switch Int32(entry.pointee.fts_info) {
            case FTS_D: if locate(path, renamed) == nil { fts_set(tree, entry, FTS_SKIP) }
            case FTS_F: inspect(path, 0)
            case FTS_DNR, FTS_ERR, FTS_NS: partial = true
            default: break
            }
        }
    }
}

/// Folder names are untrusted: keep them on one line, visible and short.
private func readable(_ name: Substring) -> String {
    let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
    let clean = String(String.UnicodeScalarView(name.unicodeScalars.map { hidden.contains($0.properties.generalCategory) ? "?" : $0 }))
    return clean.count > 60 ? clean.prefix(59) + "…" : clean
}

private final class RecentHistory {
    static let limit = 500_000
    var paths: [String: UInt32] = [:]
    var partial = false
    let done = DispatchSemaphore(value: 0)
}

/// Replays past events, then stops. It does not keep watching.
private func readHistory(_ roots: [String], since: FSEventStreamEventId, deadline: DispatchTime) -> RecentHistory? {
    let history = RecentHistory()
    var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(history).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
    let receive: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        let history = Unmanaged<RecentHistory>.fromOpaque(info!).takeUnretainedValue()
        let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        let lost = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped)
        for i in 0..<count {
            if flags[i] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { history.done.signal(); return }
            if flags[i] & lost != 0 { history.partial = true }
            if history.paths.count >= RecentHistory.limit { history.partial = true; history.done.signal(); return }
            history.paths[String(cString: names[i]), default: 0] |= flags[i]
        }
    }
    // Narrow roots matter: a stream on "/" silently returned fewer past events than one on each folder.
    guard let stream = FSEventStreamCreate(nil, receive, &context, roots as CFArray, since, 0,
                                           UInt32(kFSEventStreamCreateFlagFileEvents)) else { return nil }
    let queue = DispatchQueue(label: "lookout.recent")
    FSEventStreamSetDispatchQueue(stream, queue)
    let started = FSEventStreamStart(stream)
    let finished = started && history.done.wait(timeout: deadline) == .success
    // Stop on the callback queue, so no callback can run after this function returns.
    queue.sync {
        if started { FSEventStreamStop(stream) }
        FSEventStreamInvalidate(stream)
    }
    FSEventStreamRelease(stream)
    if !finished { history.partial = true }
    return started ? history : nil
}
