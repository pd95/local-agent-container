import CryptoKit
import Darwin
import Foundation

@testable import AgentVM

struct AssistedRestoreCheckpoint {
    struct Record: Codable {
        let vmID: UUID
        var machineIdentifier: Data?
    }

    let library: VMLibrary
    let operationLock: VMFileLock
    private let owner: Data
    private let rootIdentity: (device: dev_t, inode: ino_t)

    init() throws {
        let checkout = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let key = Data(checkout.resolvingSymlinksInPath().path.utf8)
        let suffix = SHA256.hash(data: key).prefix(8).map { String(format: "%02x", $0) }.joined()
        let caches = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let parent = caches.appending(path: "avm-proof-\(suffix)", directoryHint: .isDirectory)
        let owner = Data("AgentVM assisted restore proof v1\n".utf8) + key
        try Self.requirePrivateDirectory(parent, owner: owner)
        operationLock = try VMFileLock(at: parent.appending(path: "proof.lock"))
        let root = parent.appending(path: "library", directoryHint: .isDirectory)
        try Self.requirePrivateDirectory(root, owner: owner)
        let identity = try Self.ownedDirectoryIdentity(root, owner: owner)
        rootIdentity = (identity.st_dev, identity.st_ino)
        self.owner = owner
        library = VMLibrary(root: root)
    }

    func reservation() throws -> Record? {
        do {
            return try library.read(Record.self, from: recordFile)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func save(_ record: Record) throws {
        try library.write(record, to: recordFile)
    }

    func machineIdentifier(of vmID: UUID) throws -> Data {
        let identity = try Data(contentsOf: library.instance(vmID).appending(path: "identity"))
        guard !identity.isEmpty else { throw AgentVMError("The prepared VM has no machine identity.") }
        return identity
    }

    func preparedVM(matching checkpoint: Record, alreadyLocked: Bool = false) throws -> VMRecord? {
        let records = try library.records()
        guard !records.isEmpty else {
            guard checkpoint.machineIdentifier == nil else {
                throw AgentVMError("The prepared VM is missing from \(library.root.path).")
            }
            return nil
        }
        guard records.count == 1, let record = records.first, record.id == checkpoint.vmID else {
            throw AgentVMError("The assisted proof library contains an unexpected VM at \(library.root.path).")
        }
        let runtime = VMRuntime(library: library, record: record)
        guard alreadyLocked || !VMFileLock.isHeld(at: runtime.lock) else {
            throw AgentVMError("Shut down the existing proof VM before continuing.")
        }
        if let saved = checkpoint.machineIdentifier, try machineIdentifier(of: record.id) != saved {
            throw AgentVMError("The prepared VM’s machine identity changed.")
        }
        return record
    }

    func removeVerifiedLibrary(matching checkpoint: Record) throws {
        guard checkpoint.machineIdentifier != nil, let record = try preparedVM(matching: checkpoint) else {
            throw AgentVMError("The verified proof VM could not be identified for cleanup.")
        }
        let runtime = VMRuntime(library: library, record: record)
        let launchLock = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
        defer { launchLock.release() }
        let runnerLock = try VMFileLock(at: runtime.lock)
        defer { runnerLock.release() }
        let directory = try Self.ownedDirectoryIdentity(library.root, owner: owner)
        guard directory.st_dev == rootIdentity.device, directory.st_ino == rootIdentity.inode else {
            throw AgentVMError("The disposable proof library was replaced before cleanup.")
        }
        guard try preparedVM(matching: checkpoint, alreadyLocked: true) == record else {
            throw AgentVMError("The verified proof VM could not be identified for cleanup.")
        }
        guard try library.attempts().isEmpty else {
            throw AgentVMError("The proof library contains another restore attempt at \(library.root.path).")
        }
        let retired = library.root.deletingLastPathComponent().appending(path: ".completed-\(UUID().uuidString)")
        guard renamex_np(library.root.path, retired.path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not retire the completed proof library: \(String(cString: strerror(errno)))")
        }
        do {
            try FileManager.default.removeItem(at: retired)
        } catch {
            throw AgentVMError(
                "Could not remove the completed proof library at \(retired.path): \(error.localizedDescription)")
        }
    }

    private var recordFile: URL { library.root.appending(path: ".prepared-vm.json") }

    private static func requirePrivateDirectory(_ directory: URL, owner: Data) throws {
        let marker = directory.appending(path: ".proof-owner")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try owner.write(to: marker, options: .withoutOverwriting)
        } catch CocoaError.fileWriteFileExists {
            // Another invocation may have created the directory. Verify its marker below.
        }
        _ = try ownedDirectoryIdentity(directory, owner: owner)
    }

    private static func ownedDirectoryIdentity(_ directory: URL, owner: Data) throws -> stat {
        let marker = directory.appending(path: ".proof-owner")
        var info = stat()
        var ownerInfo = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
            lstat(marker.path, &ownerInfo) == 0, ownerInfo.st_mode & S_IFMT == S_IFREG,
            ownerInfo.st_uid == geteuid(), ownerInfo.st_mode & 0o022 == 0,
            try Data(contentsOf: marker) == owner
        else {
            throw AgentVMError("The assisted proof does not own the directory at \(directory.path).")
        }
        return info
    }
}
