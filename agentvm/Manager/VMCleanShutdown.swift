import Darwin
import Foundation

struct VMCleanShutdown: Codable, Equatable, Sendable {
    let vmID: UUID
    let bootID: UUID
    let machineIdentifier: Data
    let disk: VMFileIdentity
    let hardware: VMFileIdentity
    let auxiliary: VMFileIdentity
    var guestSystem: VMGuestSystem?
    var previousGuestSystem: VMGuestSystem?
    var verifiedNever: GuestSessionSettings.Login?
}

extension VMCleanShutdown {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        vmID = try values.decode(UUID.self, forKey: .vmID)
        bootID = try values.decode(UUID.self, forKey: .bootID)
        machineIdentifier = try values.decode(Data.self, forKey: .machineIdentifier)
        disk = try values.decode(VMFileIdentity.self, forKey: .disk)
        hardware = try values.decode(VMFileIdentity.self, forKey: .hardware)
        auxiliary = try values.decode(VMFileIdentity.self, forKey: .auxiliary)
        guestSystem = try? values.decode(VMGuestSystem.self, forKey: .guestSystem)
        previousGuestSystem = try? values.decode(VMGuestSystem.self, forKey: .previousGuestSystem)
        verifiedNever = try? values.decode(GuestSessionSettings.Login.self, forKey: .verifiedNever)
    }
}

struct VMFileIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    init(of file: URL) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            throw AgentVMError("Could not verify the VM file at \(file.path).")
        }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }
}

extension VMRuntime {
    private var shutdownReceipt: URL { directory.appending(path: "clean-shutdown.json") }

    func observedGuestSystem(boot: VMBoot? = nil) -> VMGuestSystem? {
        let active = boot ?? status()
        let system =
            active?.guestSystem ?? active?.previousGuestSystem ?? lastObservedShutdownSystem()
            ?? record.guestSystem
        return system.flatMap { $0.version == nil ? nil : $0 }
    }

    var guestVersion: GuestMacOSVersion? { observedGuestSystem()?.version ?? record.guestVersion }

    func clearCleanShutdown() throws {
        do {
            try FileManager.default.removeItem(at: shutdownReceipt)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    func recordCleanShutdown(
        bootID: UUID, guestSystem: VMGuestSystem? = nil, previousGuestSystem: VMGuestSystem? = nil,
        verifiedNever: GuestSessionSettings.Login? = nil
    ) throws {
        let receipt = try shutdownSnapshot(
            bootID: bootID, guestSystem: guestSystem,
            previousGuestSystem: guestSystem == nil ? previousGuestSystem : nil, verifiedNever: verifiedNever)
        try library.write(receipt, to: shutdownReceipt)
    }

    func hasCleanShutdown(bootID: UUID? = nil) -> Bool {
        cleanShutdown(bootID: bootID) != nil
    }

    func verifiedNeverAtShutdown() -> GuestSessionSettings.Login? {
        guard (try? unattendedChoice()) == .configured, let login = cleanShutdown(bootID: nil)?.verifiedNever,
            login.user != 0
        else { return nil }
        return login
    }

    func verifiedShutdownSystem(bootID: UUID? = nil) -> VMGuestSystem? {
        guard let system = cleanShutdown(bootID: bootID)?.guestSystem, system.version != nil else { return nil }
        return system
    }

    func lastObservedShutdownSystem() -> VMGuestSystem? {
        guard let receipt = cleanShutdown(bootID: nil) else { return nil }
        return [receipt.guestSystem, receipt.previousGuestSystem].compactMap { $0 }.first { $0.version != nil }
    }

    private func cleanShutdown(bootID: UUID?) -> VMCleanShutdown? {
        guard let receipt = try? library.read(VMCleanShutdown.self, from: shutdownReceipt),
            bootID == nil || receipt.bootID == bootID,
            (try? shutdownSnapshot(
                bootID: receipt.bootID, guestSystem: receipt.guestSystem,
                previousGuestSystem: receipt.previousGuestSystem, verifiedNever: receipt.verifiedNever
            )) == receipt
        else { return nil }
        return receipt
    }

    private func shutdownSnapshot(
        bootID: UUID, guestSystem: VMGuestSystem?, previousGuestSystem: VMGuestSystem?,
        verifiedNever: GuestSessionSettings.Login?
    ) throws -> VMCleanShutdown {
        let identity = try Data(contentsOf: directory.appending(path: "identity"))
        guard !identity.isEmpty else { throw AgentVMError("The VM is missing its machine identity.") }
        let disk = try VMFileIdentity(of: directory.appending(path: "disk.asif"))
        return VMCleanShutdown(
            vmID: record.id, bootID: bootID, machineIdentifier: identity, disk: disk,
            hardware: try VMFileIdentity(of: directory.appending(path: "hardware")),
            auxiliary: try VMFileIdentity(of: directory.appending(path: "auxiliary")), guestSystem: guestSystem,
            previousGuestSystem: previousGuestSystem, verifiedNever: verifiedNever)
    }
}
