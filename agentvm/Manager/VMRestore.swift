import Foundation

@MainActor
final class VMRestore {
    private let library: VMLibrary
    private var workDirectory: URL?
    private var cancellationRequested = false

    init(library: VMLibrary) {
        self.library = library
    }

    var progress: Double? {
        guard let workDirectory else { return nil }
        return try? library.read(Double.self, from: workDirectory.appending(path: "progress.json"))
    }

    func cancel() {
        cancellationRequested = true
        if let workDirectory {
            do {
                try Data().write(to: workDirectory.appending(path: "cancel"), options: .atomic)
            } catch {
                NSLog("Could not signal restore cancellation: %@", error.localizedDescription)
            }
        }
    }

    func run(_ attempt: VMCreationAttempt) async throws -> VMRecord {
        let lock = try library.lockAttempt(attempt.id)
        defer { lock.release() }
        var saved = attempt
        saved.status = .restoring
        saved.message = nil
        try library.save(saved)
        let work = library.attemptDirectory(attempt.id)
        let stage = work.appending(path: "partial", directoryHint: .isDirectory)
        let exchange = work.appending(path: "installer", directoryHint: .isDirectory)
        let files = FileManager.default
        do {
            let imageLease = try VMRestoreImageFileLease(attempt.options.validatedImage(), access: .read)
            defer { imageLease.release() }
            try library.checkNameAvailability(attempt.options.name)
            try removeIfPresent(stage)
            try removeIfPresent(exchange)
            try checkCancellation()
            try files.createDirectory(
                at: exchange, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            workDirectory = exchange
            defer { workDirectory = nil }
            let record = try await install(attempt: attempt.id, lock: lock, exchange: exchange)
            try checkCancellation()
            guard record.id == attempt.id else { throw AgentVMError("The restore result does not match this attempt.") }
            let published = try library.publish(record, from: stage)
            do {
                try files.removeItem(at: work)
            } catch {
                NSLog("Could not remove published restore metadata: %@", error.localizedDescription)
            }
            return published
        } catch {
            let cancelled = cancellationRequested || error is CancellationError
            saved.status = cancelled ? .cancelled : .failed
            saved.message = cancelled ? "Restore cancelled." : error.localizedDescription
            do {
                try removeIfPresent(stage)
            } catch {
                saved.message = [saved.message, "Partial disk cleanup failed: \(error.localizedDescription)"]
                    .compactMap { $0 }.joined(separator: "\n")
            }
            try library.save(saved)
            throw AgentVMError(saved.message ?? "Restore failed.")
        }
    }

    private func install(attempt: UUID, lock: VMFileLock, exchange: URL) async throws -> VMRecord {
        guard let executable = Bundle.main.executableURL else {
            throw AgentVMError("Could not locate the AgentVM executable.")
        }
        let logURL = exchange.appending(path: "installer.log")
        try Data().write(to: logURL)
        let log = try FileHandle(forWritingTo: logURL)
        let lease = try lock.childLease()
        defer {
            try? log.close()
            try? lease.close()
        }
        let child = Process()
        child.executableURL = executable
        child.arguments = ["--restore-vm", library.root.path, attempt.uuidString]
        child.environment = runnerEnvironment()
        child.standardInput = lease
        child.standardOutput = log
        child.standardError = log

        // Only the installer process opens the staging disk and auxiliary storage.
        // A completion result is usable after that process has actually exited.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (finished: CheckedContinuation<Void, any Error>) in
                child.terminationHandler = { _ in finished.resume() }
                do {
                    try child.run()
                } catch {
                    child.terminationHandler = nil
                    finished.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
        try checkCancellation()
        guard child.terminationReason == .exit, child.terminationStatus == 0 else {
            let diagnostic = try String(contentsOf: logURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw AgentVMError(diagnostic.isEmpty ? "macOS restore failed." : diagnostic)
        }
        return try library.read(VMRecord.self, from: exchange.appending(path: "restored.json"))
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        if cancellationRequested {
            throw CancellationError()
        }
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }
}
