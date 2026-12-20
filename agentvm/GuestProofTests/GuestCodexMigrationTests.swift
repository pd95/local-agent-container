import Foundation
import SQLite3
import Testing

@testable import AgentVM

struct GuestCodexMigrationTests {
    @Test func copiesConversationDataAndSafePreferencesWhileKeepingTargetCredentials() throws {
        try withDirectory { root in
            let home = root.appending(path: ".codex")
            let source = root.appending(path: "original")
            let payload = root.appending(path: "payload")
            let replacement = UUID()
            let project = "/Volumes/My Shared Files/Shared Project"
            let rollout = "sessions/2026/12/20/rollout.jsonl"
            let archive = "archived_sessions/rollout.jsonl.zst"
            try put("active transcript", in: home.appending(path: rollout))
            try put("archived fixture", in: home.appending(path: archive))
            try put("original sign-in", in: home.appending(path: "auth.json"))
            try put(
                "model = \"gpt-5\"\nmodel_reasoning_effort = \"high\"\nmodel_provider = \"private\"\n[hooks]\n",
                in: home.appending(path: "config.toml"))
            let state = home.appending(path: GuestCodexDatabase.state)
            try sql(
                """
                \(migration(version: 64, checksum: GuestCodexDatabase.stateChecksum))
                CREATE TABLE threads(rollout_path TEXT, history_mode TEXT, cwd TEXT);
                CREATE TABLE thread_attachments(id TEXT);
                CREATE TABLE remote_control_enrollments(token TEXT);
                INSERT INTO threads VALUES ('\(home.path)/\(rollout)', 'paginated', '\(project)');
                INSERT INTO remote_control_enrollments VALUES ('private enrollment fixture');
                """, at: state)
            try sql(
                """
                \(migration(version: 11, checksum: GuestCodexDatabase.historyChecksum))
                CREATE TABLE thread_turns(id TEXT);
                CREATE TABLE thread_items(id TEXT);
                CREATE TABLE thread_history_projection_state(cursor INTEGER);
                INSERT INTO thread_turns VALUES ('turn');
                """, at: home.appending(path: GuestCodexDatabase.history))
            let backup = worker(role: .export, home: home, payload: payload, replacement: replacement)
            try backup.export()
            #expect(!FileManager.default.fileExists(atPath: payload.appending(path: "auth.json").path))
            #expect(try string(at: home.appending(path: "auth.json")) == "original sign-in")
            let stateBytes = try Data(contentsOf: payload.appending(path: GuestCodexDatabase.state))
            let stored = String(decoding: stateBytes, as: UTF8.self)
            #expect(!stored.contains("private enrollment fixture"))
            #expect(stored.contains(project))

            try FileManager.default.moveItem(at: home, to: source)
            try put("replacement sign-in", in: home.appending(path: "auth.json"))
            try put("model = \"gpt-5.5\"\n[projects]\n", in: home.appending(path: "config.toml"))
            try put("binary", in: home.appending(path: "packages/standalone/bin/codex"))
            let restore = worker(role: .import, home: home, payload: payload, replacement: replacement)
            try restore.importData()
            try restore.importData()
            #expect(try string(at: home.appending(path: rollout)) == "active transcript")
            #expect(try string(at: home.appending(path: archive)) == "archived fixture")
            #expect(try string(at: home.appending(path: "auth.json")) == "replacement sign-in")
            #expect(try string(at: home.appending(path: "packages/standalone/bin/codex")) == "binary")
            let config = try string(at: home.appending(path: "config.toml"))
            #expect(config == "model_reasoning_effort = \"high\"\nmodel = \"gpt-5.5\"\n[projects]\n")
            #expect(try GuestCodexDatabase.containsConversations(home.appending(path: GuestCodexDatabase.history)))
            #expect(try string(at: source.appending(path: rollout)) == "active transcript")
        }
    }

    @Test func rejectsDifferentAccountConflictingHistoryAndChangedPayload() throws {
        try withDirectory { root in
            let home = root.appending(path: ".codex")
            let payload = root.appending(path: "payload")
            let relative = "sessions/rollout.jsonl"
            let replacement = UUID()
            try put("source", in: home.appending(path: relative))
            try sql(
                """
                \(migration(version: 64, checksum: GuestCodexDatabase.stateChecksum))
                CREATE TABLE threads(rollout_path TEXT, history_mode TEXT);
                CREATE TABLE thread_attachments(id TEXT);
                INSERT INTO threads VALUES ('\(home.path)/\(relative)', 'legacy');
                """, at: home.appending(path: GuestCodexDatabase.state))
            try worker(role: .export, home: home, payload: payload, replacement: replacement).export()
            let other = worker(
                role: .import, home: root.appending(path: "other"), payload: payload, replacement: replacement)
            #expect(throws: GuestCodexMigration.Failure.self) { try other.importData() }
            let restore = worker(role: .import, home: home, payload: payload, replacement: replacement)
            let conflict = #expect(throws: GuestCodexMigration.Failure.self) { try restore.importData() }
            #expect(conflict?.outcome == .existingHistory)
            #expect(try string(at: home.appending(path: relative)) == "source")
            try FileManager.default.removeItem(at: home)
            var interrupted = restore
            var checks = 0
            interrupted.requireQuiescence = {
                checks += 1
                if checks == 2 { try put("new destination conversation", in: home.appending(path: relative)) }
            }
            let drift = #expect(throws: GuestCodexMigration.Failure.self) { try interrupted.importData() }
            #expect(drift?.outcome == .existingHistory)
            #expect(try string(at: home.appending(path: relative)) == "new destination conversation")
            try FileManager.default.removeItem(at: home)
            try put("corrupted", in: payload.appending(path: relative))
            #expect(throws: GuestCodexMigration.Failure.self) { try restore.importData() }
            #expect(!FileManager.default.fileExists(atPath: home.path))
        }
    }

    private func worker(role: GuestCodexMigration.Role, home: URL, payload: URL, replacement: UUID)
        -> GuestCodexMigrationFiles
    {
        .init(
            home: home, payload: payload,
            request: .init(id: UUID(), replacement: replacement, boot: UUID(), role: role))
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try GuestCodexMigration.makeDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func put(_ text: String, in file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func string(at file: URL) throws -> String {
        try String(contentsOf: file, encoding: .utf8)
    }

    private func sql(_ statements: String, at url: URL) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        try #require(sqlite3_open(url.path, &handle) == SQLITE_OK)
        try #require(sqlite3_exec(handle, statements, nil, nil, nil) == SQLITE_OK)
    }

    private func migration(version: Int, checksum: String) -> String {
        """
        CREATE TABLE _sqlx_migrations(version INTEGER, success INTEGER, checksum BLOB);
        INSERT INTO _sqlx_migrations VALUES (\(version), 1, x'\(checksum)');
        """
    }
}
