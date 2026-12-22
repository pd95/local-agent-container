import Darwin
import Foundation
import SQLite3

enum GuestCodexDatabase {
    static func isHistoryStore(_ path: String) -> Bool {
        path.range(of: #"^(state|thread_history)_[0-9]+\.sqlite$"#, options: .regularExpression) != nil
    }

    static func containsConversations(_ url: URL) throws -> Bool {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else {
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
        var opened: OpaquePointer?
        defer { sqlite3_close(opened) }
        guard sqlite3_open_v2(url.path, &opened, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let opened else {
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
        let table = url.lastPathComponent.lowercased().hasPrefix("state_") ? "threads" : "thread_turns"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(opened, "SELECT 1 FROM \(table) LIMIT 1", -1, &statement, nil) == SQLITE_OK,
            let statement
        else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
    }
}
