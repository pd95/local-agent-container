import Darwin
import Foundation

enum GuestCodexMigrationWorker {
    static func mountedRequest(_ request: GuestCodexMigration.Request) -> GuestCodexMigration.Request? {
        let root = GuestCodexMigration.share(GuestCodexMigration.requestShare, for: request)
        guard GuestBoot.restartEvidence() != nil,
            (try? GuestDeveloperToolsJob.verifyInstallerMount(at: root)) != nil
        else { return nil }
        return try? GuestCodexMigration.read(
            GuestCodexMigration.Request.self, at: root.appending(path: GuestCodexMigration.requestName))
    }

    static func run(_ request: GuestCodexMigration.Request) -> Bool {
        let data = GuestCodexMigration.share(GuestCodexMigration.dataShare, for: request)
        let result = GuestCodexMigration.share(GuestCodexMigration.resultShare, for: request)
        guard mountedRequest(request) == request,
            (try? GuestDeveloperToolsJob.verifyInstallerMount(at: data)) != nil,
            (try? GuestDeveloperToolsJob.verifyInstallerMount(at: result)) != nil
        else { return false }
        let claim = result.appending(path: GuestCodexMigration.claimName)
        let descriptor = open(claim.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return errno == EEXIST }
        close(descriptor)
        let outcome: GuestCodexMigration.Outcome
        do {
            let files = GuestCodexMigrationFiles(
                home: FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex"),
                payload: data.appending(path: GuestCodexMigration.payloadName), request: request,
                requireQuiescence: requireClosedCodex)
            switch request.role {
            case .export: try files.export()
            case .import: try files.importData()
            }
            outcome = .complete
        } catch let failure as GuestCodexMigration.Failure {
            outcome = failure.outcome
        } catch {
            outcome = .failed
        }
        guard mountedRequest(request) == request else { return true }
        try? GuestCodexMigration.write(
            GuestCodexMigration.Receipt(request: request, outcome: outcome),
            to: result.appending(path: GuestCodexMigration.receiptName))
        return true
    }

    private static func requireClosedCodex() throws {
        guard GuestBoot.restartEvidence() != nil else { throw GuestCodexMigration.Failure(.failed) }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/pgrep")
        process.arguments = ["-U", String(geteuid()), "-ix", "codex|codex-app-server|codex-aarch64-apple-darwin"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 1 else {
            throw GuestCodexMigration.Failure(.codexOpen)
        }
    }
}
