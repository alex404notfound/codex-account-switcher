#if os(macOS)
import Foundation
import SQLite3

/// Desktop caches discovery metadata for cloud conversations, not their history.
/// These are deliberately distinct from LocalChat: they cannot be locally forked.
public struct CachedCloudChat: Equatable, Identifiable, Sendable {
    public let threadID: UUID
    public let hostID: String
    public let ownerAccountID: UUID
    public let ownerDisplayName: String
    public let title: String
    public let projectID: String?
    public let projectName: String?
    public let updatedAt: Date

    public var id: String { "\(hostID):\(threadID.uuidString.lowercased())" }
    public var desktopURL: URL {
        var components = URLComponents()
        components.scheme = "codex"
        components.host = "threads"
        components.path = "/\(threadID.uuidString.lowercased())"
        components.queryItems = [.init(name: "hostId", value: hostID)]
        return components.url!
    }
}

enum CachedCloudChatCatalog {
    struct Owner: Sendable {
        let profile: AccountProfile
        let principal: RendererAccountPrincipal
        var hostID: String { "chatgpt:\(principal.accountID):\(principal.userID)" }
    }

    static func read(home: URL, owners: [Owner]) throws -> [CachedCloudChat] {
        let url = home.appending(path: "sqlite/codex.db")
        guard !owners.isEmpty, FileManager.default.fileExists(atPath: url.path) else { return [] }
        let projects = (try? projectNames(home: home, owners: owners)) ?? [:]
        return try withDatabase(url) { db in
            let sql = """
                SELECT thread_id, display_title, project_id, source_updated_at
                FROM local_thread_catalog
                WHERE host_id = ? AND source_kind = 'chatgpt' AND missing_candidate = 0
                ORDER BY source_updated_at DESC
                """
            return try withStatement(db, sql: sql) { stmt in
                var result: [CachedCloudChat] = []
                // Query only principals verified against registered local credentials.
                // Do not enumerate titles from previously removed accounts.
                for owner in owners {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    guard sqlite3_bind_text(stmt, 1, owner.hostID, -1,
                        unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                        throw CachedCatalogError.unavailable
                    }
                    try eachRow(stmt) {
                        guard let rawID = string(stmt, 0), let id = UUID(uuidString: rawID),
                              let title = string(stmt, 1), sqlite3_column_type(stmt, 3) != SQLITE_NULL else { return }
                        let timestamp = sqlite3_column_double(stmt, 3)
                        guard timestamp.isFinite else { return }
                        let projectID = string(stmt, 2)
                        let project = projectID.flatMap { projects[ProjectKey(host: owner.hostID, project: $0)] }
                        result.append(CachedCloudChat(threadID: id, hostID: owner.hostID,
                            ownerAccountID: owner.profile.id, ownerDisplayName: owner.profile.displayName,
                            title: title, projectID: projectID, projectName: project, updatedAt: Date(timeIntervalSince1970: timestamp)))
                    }
                }
                return result.sorted { $0.updatedAt > $1.updatedAt }
            }
        }
    }

    private struct ProjectKey: Hashable { let host: String; let project: String }
    private struct Backing: Decodable { let accountId: String; let userId: String; let projectId: String }

    private static func projectNames(home: URL, owners: [Owner]) throws -> [ProjectKey: String] {
        let url = home.appending(path: "state_5.sqlite")
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let allowed = Set(owners.map(\.hostID))
        return try withDatabase(url) { db in
            try withStatement(db, sql: "SELECT name, metadata FROM projects") { stmt in
                var result: [ProjectKey: String] = [:]
                try eachRow(stmt) {
                    guard let name = string(stmt, 0), let metadata = string(stmt, 1),
                          let object = try? JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: Any],
                          let raw = object["codex.chatGptBacking"] as? String,
                          let backing = try? JSONDecoder().decode(Backing.self, from: Data(raw.utf8)) else { return }
                    let host = "chatgpt:\(backing.accountId):\(backing.userId)"
                    guard allowed.contains(host) else { return }
                    result[ProjectKey(host: host, project: backing.projectId)] = name
                }
                return result
            }
        }
    }

    private static func withDatabase<T>(_ url: URL, body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { if let db { sqlite3_close(db) } }
        guard status == SQLITE_OK, let db else { throw CachedCatalogError.unavailable }
        sqlite3_busy_timeout(db, 1_000)
        return try body(db)
    }

    private static func withStatement<T>(_ db: OpaquePointer, sql: String,
                                         body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CachedCatalogError.unavailable
        }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    private static func eachRow(_ stmt: OpaquePointer, body: () throws -> Void) throws {
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try body()
            case SQLITE_DONE: return
            default: throw CachedCatalogError.unavailable
            }
        }
    }

    private static func string(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(stmt, index).map { String(cString: $0) }
    }
}

enum CachedCatalogError: LocalizedError {
    case unavailable
    var errorDescription: String? { "The locally cached cloud-chat catalog is unavailable." }
}
#endif
