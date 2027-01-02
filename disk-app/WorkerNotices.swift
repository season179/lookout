import Foundation

/// The notifications about worker approvals that should be on screen now. The worker monitor decides that and sends it
/// through standard input. This app shows them, because it has the permission and does not need T3.
struct WorkerNotices: Decodable {
    /// `thread` is the title of the lead's thread, or empty.
    struct Notice: Decodable, Equatable { let id, thread, text: String }
    static let prefix = "approval-", limit = 1_000_000

    let show: [Notice]
    /// The IDs in `show`, and those of earlier notifications that still apply.
    let keep: Set<String>

    /// Nil unless every value is usable, so a damaged request changes nothing.
    static func parse(_ data: Data) -> WorkerNotices? {
        guard data.count <= limit, let wanted = try? JSONDecoder().decode(WorkerNotices.self, from: data),
              wanted.keep.allSatisfy({ $0.hasPrefix(prefix) && UUID(uuidString: String($0.dropFirst(prefix.count))) != nil }),
              wanted.show.allSatisfy({ wanted.keep.contains($0.id) && !$0.text.isEmpty && $0.text.count <= 400 && $0.thread.count <= 100 }),
              Set(wanted.show.map(\.id)).count == wanted.show.count else { return nil }
        return wanted
    }

    /// Withdraws what no longer applies, and then shows what is not on screen yet. An earlier attempt can have succeeded
    /// without a record of it, so the same notification never comes twice.
    func apply(present: [String], withdraw: ([String]) async -> Void, post: (Notice) async throws -> Void) async throws {
        let old = present.filter { $0.hasPrefix(Self.prefix) && !keep.contains($0) }
        if !old.isEmpty { await withdraw(old) }
        for notice in show where !present.contains(notice.id) { try await post(notice) }
    }
}
