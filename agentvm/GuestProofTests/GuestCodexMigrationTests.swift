import Darwin
import Foundation
import SQLite3
import Testing

@testable import AgentVM

struct GuestCodexMigrationTests {
    @Test func resumesAnExportAndUsesItsPublishedPayloadWithoutRepeatingTheCopy() throws {
        try withDirectory { root in
            let home = root.appending(path: ".codex")
            let payload = root.appending(path: "payload")
            let request = GuestCodexMigration.Request(
                id: UUID(), replacement: UUID(), boot: UUID(), role: .export, recoveryVersion: 1)
            let staged = root.appending(path: "export-\(request.id)")
            try put("partial", in: staged.appending(path: "file-0"))
            try put("original settings", in: home.appending(path: "config.toml"))
            var files = GuestCodexMigrationFiles(home: home, payload: payload, request: request)
            try files.export()
            let published = payload.appending(path: "file-0")
            #expect(try string(at: published) == "original settings")
            #expect(!FileManager.default.fileExists(atPath: staged.path))
            try put("new source settings", in: home.appending(path: "config.toml"))
            files.requireQuiescence = { throw GuestCodexMigration.Failure(.codexOpen) }

            try files.export()
            #expect(try string(at: published) == "original settings")
            #expect(try string(at: home.appending(path: "config.toml")) == "new source settings")
        }
    }

    @Test func recoversAnImportInterruptedAfterTheSwapWithoutReassemblingOrSwappingAgain() throws {
        try withDirectory { root in
            let home = root.appending(path: ".codex")
            let original = root.appending(path: "source/.codex")
            let payload = root.appending(path: "payload")
            let replacement = UUID()
            try put("source settings", in: original.appending(path: "config.toml"))
            try put("replacement settings", in: home.appending(path: "config.toml"))
            let export = worker(role: .export, home: home, payload: payload, replacement: replacement)
            // The two accounts have the same absolute home path in the two VMs.
            try FileManager.default.moveItem(at: home, to: root.appending(path: "replacement-home"))
            try FileManager.default.moveItem(at: original, to: home)
            try export.export()
            try FileManager.default.moveItem(at: home, to: original)
            try FileManager.default.moveItem(at: root.appending(path: "replacement-home"), to: home)
            let request = GuestCodexMigration.Request(
                id: UUID(), replacement: replacement, boot: UUID(), role: .import, recoveryVersion: 1)
            var importer = GuestCodexMigrationFiles(home: home, payload: payload, request: request)
            importer.didPublishImport = { throw GuestCodexMigration.Failure(.failed) }
            #expect(throws: GuestCodexMigration.Failure.self) { try importer.importData() }
            #expect(try string(at: home.appending(path: "config.toml")) == "source settings")
            let backup = try #require(
                try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .first { $0.lastPathComponent.hasPrefix(".agentvm-codex-import-") })
            #expect(try string(at: backup.appending(path: "config.toml")) == "replacement settings")
            try put("edited after swap", in: home.appending(path: "config.toml"))
            try FileManager.default.removeItem(at: payload)

            let reopened = GuestCodexMigrationFiles(home: home, payload: payload, request: request)
            try reopened.importData()
            #expect(try string(at: home.appending(path: "config.toml")) == "edited after swap")
            #expect(try string(at: original.appending(path: "config.toml")) == "source settings")
            #expect(try string(at: backup.appending(path: "config.toml")) == "replacement settings")
            let unrelated = GuestCodexMigration.Request(
                id: UUID(), replacement: replacement, boot: request.boot, role: .import, recoveryVersion: 1)
            let wrongImport = GuestCodexMigrationFiles(home: home, payload: payload, request: unrelated)
            let error = #expect(throws: GuestCodexMigration.Failure.self) { try wrongImport.importData() }
            #expect(error?.outcome == .preservedTarget)
            #expect(try string(at: backup.appending(path: "config.toml")) == "replacement settings")
        }
    }

    @Test(arguments: [0, 1, 2, 3])
    func rebuildsOnlyTheOwnedStageWhenAnImportWasInterruptedBeforeTheSwap(scenario: Int) throws {
        try withDirectory { root in
            let home = root.appending(path: ".codex")
            let settings = home.appending(path: "config.toml")
            let payload = root.appending(path: "payload")
            let paused = root.appending(path: "paused-stage")
            let replacement = UUID()
            try put("source settings", in: settings)
            try put("synthetic auth", in: home.appending(path: "auth.json"))
            try worker(role: .export, home: home, payload: payload, replacement: replacement).export()
            try put("replacement settings", in: settings)
            try FileManager.default.removeItem(at: home.appending(path: "auth.json"))
            let request = GuestCodexMigration.Request(
                id: UUID(), replacement: replacement, boot: UUID(), role: .import, recoveryVersion: 1)
            var importer = GuestCodexMigrationFiles(home: home, payload: payload, request: request)
            var staged: URL?
            importer.requireQuiescence = {
                let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                let candidate = directories.first { $0.lastPathComponent.hasPrefix(".agentvm-codex-import-") }
                if let directory = candidate {
                    try FileManager.default.moveItem(at: directory, to: paused)
                    staged = directory
                    throw GuestCodexMigration.Failure(.failed)
                }
            }
            #expect(throws: GuestCodexMigration.Failure.self) { try importer.importData() }
            let interrupted = try #require(staged)
            try FileManager.default.moveItem(at: paused, to: interrupted)
            #expect(try string(at: settings) == "replacement settings")

            var retry = request
            if scenario != 0 {
                // Match the intent shipped before a capture ID was stored beside the staging identity.
                let intent = root.appending(path: ".agentvm-codex-stage-\(request.id).json")
                let data = try Data(contentsOf: intent)
                var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                legacy.removeValue(forKey: "captureID")
                try JSONSerialization.data(withJSONObject: legacy).write(to: intent, options: .atomic)
                retry = .init(
                    id: UUID(), replacement: replacement, boot: UUID(), role: .import, recoveryVersion: 2,
                    importOrigin: request.stagingOrigin)
            }
            if scenario >= 2 {
                if scenario == 2 {
                    try FileManager.default.moveItem(at: interrupted, to: paused)
                } else {
                    try #require(chmod(interrupted.path, 0o770) == 0)
                }
                let unrelated = interrupted.appending(path: "keep-me")
                try put("unrelated directory", in: unrelated)
                let attempt = GuestCodexMigrationFiles(home: home, payload: payload, request: retry)
                let problem = #expect(throws: GuestCodexMigration.Failure.self) { try attempt.importData() }
                #expect(problem?.outcome == .preservedTarget)
                #expect(try string(at: unrelated) == "unrelated directory")
                #expect(try string(at: settings) == "replacement settings")
                return
            }
            if scenario == 1 {
                var retrying = GuestCodexMigrationFiles(home: home, payload: payload, request: retry)
                var checks = 0
                retrying.requireQuiescence = {
                    checks += 1
                    if checks == 2 { try importer.requireQuiescence() }
                }
                #expect(throws: GuestCodexMigration.Failure.self) { try retrying.importData() }
                try FileManager.default.moveItem(at: paused, to: interrupted)
                retry = .init(
                    id: UUID(), replacement: replacement, boot: UUID(), role: .import, recoveryVersion: 2,
                    importOrigin: request.stagingOrigin)
            }

            try GuestCodexMigrationFiles(home: home, payload: payload, request: retry).importData()
            #expect(try string(at: settings) == "source settings")
            #expect(try string(at: home.appending(path: "auth.json")) == "synthetic auth")
            #expect(try string(at: interrupted.appending(path: "config.toml")) == "replacement settings")
            #expect(!FileManager.default.fileExists(atPath: interrupted.appending(path: "auth.json").path))
        }
    }

    @Test func retriesReceiptPublicationWithTheSavedOutcomeAndExcludesASecondWorker() throws {
        try withDirectory { root in
            let results = root.appending(path: "result")
            try GuestCodexMigration.makeDirectory(results)
            let sharedReceipt = results.appending(path: GuestCodexMigration.receiptName)
            try GuestCodexMigration.makeDirectory(sharedReceipt)
            let request = GuestCodexMigration.Request(
                id: UUID(), replacement: UUID(), boot: UUID(), role: .import, recoveryVersion: 1)

            let first = GuestCodexMigration.performRequest(request, in: root, writingTo: results) {
                true
            } work: {
                let concurrent = GuestCodexMigration.performRequest(request, in: root, writingTo: results) {
                    true
                } work: {
                    Issue.record("A second worker acquired the guest home while the first held it.")
                }
                #expect(!concurrent)
            }
            #expect(!first)
            try FileManager.default.removeItem(at: sharedReceipt)
            let resumed = GuestCodexMigration.performRequest(request, in: root, writingTo: results) {
                true
            } work: {
                Issue.record("Retrying a receipt repeated the guest work.")
            }
            #expect(resumed)
            let receipt = try GuestCodexMigration.read(GuestCodexMigration.Receipt.self, at: sharedReceipt)
            #expect(receipt.request == request && receipt.outcome == .complete)
            try Data("damaged receipt".utf8).write(to: sharedReceipt)
            let repaired = GuestCodexMigration.performRequest(request, in: root, writingTo: results) {
                true
            } work: {
                Issue.record("Repairing a shared receipt repeated the guest work.")
            }
            #expect(repaired)
            #expect(try GuestCodexMigration.read(GuestCodexMigration.Receipt.self, at: sharedReceipt) == receipt)
        }
    }

    @Test func onlyTheFirstGuestAccountCanResumeAnAdmittedJob() throws {
        try withDirectory { results in
            #expect(GuestCodexMigration.admitRecovery(in: results, user: 501))
            #expect(!GuestCodexMigration.admitRecovery(in: results, user: 502))
            #expect(GuestCodexMigration.admitRecovery(in: results, user: 501))
        }
    }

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
