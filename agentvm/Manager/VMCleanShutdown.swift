import Darwin
import Foundation

struct VMCleanShutdown: Codable, Equatable, Sendable {
    let vmID: UUID
    let bootID: UUID
    let machineIdentifier: Data
    let disk: VMFileIdentity
    let hardware: VMFileIdentity
    let auxiliary: VMFileIdentity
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

    func clearCleanShutdown() throws {
        do {
            try FileManager.default.removeItem(at: shutdownReceipt)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    func recordCleanShutdown(bootID: UUID) throws {
        let receipt = try shutdownSnapshot(bootID: bootID)
        try library.write(receipt, to: shutdownReceipt)
    }

    func hasCleanShutdown(bootID: UUID? = nil) -> Bool {
        guard let receipt = try? library.read(VMCleanShutdown.self, from: shutdownReceipt) else { return false }
        guard bootID == nil || receipt.bootID == bootID else { return false }
        return (try? shutdownSnapshot(bootID: receipt.bootID)) == receipt
    }

    private func shutdownSnapshot(bootID: UUID) throws -> VMCleanShutdown {
        let identity = try Data(contentsOf: directory.appending(path: "identity"))
        guard !identity.isEmpty else { throw AgentVMError("The VM is missing its machine identity.") }
        let disk = try VMFileIdentity(of: directory.appending(path: "disk.asif"))
        return VMCleanShutdown(
            vmID: record.id, bootID: bootID, machineIdentifier: identity, disk: disk,
            hardware: try VMFileIdentity(of: directory.appending(path: "hardware")),
            auxiliary: try VMFileIdentity(of: directory.appending(path: "auxiliary")))
    }
}
