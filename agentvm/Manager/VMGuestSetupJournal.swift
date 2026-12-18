import Darwin
import Foundation

struct VMGuestSetupJournal: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case installing, retired, verified
    }

    var phase: Phase
    let machineIdentifier: Data
    let request: GuestSSHBootstrapRequest
    var firstBootClaimed = false
    var retirement: GuestSSHBootstrapReceipt?
    var coldBootID: UUID?

    var provesCompletion: Bool {
        phase == .verified && coldBootID != nil && coldBootID != request.bootID && provesRetirement
    }

    var provesRetirement: Bool {
        guard firstBootClaimed, let retirement else { return false }
        return retirement.request == request && retirement.installed && retirement.remoteLoginOff
    }
}

extension VMRuntime {
    var guestSetupJournal: URL { directory.appending(path: "automatic-guest-setup.json") }
    var automaticSetupAccount: VMGuestAccount? {
        guard let account = record.guestAccount, account.installGuestAutomatically == true else { return nil }
        return account
    }

    func requireGuestSetupComplete() throws {
        guard try !hasBootstrapQuarantine() else {
            throw AgentVMError("This VM is isolated until temporary SSH cleanup is verified.")
        }
        guard automaticSetupAccount != nil else { return }
        guard try readGuestSetupJournal()?.provesCompletion == true else {
            throw AgentVMError("Finish automatic guest setup before starting or saving this VM.")
        }
    }

    func readGuestSetupJournal() throws -> VMGuestSetupJournal? {
        guard let account = automaticSetupAccount, record.baseRevisionID == nil, record.supportsGuestAccount else {
            throw AgentVMError("Automatic guest setup requires a standalone macOS 27 or later VM.")
        }
        try account.validateAutomaticSetup()
        guard let data = try readGuestSetupFile(guestSetupJournal) else { return nil }
        guard let journal = try? JSONDecoder().decode(VMGuestSetupJournal.self, from: data),
            journal.request.vmID == record.id, journal.request.username == account.username,
            try guestSetupMachineIdentifier() == journal.machineIdentifier
        else { throw AgentVMError("Finish automatic guest setup before starting or saving this VM.") }
        return journal
    }

    func guestSetupMachineIdentifier() throws -> Data {
        guard let data = try readGuestSetupFile(directory.appending(path: "identity")) else {
            throw AgentVMError("Could not verify the VM’s machine identity.")
        }
        return data
    }

    func readGuestSSHRetirement(for journal: VMGuestSetupJournal?) throws -> GuestSSHBootstrapReceipt? {
        let url = privateSetupResult(for: journal).appending(path: GuestSSHBootstrapRequest.receiptFilename)
        guard let data = try readGuestSetupFile(url) else { return nil }
        return try JSONDecoder().decode(GuestSSHBootstrapReceipt.self, from: data)
    }

    func recoverableGuestRetirement(_ journal: VMGuestSetupJournal) throws -> GuestSSHBootstrapReceipt? {
        guard journal.phase == .installing, journal.firstBootClaimed,
            try recordedFirstStartup()?.bootID == journal.request.bootID,
            hasCleanShutdown(bootID: journal.request.bootID),
            let receipt = try readGuestSSHRetirement(for: journal), receipt.request == journal.request,
            receipt.installed, receipt.remoteLoginOff
        else { return nil }
        return receipt
    }

    private func readGuestSetupFile(_ url: URL) throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor == -1, errno == ENOENT { return nil }
        let error = AgentVMError("Could not verify the saved automatic guest setup.")
        guard descriptor >= 0 else { throw error }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            info.st_mode & 0o022 == 0, (1...4096).contains(info.st_size),
            let data = try file.read(upToCount: 4097), (1...4096).contains(data.count)
        else { throw error }
        return data
    }
}
