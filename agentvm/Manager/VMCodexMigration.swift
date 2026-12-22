import Darwin
import Foundation

struct VMCodexMigration {
    enum Phase: Equatable {
        case pending(GuestCodexMigration.Role, GuestCodexMigration.Outcome?)
        case running(GuestCodexMigration.Role)
        case waitingForGuest(GuestCodexMigration.Role)
        case complete, skipped
    }

    private struct Journal: Codable {
        var captured = false
        var captureFormat: Int?
        var imported = false
        var skipped = false
        var request: GuestCodexMigration.Request?
        var outcome: GuestCodexMigration.Outcome?
        var delayed: Bool?

        var hasFullCapture: Bool {
            captured && captureFormat == GuestCodexMigration.currentFormat
        }
    }

    static let command = "copy-codex.json"

    let library: VMLibrary
    let replacement: VMRecord

    var lock: URL { library.instance(replacement.id).appending(path: "codex-migration.lock") }
    private var directory: URL { library.instance(replacement.id).appending(path: "codex-migration") }
    private var journalURL: URL { directory.appending(path: "status.json") }
    private var capture: URL { directory.appending(path: "capture") }

    var allowsGuestCommands: Bool {
        guard let journal = try? readJournal() else { return false }
        return journal.imported || journal.skipped
    }

    func phase(records: [VMRecord], boots: [UUID: VMBoot]) -> Phase {
        let journal = (try? readJournal()) ?? Journal()
        if journal.outcome != nil || journal.imported || journal.skipped { retryTerminalCleanup(journal) }
        if journal.imported { return .complete }
        if journal.skipped { return .skipped }
        let next: GuestCodexMigration.Role = journal.hasFullCapture ? .import : .export
        if let request = journal.request, journal.outcome == nil,
            let record = runner(for: request.role, records: records), boots[record.id]?.id == request.boot
        {
            return journal.delayed == true ? .waitingForGuest(request.role) : .running(request.role)
        }
        if journal.captured && !journal.hasFullCapture { return .pending(.export, .oldCapture) }
        return .pending(next, journal.outcome == .complete ? nil : journal.outcome)
    }

    func runner(for role: GuestCodexMigration.Role, records: [VMRecord]) -> VMRecord? {
        role == .import ? replacement : records.first { $0.id == replacement.upgradeSourceVMID }
    }

    func queue(_ role: GuestCodexMigration.Role, on runtime: VMRuntime, boot: VMBoot) throws {
        try requireReplacement()
        let lease = try VMFileLock(at: lock)
        defer { lease.release() }
        let current = try library.records()
        var journal = try readJournal()
        try requireIdle(journal, records: current)
        guard runner(for: role, records: current) == runtime.record, runtime.status()?.id == boot.id,
            !journal.imported, !journal.skipped, journal.hasFullCapture == (role == .import)
        else { throw AgentVMError("The Codex transfer changed. Review its status and try again.") }
        if let previous = journal.request, journal.outcome != nil,
            let earlierRunner = runner(for: previous.role, records: current)
        {
            let earlier = VMRuntime(library: library, record: earlierRunner).session(previous.boot)
            try removeCommand(matching: previous, at: earlier.appending(path: Self.command))
        }
        let session = runtime.session(boot.id)
        try library.requireOwnedDirectory(session)
        let command = session.appending(path: Self.command)
        let commandLease = try lockCommand(in: session)
        defer { commandLease.release() }
        var commandInfo = stat()
        guard lstat(command.path, &commandInfo) != 0, errno == ENOENT else {
            throw AgentVMError("This VM already has a Codex transfer queued. Wait and try again.")
        }
        if !FileManager.default.fileExists(atPath: directory.path) { try GuestCodexMigration.makeDirectory(directory) }
        try library.requireOwnedDirectory(directory)
        if let previous = journal.request { try removeIfPresent(Job(migration: self, request: previous).directory) }
        if role == .export {
            try removeIfPresent(capture)
            try GuestCodexMigration.makeDirectory(capture)
            journal.captured = false
            journal.captureFormat = nil
        } else {
            try library.requireOwnedDirectory(capture)
            try library.requireOwnedDirectory(capture.appending(path: GuestCodexMigration.payloadName))
        }
        try protectCaptureFromBackup()
        let importOrigin = role == .import && journal.request?.role == .import ? journal.request?.stagingOrigin : nil
        let request = GuestCodexMigration.Request(
            id: UUID(), replacement: replacement.id, boot: boot.id, role: role,
            recoveryVersion: role == .import ? 2 : 1, importOrigin: importOrigin)
        let job = Job(migration: self, request: request)
        try job.prepare()
        journal.request = request
        journal.outcome = nil
        journal.delayed = nil
        try library.write(journal, to: journalURL)
        do {
            let ticket = session.appending(path: "codex-\(request.id).json")
            defer { try? removeIfPresent(ticket) }
            try GuestCodexMigration.write(request, to: ticket)
            guard renamex_np(ticket.path, command.path, UInt32(RENAME_EXCL)) == 0 else {
                throw AgentVMError("This VM already has a Codex transfer queued. Wait and try again.")
            }
        } catch {
            try? finish(request, outcome: .failed)
            throw error
        }
    }

    func skip() throws {
        try requireReplacement()
        let lease = try VMFileLock(at: lock)
        defer { lease.release() }
        var journal = try readJournal()
        try requireIdle(journal, records: library.records())
        guard !journal.imported else { return }
        if !FileManager.default.fileExists(atPath: directory.path) { try GuestCodexMigration.makeDirectory(directory) }
        try library.requireOwnedDirectory(directory)
        journal.skipped = true
        try library.write(journal, to: journalURL)
        try cleanTransfer(journal)
    }

    // The caller holds the migration lease. Do not send the host credential snapshot to Finder Trash.
    func clearCaptureForDeletion() throws {
        var journal = try readJournal()
        try requireIdle(journal, records: library.records())
        if !journal.imported, FileManager.default.fileExists(atPath: journalURL.path) {
            journal.captured = false
            journal.captureFormat = nil
            journal.outcome = .failed
            try library.write(journal, to: journalURL)
        }
        try cleanTransfer(journal)
    }

    private func requireIdle(_ journal: Journal, records: [VMRecord]) throws {
        guard journal.outcome == nil, let request = journal.request,
            let record = runner(for: request.role, records: records),
            VMRuntime(library: library, record: record).status()?.id == request.boot
        else { return }
        throw AgentVMError("Wait for the Codex transfer or shut down the VM before trying again.")
    }

    private func requireReplacement() throws {
        try library.requireOwnedDirectory(library.instance(replacement.id))
        guard replacement.copyCodexOnUpgrade == true, replacement.upgradeSourceVMID != nil,
            try library.read(VMRecord.self, from: library.instance(replacement.id).appending(path: "vm.json"))
                == replacement
        else { throw AgentVMError("The replacement no longer has a Codex transfer request.") }
    }

    private func readJournal() throws -> Journal {
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return .init() }
        try library.requireOwnedDirectory(directory)
        return try GuestCodexMigration.read(Journal.self, at: journalURL)
    }

    private func protectCaptureFromBackup() throws {
        var folder = capture
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try folder.setResourceValues(values)
            guard try capture.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            throw AgentVMError("Choose a library location that lets AgentVM exclude the Codex transfer from backups.")
        }
    }

    private func finish(
        _ request: GuestCodexMigration.Request, outcome: GuestCodexMigration.Outcome, unmount: () -> Void = {}
    ) throws {
        var journal = try readJournal()
        guard journal.request == request else { throw AgentVMError("The Codex transfer no longer matches this VM.") }
        if journal.outcome == nil {
            if outcome == .complete {
                if request.role == .export {
                    try library.requireOwnedDirectory(capture.appending(path: GuestCodexMigration.payloadName))
                    journal.captured = true
                    journal.captureFormat = request.format
                } else {
                    journal.imported = true
                }
            }
            journal.outcome = outcome
            journal.delayed = nil
            try library.write(journal, to: journalURL)
        }
        unmount()
        do { try cleanTransfer(journal) } catch {
            NSLog("Could not remove the finished Codex transfer files: %@", error.localizedDescription)
        }
    }

    private func cleanTransfer(_ journal: Journal) throws {
        if journal.skipped || journal.imported || !journal.hasFullCapture { try removeIfPresent(capture) }
        if let request = journal.request { try removeIfPresent(Job(migration: self, request: request).directory) }
    }

    private func retryTerminalCleanup(_ journal: Journal) {
        let job = journal.request.map { Job(migration: self, request: $0).directory }
        let files = FileManager.default
        let removesCapture = journal.skipped || journal.imported || !journal.hasFullCapture
        let captureRemains = removesCapture && files.fileExists(atPath: capture.path)
        let jobRemains = job.map { files.fileExists(atPath: $0.path) } == true
        guard captureRemains || jobRemains,
            let lease = try? VMFileLock(at: lock)
        else { return }
        defer { lease.release() }
        if let current = try? readJournal(), current.outcome != nil || current.skipped || current.imported {
            try? cleanTransfer(current)
        }
    }

    private func removeIfPresent(_ location: URL) throws {
        do {
            try FileManager.default.removeItem(at: location)
        } catch CocoaError.fileNoSuchFile {}
    }

    private func lockCommand(in session: URL) throws -> VMFileLock {
        try VMFileLock(at: session.appending(path: "codex-command.lock"))
    }

    private func removeCommand(matching request: GuestCodexMigration.Request, at command: URL) throws {
        guard (try? GuestCodexMigration.read(GuestCodexMigration.Request.self, at: command)) == request else { return }
        let lease = try lockCommand(in: command.deletingLastPathComponent())
        defer { lease.release() }
        if (try? GuestCodexMigration.read(GuestCodexMigration.Request.self, at: command)) == request {
            try removeIfPresent(command)
        }
    }

    struct Job {
        enum Update: Equatable { case working, waitingForGuest, finished }

        let migration: VMCodexMigration
        let request: GuestCodexMigration.Request

        var directory: URL { migration.directory.appending(path: request.id.uuidString) }
        var control: URL { directory.appending(path: "control") }
        var results: URL { directory.appending(path: "result") }
        var data: URL { migration.capture }
        func prepare() throws {
            try GuestCodexMigration.makeDirectory(directory)
            try GuestCodexMigration.makeDirectory(control)
            try GuestCodexMigration.makeDirectory(results)
            try GuestCodexMigration.write(request, to: control.appending(path: GuestCodexMigration.requestName))
        }

        static func accept(_ request: GuestCodexMigration.Request, runtime: VMRuntime, boot: VMBoot) throws -> Self {
            let records = try runtime.library.records()
            guard request.format == GuestCodexMigration.currentFormat, request.boot == boot.id,
                let replacement = records.first(where: { $0.id == request.replacement })
            else { throw AgentVMError("The Codex transfer does not match this VM session.") }
            let migration = VMCodexMigration(library: runtime.library, replacement: replacement)
            let lease = try VMFileLock(at: migration.lock)
            defer { lease.release() }
            try migration.requireReplacement()
            let journal = try migration.readJournal()
            guard journal.request == request,
                migration.runner(for: request.role, records: records)?.id == runtime.record.id
            else { throw AgentVMError("The Codex transfer does not match this VM session.") }
            if journal.outcome != nil || journal.skipped || journal.imported {
                let command = runtime.session(boot.id).appending(path: VMCodexMigration.command)
                try migration.removeCommand(matching: request, at: command)
                throw AgentVMError("The Codex transfer has finished.")
            }
            let job = Self(migration: migration, request: request)
            for path in [job.directory, job.control, job.results, job.data] {
                try runtime.library.requireOwnedDirectory(path)
            }
            return job
        }

        func result() throws -> GuestCodexMigration.Outcome? {
            let receipt = results.appending(path: GuestCodexMigration.receiptName)
            guard FileManager.default.fileExists(atPath: receipt.path) else { return nil }
            try migration.library.requireOwnedDirectory(results)
            let saved = try GuestCodexMigration.read(GuestCodexMigration.Receipt.self, at: receipt)
            guard saved.request == request else { throw AgentVMError("The Codex transfer response is out of date.") }
            return saved.outcome
        }

        func update(
            deadline: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now, unmount: () -> Void
        ) -> Update {
            if let outcome = try? result(), (try? finish(outcome, unmount: unmount)) != nil { return .finished }
            if let deadline, now >= deadline, (try? markDelayed()) != nil { return .waitingForGuest }
            return .working
        }

        func markDelayed() throws {
            let lease = try VMFileLock(at: migration.lock)
            defer { lease.release() }
            var journal = try migration.readJournal()
            guard journal.request == request, journal.outcome == nil, journal.delayed != true else { return }
            journal.delayed = true
            try migration.library.write(journal, to: migration.journalURL)
        }

        func finish(_ outcome: GuestCodexMigration.Outcome, unmount: () -> Void = {}) throws {
            let lease = try VMFileLock(at: migration.lock)
            defer { lease.release() }
            try migration.finish(request, outcome: outcome, unmount: unmount)
        }

        func rejectAdmission(consuming command: URL) throws {
            let lease = try VMFileLock(at: migration.lock)
            defer { lease.release() }
            try migration.finish(request, outcome: .failed)
            try consumeCommand(at: command)
        }

        func consumeCommand(at command: URL) throws {
            try migration.removeCommand(matching: request, at: command)
        }
    }
}
