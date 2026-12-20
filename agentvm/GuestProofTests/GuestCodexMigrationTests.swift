import Darwin
import Foundation
import SQLite3
import Testing

@testable import AgentVM

struct GuestCodexMigrationTests {
    @Test func copiesTheWholeHomeAndFileSignInWhileKeepingReplacementPackages() throws {
        try withDirectory { root in
            let home = root.appending(path: ".codex")
            let source = root.appending(path: "original")
            let payload = root.appending(path: "payload")
            let replacement = UUID()
            let files = [
                "sessions/2026/12/20/rollout.jsonl": "active transcript",
                "archived_sessions/rollout.jsonl.zst": "archived fixture",
                "auth.json": "synthetic original sign-in",
                "config.toml": "model_provider = \"private\"\n[hooks]\n",
                "state_99.sqlite": "an unknown source schema",
                "state_99.sqlite-wal": "SQLite sidecar bytes",
                "new-codex-feature/nested/data": "an unknown persistent file",
                "manifest.json": "user data with the protocol manifest's name",
                "skills/tool.sh": "#!/bin/sh\n",
                "tmp/user-data": "persistent data alongside command shims",
            ]
            for (path, contents) in files { try put(contents, in: home.appending(path: path)) }
            try put("source binary", in: home.appending(path: "packages/standalone/bin/codex"))
            try put("source shim", in: home.appending(path: "tmp/arg0-macos/codex-arg0original/.lock"))
            try put("legacy shim", in: home.appending(path: "tmp/arg0/codex-arg0original/.lock"))
            try GuestCodexMigration.makeDirectory(home.appending(path: "empty"))
            try FileManager.default.createSymbolicLink(
                atPath: home.appending(path: "linked-skill").path, withDestinationPath: "../project/skill")
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: home.appending(path: "skills/tool.sh").path)
            let backup = worker(role: .export, home: home, payload: payload, replacement: replacement)
            try backup.export()
            let capture = try FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
            #expect(capture.count == files.count + 1)
            for item in capture where item.lastPathComponent.hasPrefix("file-") {
                let permissions = try FileManager.default.attributesOfItem(atPath: item.path)[.posixPermissions] as? Int
                #expect(permissions == 0o600)
            }

            try FileManager.default.moveItem(at: home, to: source)
            let packages = home.appending(path: "packages/standalone/bin/codex")
            try put("replacement binary", in: packages)
            try put("old target default", in: home.appending(path: "config.toml"))
            var restore = worker(role: .import, home: home, payload: payload, replacement: replacement)
            var signInChecks = 0
            restore.requireTargetSignedOut = {
                signInChecks += 1
                let shim = home.appending(path: "tmp/arg0-macos/codex-arg0\(signInChecks)/.lock")
                try put("sign-in probe shim", in: shim)
            }
            try restore.importData()
            try restore.importData()
            #expect(signInChecks == 2)
            for (path, contents) in files {
                #expect(try string(at: home.appending(path: path)) == contents)
                #expect(try string(at: source.appending(path: path)) == contents)
            }
            #expect(try string(at: packages) == "replacement binary")
            #expect(!FileManager.default.fileExists(atPath: home.appending(path: "tmp/arg0-macos").path))
            #expect(!FileManager.default.fileExists(atPath: home.appending(path: "tmp/arg0").path))
            let link = home.appending(path: "linked-skill")
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
            #expect(target == "../project/skill")
            #expect(try home.appending(path: "empty").resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
            #expect(FileManager.default.isExecutableFile(atPath: home.appending(path: "skills/tool.sh").path))
            let mode = try FileManager.default.attributesOfItem(atPath: home.appending(path: "auth.json").path)
            #expect(mode[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test func rejectsDifferentAccountConflictingHistoryAndChangedPayload() throws {
        try withDirectory { root in
            let home = root.appending(path: ".codex")
            let payload = root.appending(path: "payload")
            let relative = "sessions/rollout.jsonl"
            let replacement = UUID()
            try put("source", in: home.appending(path: relative))
            try worker(role: .export, home: home, payload: payload, replacement: replacement).export()
            let other = worker(
                role: .import, home: root.appending(path: "other"), payload: payload, replacement: replacement)
            let account = #expect(throws: GuestCodexMigration.Failure.self) { try other.importData() }
            #expect(account?.outcome == .differentAccount)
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
            try put("corrupted", in: payload.appending(path: "file-1"))
            #expect(throws: GuestCodexMigration.Failure.self) { try restore.importData() }
            #expect(!FileManager.default.fileExists(atPath: home.path))
        }
    }

    @Test func protectsExistingSignInAndHistoryStoredOnlyInSQLite() throws {
        try withDirectory { root in
            let home = root.appending(path: ".codex")
            let payload = root.appending(path: "payload")
            let replacement = UUID()
            let key = home.appending(path: "auth.json")
            try put("synthetic source sign-in", in: key)
            try worker(role: .export, home: home, payload: payload, replacement: replacement).export()
            try put("synthetic replacement sign-in", in: key)
            var restore = worker(role: .import, home: home, payload: payload, replacement: replacement)
            let file = #expect(throws: GuestCodexMigration.Failure.self) { try restore.importData() }
            #expect(file?.outcome == .existingSignIn)
            #expect(try string(at: key) == "synthetic replacement sign-in")

            try FileManager.default.removeItem(at: key)
            restore.requireTargetSignedOut = { throw GuestCodexMigration.Failure(.existingSignIn) }
            let keychain = #expect(throws: GuestCodexMigration.Failure.self) { try restore.importData() }
            #expect(keychain?.outcome == .existingSignIn)

            let known = home.appending(path: "state_16.sqlite")
            var database: OpaquePointer?
            defer { sqlite3_close(database) }
            try #require(sqlite3_open(known.path, &database) == SQLITE_OK)
            let statements = "CREATE TABLE threads (id); INSERT INTO threads VALUES (1);"
            try #require(sqlite3_exec(database, statements, nil, nil, nil) == SQLITE_OK)
            let history = #expect(throws: GuestCodexMigration.Failure.self) { try restore.importData() }
            #expect(history?.outcome == .existingHistory)

            try FileManager.default.removeItem(at: home)
            let absentHome = #expect(throws: GuestCodexMigration.Failure.self) { try restore.importData() }
            #expect(absentHome?.outcome == .existingSignIn)
        }
    }

    @Test func rejectsAnUnsupportedFilesystemObjectWithoutPublishing() throws {
        try withDirectory { root in
            let home = root.appending(path: ".codex")
            let payload = root.appending(path: "payload")
            try GuestCodexMigration.makeDirectory(home)
            try #require(mkfifo(home.appending(path: "fifo").path, 0o600) == 0)
            let backup = worker(role: .export, home: home, payload: payload, replacement: UUID())
            #expect(throws: GuestCodexMigration.Failure.self) { try backup.export() }
            #expect(!FileManager.default.fileExists(atPath: payload.path))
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
}
