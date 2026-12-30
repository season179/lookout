// The private files of the OrbStack cleanup, and its only connection to Docker.
import Foundation

/// `orbstack-policy.json` holds the user's choices and `orbstack-state.json` holds what the checks did. Each has its own
/// lock, apart from the disk report, so a slow engine never blocks a disk sample.
enum OrbstackStore {
    static let settingsFile = "orbstack-policy.json", stateFile = "orbstack-state.json"
    static let settingsLock = "orbstack-policy.lock", checkLock = "orbstack.lock"
    private static let limit = 1_000_000

    enum Failure: LocalizedError {
        case busy, unsafe(String), damaged(String)
        var errorDescription: String? {
            switch self {
            case .busy: "Another OrbStack cleanup command is running. Try again in a moment."
            case .unsafe(let name): "Lookout cannot safely read or write \(name)."
            case .damaged(let name): "\(name) is damaged."
            }
        }
    }

    static var directory: URL { CleanupStore.home.appendingPathComponent(".local/state/lookout") }
    static func path(_ name: String) -> String { directory.appendingPathComponent(name).path }

    static func settings() throws -> OrbstackSettings? {
        guard let settings: OrbstackSettings = try read(settingsFile) else { return nil }
        guard settings.isValid else { throw Failure.damaged(settingsFile) }
        return settings
    }

    static func state() throws -> OrbstackState? {
        guard let state: OrbstackState = try read(stateFile) else { return nil }
        guard state.isValid else { throw Failure.damaged(stateFile) }
        return state
    }

    /// Creates the private folder that `lookout scan` also uses.
    static func prepare() throws {
        try checkDirectory(new: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try checkDirectory()
        guard chmod(directory.path, 0o700) == 0 else { throw Failure.unsafe(directory.path) }
    }

    /// Each folder below the home folder must be real and belong to this user, so nobody can lead Lookout to other files.
    /// `new`: a folder can still be missing.
    private static func checkDirectory(new: Bool = false) throws {
        for folder in [".local", ".local/state", ".local/state/lookout"].map({ CleanupStore.home.appendingPathComponent($0).path }) {
            var info = stat()
            if lstat(folder, &info) != 0, errno == ENOENT, new { return }
            guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw Failure.unsafe(folder) }
        }
    }

    /// Nil when there is no file. It never follows a link.
    private static func read<T: Decodable>(_ name: String) throws -> T? {
        var info = stat()
        let fd = open(path(name), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        // Without a file, cleanup is off, and then the folders do not matter.
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unsafe(name) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try checkDirectory()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else {
            throw Failure.unsafe(name)
        }
        guard info.st_size <= limit, let data = try? handle.read(upToCount: limit + 1), data.count == info.st_size,
              let value = try? JSONDecoder().decode(T.self, from: data) else { throw Failure.damaged(name) }
        return value
    }

    static func save(_ value: some Encodable, _ name: String) throws {
        try checkDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        let temporary = path(".orbstack-" + UUID().uuidString)
        let fd = data.count <= limit ? open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600) : -1
        guard fd >= 0 else { throw Failure.unsafe(name) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard rename(temporary, path(name)) == 0 else { throw Failure.unsafe(name) }
        } catch {
            unlink(temporary)
            throw Failure.unsafe(name)
        }
    }

    /// Keeps a damaged file beside the new one, so nothing is lost.
    static func setAside(_ name: String) throws {
        guard renamex_np(path(name), path(name + ".damaged-" + UUID().uuidString), UInt32(RENAME_EXCL)) == 0 else {
            throw Failure.unsafe(name)
        }
    }

    /// Only looks, so it never creates the lock file.
    static func isLocked(_ name: String) -> Bool {
        let fd = open(path(name), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    static func locked<T>(_ name: String, wait seconds: Double, _ body: () throws -> T) throws -> T {
        try checkDirectory()
        let fd = open(path(name), O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unsafe(name) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else {
            throw Failure.unsafe(name)
        }
        let deadline = DispatchTime.now() + seconds
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw Failure.unsafe(name) }
            guard DispatchTime.now() < deadline else { throw Failure.busy }
            usleep(20_000)
        }
        return try body()
    }
}

/// Talks only to the user's own OrbStack socket. No setting, argument, variable or Docker context can select another engine.
final class OrbstackSocket {
    private struct Identity: Equatable { let device: Int32, inode: UInt64, changed: Int }
    private let path = CleanupStore.home.path + "/.orbstack/run/docker.sock"
    private var first: Identity?

    /// Nil unless each folder and the socket belong to this user and no part is a link.
    private func identity() -> Identity? {
        var info = stat()
        let home = CleanupStore.home.path
        for folder in [home, home + "/.orbstack", home + "/.orbstack/run"] {
            guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { return nil }
        }
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { return nil }
        return Identity(device: info.st_dev, inode: info.st_ino, changed: info.st_ctimespec.tv_sec)
    }

    func request(_ method: String, _ resource: String, _ limit: Double) -> OrbstackReply {
        let seconds = max(limit, 0.1)  // For curl, 0.0 means no limit.
        guard let before = identity() else { return .unsent("OrbStack is not running, or its socket is not safe to use.") }
        guard before == first ?? before else { return .unsent("OrbStack started again during the check.") }
        first = before
        // The fixed version keeps the meaning of each answer when OrbStack updates Docker.
        let result = runTool("/usr/bin/curl", ["-q", "-gsS", "--noproxy", "*", "--proto", "=http", "--max-time", String(format: "%.1f", seconds),
                                               "--max-filesize", "8388608", "--unix-socket", path, "-X", method, "-w", "\n%{http_code}",
                                               "http://localhost/v1.52" + resource], seconds: seconds + 0.5, limit: 8_388_700)
        guard let result else { return .lost("it took too long or was too large.") }
        // Exit code 7: curl could not connect.
        guard result.status != 7 else { return .unsent("OrbStack is not running.") }
        guard identity() == before else { return .lost("the OrbStack socket changed.") }
        guard result.status == 0 else {
            return .lost(result.status == 28 ? "it took too long." : result.status == 63 ? "it was too large." : "the connection broke.")
        }
        guard let line = result.output.lastIndex(of: 10), let code = Int(String(decoding: result.output[(line + 1)...], as: UTF8.self)),
              (100...599).contains(code) else { return .lost("it was not valid.") }
        return .answer(code, result.output[..<line])
    }
}

func orbstackSteady() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

func orbstackClock() -> OrbstackState.Clock {
    var text = [CChar](repeating: 0, count: 64), size = 64
    let boot = sysctlbyname("kern.bootsessionuuid", &text, &size, nil, 0) == 0 ? String(cString: text) : ""
    return OrbstackState.Clock(boot: boot, wall: Int(Date().timeIntervalSince1970), steady: Int(orbstackSteady()))
}

extension OrbstackHost {
    static var live: Self {
        let socket = OrbstackSocket()
        return Self(
            get: { socket.request("GET", $0, $1) },
            delete: { socket.request("DELETE", $0, $1) },
            wall: { Date().timeIntervalSince1970 },
            steady: orbstackSteady,
            freeSpace: {
                var info = statfs()
                guard statfs(CleanupStore.home.path, &info) == 0 else { return nil }
                return Int(info.f_bavail) * Int(info.f_bsize)
            },
            home: CleanupStore.home.path,
            clock: orbstackClock,
            settings: { try OrbstackStore.settings() },
            state: {
                do { return try OrbstackStore.state() } catch OrbstackStore.Failure.damaged { throw OrbstackProblem.damaged("The record of earlier checks is damaged.") }
            },
            setAside: { try OrbstackStore.setAside(OrbstackStore.stateFile) },
            exclusive: { body in
                // Without this gap, a check with many removals could keep a waiting disable or keep command out.
                usleep(100_000)
                try OrbstackStore.locked(OrbstackStore.settingsLock, wait: 2, body)
            },
            save: { try OrbstackStore.save($0, OrbstackStore.stateFile) })
    }
}
