import Foundation

/// Separate from disk history so a failed probe never loses a disk event.
/// The scanner and the report window are separate processes. Serialize only
/// the final update, leaving the window usable while probes run.
enum CleanupStore {
    static var home: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory(), isDirectory: true)
    }
    private static var directory: URL { home.appendingPathComponent(".local/state/lookout") }
    private static var file: URL { directory.appendingPathComponent("cleanup.json") }
    private static let limit = 4_000_000

    enum Failure: LocalizedError {
        case busy, invalid, damaged, missing
        var errorDescription: String? {
            switch self {
            case .busy: "Lookout is updating the report. Try again in a moment."
            case .invalid, .damaged: "Lookout cannot read or save the worktree report."
            case .missing: "This worktree is no longer waiting for cleanup."
            }
        }
    }

    private static func checkDirectory() throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid() else { throw Failure.invalid }
    }

    static func load() -> CleanupReport? { try? read() }

    /// Only the scanner can start a new baseline. Never move an inaccessible
    /// file, a link, or a report we could not read in full.
    static func baseline() throws -> CleanupReport? {
        try locked {
            do { return try read() }
            catch Failure.damaged {
                let backup = directory.appendingPathComponent("cleanup.damaged-" + UUID().uuidString)
                guard renamex_np(file.path, backup.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.invalid }
                return nil
            }
        }
    }

    static func read() throws -> CleanupReport? {
        try checkDirectory()
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_size <= limit, info.st_nlink == 1 else { throw Failure.invalid }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count == info.st_size else { throw Failure.invalid }
        let valid = 0..<253_402_300_800
        guard let report = try? JSONDecoder().decode(CleanupReport.self, from: data),
              valid.contains(report.now), report.visibleCount == report.visible.count,
              report.incidents.allSatisfy({ row in
                  [row.seconds, row.firstSeen, row.quietSeconds, row.likelySeconds, row.secondsSinceFailure,
                   row.failures, row.snoozedUntil].allSatisfy(valid.contains)
              }) else { throw Failure.damaged }
        return report
    }

    static func save(_ report: CleanupReport) throws {
        try checkDirectory()
        let data = try JSONEncoder().encode(report)
        guard data.count <= limit else { throw Failure.invalid }
        // Keep the replacement on the same volume and inside Lookout's
        // private directory, including when a window saves a snooze.
        let temporary = directory.appendingPathComponent(".cleanup-" + UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, file.path) == 0 else { throw Failure.invalid }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    static func locked<T>(wait: Bool = true, _ body: () throws -> T) throws -> T {
        try checkDirectory()
        let fd = open(directory.appendingPathComponent("cleanup.lock").path,
                      O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else { throw Failure.invalid }
        // Give a concurrent snooze time to finish before recording a delivered alert.
        let deadline = DispatchTime.now() + 0.5
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard wait, errno == EWOULDBLOCK || errno == EINTR, DispatchTime.now() < deadline else { throw Failure.busy }
            usleep(10_000)
        }
        return try body()
    }

    static func snooze(_ id: String, until: Int) throws {
        try locked(wait: false) {
            guard var report = try read(), let index = report.incidents.firstIndex(where: { $0.id == id })
            else { throw Failure.missing }
            report.incidents[index].snoozedUntil = until
            try save(report)
        }
    }
}

/// Mark only accepted requests as delivered. A later scan can retry after a
/// refusal. Use the same identifier if delivery succeeded just before a crash.
func deliverCleanup(post: (String, String) async throws -> Void) async throws {
    guard let report = try CleanupStore.read() else { return }
    let due = report.due
    guard let first = due.first else { return }
    let identifier = "cleanup-" + first.id
    let apps = Set(due.flatMap { $0.observation.holders.map(\.app) }).sorted()
    let count = due.count == 1 ? "1 worktree is" : "\(due.count) worktrees are"
    let holders = apps.isEmpty ? "Open the report to check the latest evidence." :
        "Open in " + apps.prefix(3).joined(separator: ", ") + (apps.count > 3 ? " and others." : ".")
    try await post(identifier, "\(count) waiting for cleanup. \(holders)")
    let delivered = Set(due.map(\.id))
    try CleanupStore.locked {
        guard var current = try CleanupStore.read() else { return }
        for index in current.incidents.indices where delivered.contains(current.incidents[index].id) {
            current.incidents[index].notified = true
            current.incidents[index].noticeID = identifier
        }
        try CleanupStore.save(current)
    }
}
