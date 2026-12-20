import Darwin
import Foundation
import SQLite3

struct GuestCodexDatabase {
    private struct OpenFailure: Error {
        let status: Int32
        let systemError: Int32
    }
    static let state = "state_5.sqlite"
    static let history = "thread_history_1.sqlite"
    static let names = [state, history]
    static let stateChecksum =
        "a6862d0af07feb8851ce32e2cc0e470bc8bfd5b851a87d82f5f989604c2bffe11ee2579a80f318bba4612e493175e5e5"
    static let historyChecksum =
        "8f2255e6def60f62d25ab22149f032e89fda0966b6c1e8bbba77b58b56c388b266b5bd9ff89be690a51bb5f906eb5b10"

    // Match the Codex migration policy used by agentctl. The export contains a compacted database.
    private static let threadTables: Set<String> = [
        "threads", "thread_sections", "projects", "project_roots", "thread_spawn_edges", "thread_dynamic_tools",
        "thread_attachments", "thread_read_receipts", "session_model_ids", "backfill_state",
    ]
    private static let resetTables: Set<String> = [
        "remote_control_enrollments", "external_agent_config_imports", "guardian_review_feedback",
        "project_idempotency_keys", "rollout_migration_state", "rollout_migration_skipped_rollouts",
    ]
    private static let historyTables: Set<String> = [
        "thread_turns", "thread_items", "thread_history_projection_state", "thread_realtime_items",
    ]

    private let database: OpaquePointer

    private init(_ url: URL, flags: Int32 = SQLITE_OPEN_READONLY) throws {
        var opened: OpaquePointer?
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else {
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
        let status = sqlite3_open_v2(url.path, &opened, flags, nil)
        guard status == SQLITE_OK, let opened else {
            defer { sqlite3_close(opened) }
            throw OpenFailure(status: status, systemError: sqlite3_system_errno(opened))
        }
        database = opened
    }

    static func export(_ source: URL, to destination: URL) throws -> [String] {
        // The caller has copied the database and its sidecars into this private scratch directory.
        let working = try Self(source, flags: SQLITE_OPEN_READWRITE)
        defer { sqlite3_close(working.database) }
        try working.execute("PRAGMA trusted_schema=OFF")
        try working.execute("PRAGMA journal_mode=DELETE")
        let tables = Set(try working.texts("SELECT name FROM sqlite_schema WHERE type = 'table'"))
        let system: Set<String> = ["_sqlx_migrations", "sqlite_sequence"]
        var paths: [String] = []
        if source.lastPathComponent == state {
            guard tables.isSubset(of: threadTables.union(resetTables).union(system)),
                tables.contains("_sqlx_migrations"), tables.contains("threads"),
                try working.matchesMigration(64, checksum: stateChecksum),
                try !working.hasRows("SELECT 1 FROM thread_attachments LIMIT 1")
            else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
            for table in tables.intersection(resetTables).sorted() {
                try working.execute("DELETE FROM \(table)")
            }
            paths = try working.texts("SELECT rollout_path FROM threads LIMIT 100001")
        } else {
            guard tables.isSubset(of: historyTables.union(system)), tables.contains("_sqlx_migrations"),
                tables.isSuperset(of: ["thread_turns", "thread_items", "thread_history_projection_state"]),
                try working.matchesMigration(11, checksum: historyChecksum)
            else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        }
        guard try working.texts("PRAGMA quick_check") == ["ok"],
            try !working.hasRows("PRAGMA foreign_key_check")
        else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        let output = destination.deletingLastPathComponent().resolvingSymlinksInPath()
            .appending(path: destination.lastPathComponent).path.replacingOccurrences(of: "'", with: "''")
        try working.execute("VACUUM INTO '\(output)'")
        return paths
    }

    private func matchesMigration(_ version: Int, checksum: String) throws -> Bool {
        let recorded = try texts(
            "SELECT lower(hex(checksum)) FROM _sqlx_migrations WHERE version = \(version) AND success = 1")
        guard recorded == [checksum] else { return false }
        return try !hasRows("SELECT 1 FROM _sqlx_migrations WHERE version > \(version)")
    }

    static func containsConversations(_ url: URL) throws -> Bool {
        let db = try Self(url)
        defer { sqlite3_close(db.database) }
        let table = url.lastPathComponent == state ? "threads" : "thread_turns"
        return try db.hasRows("SELECT 1 FROM \(table) LIMIT 1")
    }

    static func needsProjection(_ url: URL) throws -> Bool {
        let db = try Self(url)
        defer { sqlite3_close(db.database) }
        return try db.hasRows("SELECT 1 FROM threads WHERE history_mode = 'paginated' LIMIT 1")
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
    }

    private func hasRows(_ sql: String) throws -> Bool {
        try withStatement(sql) { statement in
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw GuestCodexMigration.Failure(.unsupportedHistory)
            }
        }
    }

    private func texts(_ sql: String) throws -> [String] {
        try withStatement(sql) { statement in
            var values: [String] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return values
                case SQLITE_ROW:
                    guard let value = sqlite3_column_text(statement, 0) else {
                        throw GuestCodexMigration.Failure(.unsupportedHistory)
                    }
                    values.append(String(cString: value))
                default: throw GuestCodexMigration.Failure(.unsupportedHistory)
                }
            }
        }
    }

    private func withStatement<Value>(_ sql: String, _ body: (OpaquePointer) throws -> Value) throws -> Value {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }
}
