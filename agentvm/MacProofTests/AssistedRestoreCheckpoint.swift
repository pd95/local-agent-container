import CryptoKit
import Darwin
import Foundation

@testable import AgentVM

struct AssistedRestoreCheckpoint {
    struct Record: Codable {
        let vmID: UUID
        var machineIdentifier: Data?
        var baseProof: BaseProof?
        var refreshProof: RefreshProof?
    }

    struct RefreshProof: Codable {
        var original: VMBaseRevision?
        var originalDisk: VMFileIdentity?
        var existingClone: VMRecord?
        var existingCloneBooted = false
        var draftID: UUID?
        var current: VMBaseRevision?
        var newClone: VMRecord?
        var verifiedPrevious = false
    }

    struct BaseProof: Codable {
        let runID: UUID
        var baseID: UUID?
        var cloneID: UUID?
        var sourceFiles: [VMFileIdentity]?
        var baseFiles: [VMFileIdentity]?
        var originalOverlay: VMFileIdentity?

        var baseName: String { "AgentVM Proof Base \(runID.uuidString)" }
        var cloneName: String { "AgentVM Proof Clone \(runID.uuidString)" }
    }

    enum Workspace: String, CaseIterable {
        case setup = "setup-work"
        case guest = "guest-work"
        case base = "base-work"
        case baseRefresh = "base-refresh-work"
        case baseFork = "base-fork-work"
        case refreshUpdate = "refresh-update-work"
        case testRun = "test-run-work"
        case account = "account-work"
        case remoteLogin = "remote-login-work"
        case sshNetwork = "ssh-network-work"
        case sshBootstrap = "ssh-bootstrap-work"
        case automaticGuest = "automatic-guest-work"
        case startupNetwork = "startup-network-work"
        case forceStop = "force-stop-work"
        case unattendedSmoke = "unattended-smoke-work"
        case unattendedSetup = "unattended-setup-work"
        case setupDetails = "setup-details-work"
        case directClone = "direct-clone-work"
        case consoleFree = "console-free-work"
        case openAIRoute = "openai-route-work"
        case guestWait = "guest-wait-work"
        case temporaryClone = "temporary-clone-work"
        case settings = "settings-work"
        case developerTools = "developer-tools-work"
        case developerToolsXcode = "developer-tools-xcode-work"
        case developerToolsKeychain = "developer-tools-keychain-work"
        case passwordCopy = "guest-password-copy-work"
        case administratorEnrollment = "administrator-enrollment-work"
        case administratorVerification = "administrator-verification-work"
        case administratorInheritance = "administrator-inheritance-work"
        case guestUpdate = "guest-update-work"
        case installerLibrary = "installer-library-work"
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
        let operationLock = try VMFileLock(at: parent.appending(path: "proof.lock"))
        let root = parent.appending(path: "library", directoryHint: .isDirectory)
        try self.init(root: root, owner: owner, operationLock: operationLock)
    }

    private init(root: URL, owner: Data, operationLock: VMFileLock) throws {
        try Self.requirePrivateDirectory(root, owner: owner)
        let identity = try Self.ownedDirectoryIdentity(root, owner: owner)
        rootIdentity = (identity.st_dev, identity.st_ino)
        self.owner = owner
        self.operationLock = operationLock
        library = VMLibrary(root: root)
    }

    func openOwnedWorkspace(_ workspace: Workspace) throws -> Self {
        let root = library.root.deletingLastPathComponent().appending(path: workspace.rawValue)
        _ = try Self.ownedDirectoryIdentity(root, owner: owner)
        return try Self(root: root, owner: owner, operationLock: operationLock)
    }

    @MainActor
    func workingCopy(
        for workspace: Workspace, guestAccount: VMGuestAccount? = nil, requireExisting: Bool = false
    ) async throws -> (store: Self, seedLeases: [VMFileLock]) {
        guard let reserved = try reservation(), let identity = reserved.machineIdentifier,
            let seed = try preparedVM(matching: reserved)
        else {
            throw AgentVMError("Run AgentVM Prepare Proof first.")
        }
        let parent = library.root.deletingLastPathComponent()
        let runtime = VMRuntime(library: library, record: seed)
        var leases = [
            try VMFileLock(at: runtime.directory.appending(path: "launch.lock")),
            try VMFileLock(at: runtime.lock),
        ]
        guard try preparedVM(matching: reserved, alreadyLocked: true) == seed, seed.baseRevisionID == nil else {
            throw AgentVMError("The prepared VM changed before it could be copied.")
        }
        for profile in Workspace.allCases {
            let profileRoot = parent.appending(path: profile.rawValue)
            var info = stat()
            if lstat(profileRoot.path, &info) == -1, errno == ENOENT { continue }
            _ = try Self.ownedDirectoryIdentity(profileRoot, owner: owner)
            let profileLibrary = VMLibrary(root: profileRoot)
            for record in try profileLibrary.records() {
                let child = VMRuntime(library: profileLibrary, record: record)
                let launch = child.directory.appending(path: "launch.lock")
                if profile != workspace {
                    leases.append(try VMFileLock(at: launch))
                    leases.append(try VMFileLock(at: child.lock))
                } else if VMFileLock.isHeld(at: launch) || VMFileLock.isHeld(at: child.lock) {
                    let tests = VMBaseTestStore(library: profileLibrary)
                    guard profile == .testRun, record.temporaryTest == true, let baseID = record.baseRevisionID,
                        let test = try tests.journal(baseID), try tests.runtime(for: test)?.record == record
                    else {
                        throw AgentVMError("Shut down the existing proof VM at \(child.directory.path).")
                    }
                }
            }
        }
        let root = parent.appending(path: workspace.rawValue)
        if requireExisting { _ = try Self.ownedDirectoryIdentity(root, owner: owner) }
        let work = try Self(root: root, owner: owner, operationLock: operationLock)
        var expected = seed
        expected.guestAccount = guestAccount
        let records = try work.library.records()
        if let saved = try work.reservation() {
            guard saved.vmID == seed.id, saved.machineIdentifier == identity else {
                throw AgentVMError("This workspace contains a copy of a different prepared VM at \(root.path).")
            }
            if records.contains(expected), try work.machineIdentifier(of: seed.id) == identity { return (work, leases) }
        }
        guard !requireExisting else { throw AgentVMError("Run the preparation proof before continuing.") }
        guard records.isEmpty, try work.library.attempts().isEmpty,
            try VMBaseStore(library: work.library).revisions().isEmpty
        else {
            throw AgentVMError("The proof workspace contains unexpected data at \(root.path).")
        }
        try work.library.prepare()
        try work.save(.init(vmID: seed.id, machineIdentifier: identity))
        let stage = root.appending(path: ".seed-copy", directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: stage.path) {
            try work.library.requireOwnedDirectory(stage)
            try FileManager.default.removeItem(at: stage)
        }
        try FileManager.default.createDirectory(
            at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }
        let source = runtime.directory
        try await Task.detached {
            for name in ["disk.asif", "hardware", "auxiliary", "identity", "mac-address"] {
                try VMBaseStore.copyFile(
                    at: source.appending(path: name), to: stage.appending(path: name), mode: 0o600)
            }
        }.value
        try Task.checkCancellation()
        _ = try work.library.publish(expected, from: stage)
        return (work, leases)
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

    func removeCloneWorkspace(
        matching checkpoint: Record, records: [VMRecord], revisions: [VMBaseRevision], workspace: Workspace
    ) throws {
        let allowed: [Workspace] = [
            .directClone, .temporaryClone, .consoleFree, .guestWait, .openAIRoute, .administratorInheritance,
            .guestUpdate, .installerLibrary,
        ]
        guard allowed.contains(workspace),
            library.root.lastPathComponent == workspace.rawValue,
            let identity = checkpoint.machineIdentifier, records.contains(where: { $0.id == checkpoint.vmID })
        else { throw AgentVMError("The clone workspace could not be identified for cleanup.") }
        try retire(records: records, revisions: revisions) {
            guard try machineIdentifier(of: checkpoint.vmID) == identity else {
                throw AgentVMError("The prepared VM identity changed before clone cleanup.")
            }
        }
    }

    func removeUnattendedSmoke(
        matching checkpoint: Record, records: [VMRecord], revision: VMBaseRevision?
    ) throws {
        guard library.root.lastPathComponent == Workspace.unattendedSmoke.rawValue,
            let identity = checkpoint.machineIdentifier, records.contains(where: { $0.id == checkpoint.vmID })
        else { throw AgentVMError("The unattended proof workspace could not be identified for cleanup.") }
        try retire(records: records, revisions: [revision].compactMap { $0 }) {
            guard try machineIdentifier(of: checkpoint.vmID) == identity else {
                throw AgentVMError("The prepared VM identity changed before unattended proof cleanup.")
            }
        }
    }

    func removeRefreshUpdateWorkspace(
        matching checkpoint: Record, source: VMRecord, draft: VMRecord, base: VMBaseRevision, bootID: UUID
    ) throws {
        guard library.root.lastPathComponent == Workspace.refreshUpdate.rawValue,
            let identity = checkpoint.machineIdentifier, source.id == checkpoint.vmID,
            base.sourceVMID == source.id, draft.refreshSourceRevisionID == base.id
        else { throw AgentVMError("The Software Update proof workspace could not be identified for cleanup.") }
        try retire(records: [source, draft], revisions: [base]) {
            guard try machineIdentifier(of: source.id) == identity,
                VMRuntime(library: library, record: draft).hasCleanShutdown(bootID: bootID)
            else { throw AgentVMError("The Software Update proof does not have a verified clean shutdown.") }
        }
    }

    func machineIdentifier(of vmID: UUID) throws -> Data {
        let identity = try Data(contentsOf: library.instance(vmID).appending(path: "identity"))
        guard !identity.isEmpty else { throw AgentVMError("The prepared VM has no machine identity.") }
        return identity
    }

    func preparedVM(
        matching checkpoint: Record, cloneID: UUID? = nil, alreadyLocked: Bool = false
    ) throws -> VMRecord? {
        let records = try library.records()
        guard !records.isEmpty else {
            guard checkpoint.machineIdentifier == nil else {
                throw AgentVMError("The prepared VM is missing from \(library.root.path).")
            }
            return nil
        }
        let expectedIDs = Set([checkpoint.vmID, cloneID].compactMap { $0 })
        let source = records.first { $0.id == checkpoint.vmID }
        guard Set(records.map(\.id)) == expectedIDs, let record = source else {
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

    func removeVerifiedLibrary(
        matching checkpoint: Record, base: VMBaseRevision? = nil, clone: VMRecord? = nil,
        beforeRetiring: () throws -> Void = {}
    ) throws {
        guard library.root.lastPathComponent != "library" else {
            throw AgentVMError("The prepared seed is kept for future proof runs.")
        }
        guard checkpoint.machineIdentifier != nil,
            let record = try preparedVM(matching: checkpoint, cloneID: clone?.id)
        else {
            throw AgentVMError("The verified proof VM could not be identified for cleanup.")
        }
        try retire(records: [record, clone].compactMap { $0 }, revisions: [base].compactMap { $0 }) {
            guard try preparedVM(matching: checkpoint, cloneID: clone?.id, alreadyLocked: true) == record else {
                throw AgentVMError("The verified proof VM could not be identified for cleanup.")
            }
            if let base {
                guard checkpoint.baseProof?.baseID == base.id, base.sourceVMID == record.id,
                    VMRuntime(library: library, record: record).hasCleanShutdown()
                else {
                    throw AgentVMError("The verified base could not be identified for cleanup.")
                }
                if let clone {
                    guard checkpoint.baseProof?.cloneID == clone.id, clone.baseRevisionID == base.id,
                        VMRuntime(library: library, record: clone).hasCleanShutdown()
                    else {
                        throw AgentVMError("The verified clone could not be identified for cleanup.")
                    }
                }
            }
        } beforeRenaming: {
            try beforeRetiring()
        }
    }

    func removeVerifiedRefresh(matching checkpoint: Record) throws {
        let profile = library.root.lastPathComponent
        let isFork = profile == Workspace.baseFork.rawValue
        guard isFork || profile == Workspace.baseRefresh.rawValue,
            let proof = checkpoint.refreshProof, let original = proof.original, let current = proof.current,
            let existing = proof.existingClone, let new = proof.newClone, proof.verifiedPrevious,
            original.sourceVMID == checkpoint.vmID,
            (isFork ? current.originRevisionID : current.lineage?.predecessorID) == original.id,
            existing.baseRevisionID == original.id, new.baseRevisionID == current.id
        else { throw AgentVMError("The refresh proof could not be identified for cleanup.") }
        let records = try library.records()
        guard Set(records.map(\.id)) == Set([checkpoint.vmID, current.sourceVMID, existing.id, new.id]),
            records.contains(existing), records.contains(new)
        else { throw AgentVMError("The refresh proof library contains unexpected VMs.") }
        try retire(records: records, revisions: [original, current]) {
            guard try machineIdentifier(of: checkpoint.vmID) == checkpoint.machineIdentifier,
                records.allSatisfy({ VMRuntime(library: library, record: $0).hasCleanShutdown() })
            else { throw AgentVMError("The refresh proof has a VM without a verified clean shutdown.") }
        }
    }

    private func retire(
        records: [VMRecord], revisions: [VMBaseRevision], verify: () throws -> Void,
        beforeRenaming: () throws -> Void = {}
    ) throws {
        var locks: [VMFileLock] = []
        defer {
            for lock in locks.reversed() { lock.release() }
        }
        for vm in records.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let runtime = VMRuntime(library: library, record: vm)
            locks.append(try VMFileLock(at: runtime.directory.appending(path: "launch.lock")))
            locks.append(try VMFileLock(at: runtime.lock))
        }
        locks.append(try VMFileLock(at: library.root.appending(path: "publish.lock")))
        let directory = try Self.ownedDirectoryIdentity(library.root, owner: owner)
        guard directory.st_dev == rootIdentity.device, directory.st_ino == rootIdentity.inode else {
            throw AgentVMError("The disposable proof library was replaced before cleanup.")
        }
        let observed = try library.records()
        guard observed.count == records.count, records.allSatisfy(observed.contains) else {
            throw AgentVMError("The proof library contains unexpected VMs at \(library.root.path).")
        }
        let observedBases = try VMBaseStore(library: library).revisions()
        guard observedBases.count == revisions.count, revisions.allSatisfy(observedBases.contains) else {
            throw AgentVMError("The proof library contains an unexpected base at \(library.root.path).")
        }
        try verify()
        guard try library.attempts().isEmpty else {
            throw AgentVMError("The proof library contains another restore attempt at \(library.root.path).")
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: library.root.path)
        guard !entries.contains(where: { $0.hasPrefix(".cloning-") }) else {
            throw AgentVMError("The proof library contains a clone workspace at \(library.root.path).")
        }
        let retired = library.root.deletingLastPathComponent().appending(path: ".completed-\(UUID().uuidString)")
        try beforeRenaming()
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
