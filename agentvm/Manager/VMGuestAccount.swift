import Darwin
import Foundation
import Virtualization

struct VMGuestAccount: Codable, Equatable, Sendable {
    let fullName: String
    let username: String
    var remoteLogin = false
    var installGuestAutomatically: Bool?

    func validateAutomaticSetup() throws {
        guard installGuestAutomatically == true else { return }
        guard !remoteLogin else {
            throw AgentVMError("Choose automatic guest installation or permanent Remote Login.")
        }
        guard GuestSSHBootstrapRequest.supportsUsername(username) else {
            throw AgentVMError("Use up to 32 lowercase letters, digits, hyphens, or underscores. Start with a letter.")
        }
    }

    @MainActor
    func startOptions(
        password: String, automaticLogin: Bool = false, temporaryRemoteLogin: Bool = false
    ) throws -> VZMacOSVirtualMachineStartOptions {
        try validateAutomaticSetup()
        guard !fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !username.isEmpty, !password.isEmpty
        else {
            throw AgentVMError("Enter a full name, an account name, and a password.")
        }
        guard password.utf8.count <= VMGuestProvisioning.maximumPasswordBytes,
            !password.contains("\0"), !password.contains("\n"), !password.contains("\r")
        else {
            throw AgentVMError("Use a password up to 256 bytes without null characters or line breaks.")
        }
        let guest = VZMacGuestProvisioningOptions()
        guest.fullName = fullName
        guest.username = username
        guest.password = password
        guest.logsInAutomatically = automaticLogin
        guest.enablesRemoteLogin = remoteLogin || (installGuestAutomatically == true && temporaryRemoteLogin)
        let options = VZMacOSVirtualMachineStartOptions()
        do {
            try options.setGuestProvisioning(guest)
        } catch {
            throw AgentVMError("macOS rejected the account settings. Check the names and password.")
        }
        return options
    }
}

struct VMGuestProvisioning: Codable, Sendable {
    let password: String
    var proofAccount: VMGuestAccount?

    static let maximumPasswordBytes = 256
    static let maximumInputBytes = 2048
}

struct VMFirstStartup: Codable, Equatable {
    let vmID: UUID
    let machineIdentifier: Data
    let bootID: UUID
}

extension VMRuntime {
    private var firstStartupFile: URL { directory.appending(path: "first-startup.json") }
    private var machineIdentifierFile: URL { directory.appending(path: "identity") }

    func needsGuestAccount() throws -> Bool {
        guard record.guestAccount != nil else { return false }
        return try recordedFirstStartup() == nil
    }

    func recordedFirstStartup() throws -> VMFirstStartup? {
        let descriptor = open(firstStartupFile.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor == -1 {
            if errno == ENOENT { return nil }
            throw AgentVMError("Could not inspect the first startup record.")
        }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            0 < info.st_size, info.st_size <= 4096,
            let data = try input.read(upToCount: 4097), data.count <= 4096,
            let receipt = try? JSONDecoder().decode(VMFirstStartup.self, from: data)
        else {
            throw AgentVMError("The first startup record is invalid.")
        }
        _ = try VMFileIdentity(of: machineIdentifierFile)
        guard receipt.vmID == record.id,
            receipt.machineIdentifier == (try Data(contentsOf: machineIdentifierFile))
        else {
            throw AgentVMError("The first startup record does not match this VM.")
        }
        return receipt
    }

    func checkGuestAccountInput(_ provisioning: VMGuestProvisioning?) throws {
        if provisioning != nil {
            guard record.baseRevisionID == nil, record.supportsGuestAccount else {
                throw AgentVMError("Guest account setup requires a standalone macOS 27 or later VM.")
            }
        }
        if provisioning?.proofAccount != nil, record.guestAccount == nil { return }
        switch (try needsGuestAccount(), provisioning != nil) {
        case (true, false):
            throw AgentVMError("Enter the guest administrator password to finish the first startup.")
        case (false, true):
            throw AgentVMError("This VM is not waiting for guest account setup.")
        default:
            break
        }
    }

    func recordFirstStartup(bootID: UUID) throws {
        _ = try VMFileIdentity(of: machineIdentifierFile)
        let identity = try Data(contentsOf: machineIdentifierFile)
        try library.write(
            VMFirstStartup(vmID: record.id, machineIdentifier: identity, bootID: bootID), to: firstStartupFile)
    }
}
