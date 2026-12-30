import Darwin
import DiskImageKit
import Foundation

struct VMCloneOptions: Sendable {
    var name = ""
    var cpuCount: Int
    var memoryGiB: Int
    var networkOnStart = false
    var guestCommandsOnStart = false
    var sharedFolders: [VMSharedFolder] = []
    var copyCodexOnUpgrade = false
    var temporary = false

    init(base: VMBaseRevision) {
        cpuCount = base.cpuCount
        memoryGiB = base.memoryGiB
    }

    init(vm: VMRecord) {
        cpuCount = vm.cpuCount
        memoryGiB = vm.memoryGiB
    }

    init(upgrading vm: VMRecord) {
        self.init(vm: vm)
        networkOnStart = vm.connectsNetworkOnStart
        sharedFolders = vm.sharedFolders ?? []
    }
}

struct VMCloneStore: Sendable {
    let library: VMLibrary
    var warn: VMAdministratorKeychain.Warning = VMAdministratorKeychain.reportWarning

    @MainActor
    func createVM(
        from selected: VMBaseRevision, options: VMCloneOptions, testRunID: UUID? = nil,
        didStage: ((URL) throws -> Void)? = nil
    ) async throws -> VMRecord {
        try await create(from: selected, options: options, testRunID: testRunID, didStage: didStage)
    }

    @MainActor
    func createRefresh(from base: VMBaseRevision, networkOnStart: Bool) async throws -> VMRecord {
        var options = VMCloneOptions(base: base)
        options.networkOnStart = networkOnStart
        return try await create(from: base, options: options, refreshing: true)
    }

    @MainActor
    func prepareUpgrade(
        from source: VMRecord, to target: VMBaseRevision, options: VMCloneOptions
    ) async throws -> VMRecord {
        guard source.isCloneSource, source.baseRevisionID != nil else {
            throw AgentVMError("Choose a VM with a saved base to upgrade.")
        }
        guard source.temporaryClone != true else {
            throw AgentVMError("Make this VM permanent before upgrading its base.")
        }
        return try await create(from: target, options: options, upgradeSource: source)
    }

    @MainActor
    func createVM(from source: VMRecord, options: VMCloneOptions) async throws -> VMRecord {
        guard source.isCloneSource else { throw AgentVMError("Only ordinary VMs can be cloned.") }
        let name = try VMCreation.validatedName(options.name, requiresName: true)
        let runtime = VMRuntime(library: library, record: source)
        try library.prepare()
        let busy = "Shut down this VM normally before cloning it."
        let leases = try runtime.lockStoppedRecord(busy: busy)
        defer { for lease in leases.reversed() { lease.release() } }
        guard runtime.hasCleanShutdown() else { throw AgentVMError(busy) }
        guard !VMFileLock.isHeld(at: library.attemptLock(source.id)) else {
            throw AgentVMError("Wait for the restore to finish before cloning this VM.")
        }
        try runtime.requireGuestSetupComplete()
        try library.checkNameAvailability(name)

        let minimum = try source.resourceMinimum()
        try VMResourceBounds.host(minimum: minimum).validate(cpu: options.cpuCount, memory: options.memoryGiB)
        let shares = try VMSharedFolder.validated(
            options.sharedFolders, supported: source.supportsSharedFolders, library: library)
        let bases = VMBaseStore(library: library)
        let baseDisk = try source.baseRevisionID.map { id in
            _ = try bases.snapshot(id)
            return bases.directory(id).appending(path: "disk.asif")
        }
        let id = UUID()
        let stage = library.root.appending(path: ".cloning-\(id.uuidString)", directoryHint: .isDirectory)
        try registerStage(at: stage)
        defer { removeStage(at: stage) }
        let identity = VMHardware.newIdentity()
        let sourceDirectory = runtime.directory
        try await Task.detached(priority: .userInitiated) {
            try copyPlatform(from: sourceDirectory, to: stage, identity: identity)
            try Self.copyDisk(from: sourceDirectory, to: stage, baseDisk: baseDisk, capacity: source.diskGiB)
        }.value
        try Task.checkCancellation()
        guard runtime.hasCleanShutdown() else { throw AgentVMError("The source VM changed during cloning.") }
        try validateConfiguration(in: stage, options: options, baseDisk: baseDisk)

        let record = VMRecord(
            id: id, name: name, release: source.release, build: source.build, diskGiB: source.diskGiB,
            cpuCount: options.cpuCount, memoryGiB: options.memoryGiB, minimumResources: minimum,
            baseRevisionID: source.baseRevisionID, networkOnStart: options.networkOnStart, sharedFolders: shares,
            guestSystem: runtime.lastObservedShutdownSystem() ?? source.guestSystem,
            unattendedUse: try runtime.unattendedChoice(), verifiedNever: runtime.verifiedNeverAtShutdown())
        return try library.publish(record, from: stage, credentialSource: .init(vm: source), warn: warn)
    }

    @MainActor
    private func create(
        from selected: VMBaseRevision, options: VMCloneOptions, testRunID: UUID? = nil,
        refreshing: Bool = false, upgradeSource: VMRecord? = nil, didStage: ((URL) throws -> Void)? = nil
    ) async throws -> VMRecord {
        let bases = VMBaseStore(library: library)
        try library.prepare()
        let lease = try VMFileLock(at: bases.leaseURL(selected.id))
        defer { lease.release() }
        let base = try bases.revision(selected.id)
        let revisions = try bases.revisions()
        guard VMBaseStore.currentRevisions(in: revisions).contains(selected) else {
            throw AgentVMError("Select the current base revision and try again.")
        }
        let originalLeases: [VMFileLock] =
            if let upgradeSource { try lockUpgradeSource(upgradeSource, for: base, in: bases) } else { [] }
        defer { for lease in originalLeases.reversed() { lease.release() } }
        if let upgradeSource, options.copyCodexOnUpgrade {
            let sourceVersion = VMRuntime(library: library, record: upgradeSource).guestVersion
            guard (sourceVersion?.major ?? 0) >= 15, (base.guestVersion?.major ?? 0) >= 15 else {
                throw AgentVMError("Codex transfer requires AgentVM-Guest in both VMs.")
            }
        }
        let id = testRunID ?? UUID()
        var requestedName = testRunID == nil ? options.name : "Test VM \(id.uuidString)"
        if refreshing {
            let records = try library.records()
            let draft = records.first {
                guard $0.refreshSourceRevisionID == base.id else { return false }
                return VMBaseStore.publishedRevision(from: $0, in: revisions) == nil
            }
            guard draft == nil else {
                throw AgentVMError("Open the existing refresh VM for this base.")
            }
            let label = "\(base.name) Refresh \(base.number + 1)"
            if (try? VMCreation.validatedName(label)) != nil,
                !records.contains(where: { library.canonicalName($0.name) == library.canonicalName(label) })
            {
                requestedName = label
            }
        }
        let name = try VMCreation.validatedName(requestedName, requiresName: upgradeSource != nil)
        let networkOnStart = testRunID == nil && options.networkOnStart
        let guestCommands = !refreshing && testRunID == nil && upgradeSource == nil && options.guestCommandsOnStart
        let temporary = options.temporary && testRunID == nil && !refreshing && upgradeSource == nil
        guard (testRunID == nil && !refreshing) || options.sharedFolders.isEmpty else {
            throw AgentVMError("Base refresh and Test Run do not use Mac shared folders.")
        }
        try library.checkNameAvailability(name)
        let minimum = try base.resourceMinimum()
        try VMResourceBounds.host(minimum: minimum).validate(cpu: options.cpuCount, memory: options.memoryGiB)
        let shares = try VMSharedFolder.validated(
            options.sharedFolders, supported: base.supportsSharedFolders, library: library)
        let stage = library.root.appending(path: ".cloning-\(id.uuidString)", directoryHint: .isDirectory)
        try registerStage(at: stage)
        defer { removeStage(at: stage) }
        try didStage?(stage)

        let source = bases.directory(base.id)
        let baseDisk = source.appending(path: "disk.asif")
        let identity = VMHardware.newIdentity()
        try await Task.detached(priority: .userInitiated) {
            try stageClone(
                from: source, into: stage, identity: identity, capacity: base.diskGiB, refreshing: refreshing)
        }.value
        try Task.checkCancellation()
        var configurationOptions = options
        configurationOptions.networkOnStart = networkOnStart
        try validateConfiguration(in: stage, options: configurationOptions, baseDisk: refreshing ? nil : baseDisk)

        let record = VMRecord(
            id: id, name: name, release: base.release, build: base.build, diskGiB: base.diskGiB,
            cpuCount: options.cpuCount, memoryGiB: options.memoryGiB, minimumResources: minimum,
            baseRevisionID: refreshing ? nil : base.id, networkOnStart: networkOnStart,
            guestCommandsOnStart: guestCommands ? true : nil,
            temporaryTest: testRunID == nil ? nil : true, refreshSourceRevisionID: refreshing ? base.id : nil,
            sharedFolders: shares, upgradeSourceVMID: upgradeSource?.id,
            copyCodexOnUpgrade: upgradeSource != nil && options.copyCodexOnUpgrade ? true : nil,
            temporaryClone: temporary ? true : nil, deleteOnCleanShutdown: temporary ? true : nil,
            guestSystem: base.guestSystem, unattendedUse: testRunID == nil ? base.unattendedUse : nil,
            verifiedNever: testRunID == nil && base.unattendedUse == .configured ? base.verifiedNever : nil)
        return try library.publish(record, from: stage, credentialSource: .init(base: base), warn: warn)
    }

    private func lockUpgradeSource(
        _ source: VMRecord, for target: VMBaseRevision, in bases: VMBaseStore
    ) throws -> [VMFileLock] {
        let runtime = VMRuntime(library: library, record: source)
        let leases = try runtime.lockStoppedRecord(busy: "Shut down this VM before preparing its replacement.")
        try runtime.requireGuestSetupComplete()
        guard let originalID = source.baseRevisionID,
            try VMBaseUpgrade.permits(target, insteadOf: bases.snapshot(originalID))
        else {
            throw AgentVMError("Choose a newer revision or a different base for the replacement.")
        }
        return leases
    }

    static func openBaseDisk(at url: URL) throws -> DiskImage {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            info.st_mode & 0o222 == 0
        else {
            throw AgentVMError("The base disk is missing or is not protected from writes.")
        }
        let image = try DiskImage(opening: .open(url: url, mode: .readOnly))
        guard image.format == .asif, image.parentUUID == nil, image.layerUUID != nil else {
            throw AgentVMError("The saved base does not contain a standalone ASIF disk.")
        }
        return image
    }

    static func openStack(at overlayURL: URL, baseDisk: URL) throws -> any StackedImage {
        _ = try VMFileIdentity(of: overlayURL)
        let base = try openBaseDisk(at: baseDisk)
        let overlay = try DiskImage(opening: .open(url: overlayURL))
        guard overlay.format == .asif, overlay.parentUUID == base.layerUUID else {
            throw AgentVMError("The VM disk does not match its saved base revision.")
        }
        let stack = try base.appending(overlay)
        guard stack.layers.last?.layerType == .overlay else {
            throw AgentVMError("The VM disk does not contain a writable overlay.")
        }
        return stack
    }

    static func createOverlay(at overlay: URL, baseDisk: URL, capacity: Int) throws {
        let base = try openBaseDisk(at: baseDisk)
        guard capacity > 0, capacity <= Int.max >> 30, base.size == capacity << 30 else {
            throw AgentVMError("The base disk capacity does not match the saved settings.")
        }
        _ = try base.appending(.asifLayer(url: overlay, type: .overlay))
        guard chmod(overlay.path, 0o600) == 0 else {
            throw AgentVMError("Could not protect the clone disk: \(String(cString: strerror(errno)))")
        }
    }

    private func registerStage(at stage: URL) throws {
        let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
        defer { publish.release() }
        try FileManager.default.createDirectory(
            at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    private func removeStage(at stage: URL) {
        do {
            try FileManager.default.removeItem(at: stage)
        } catch CocoaError.fileNoSuchFile {
            // Publishing moves the stage into the library.
        } catch {
            NSLog("Could not remove a partial clone at %@: %@", stage.path, error.localizedDescription)
        }
    }

    @MainActor private func validateConfiguration(in stage: URL, options: VMCloneOptions, baseDisk: URL?) throws {
        try autoreleasepool {
            _ = try VMHardware.configuration(
                directory: stage, cpuCount: options.cpuCount, memoryGiB: options.memoryGiB,
                networkConnected: options.networkOnStart, offersGuestSetup: true, baseDisk: baseDisk)
        }
    }

    static func copyDisk(from source: URL, to destination: URL, baseDisk: URL?, capacity: Int) throws {
        let original = source.appending(path: "disk.asif")
        let copy = destination.appending(path: "disk.asif")
        try validateCopiedDisk(at: original, baseDisk: baseDisk, capacity: capacity)
        try VMBaseStore.copyFile(at: original, to: copy, mode: 0o600)
        try validateCopiedDisk(at: copy, baseDisk: baseDisk, capacity: capacity)
    }

    private static func validateCopiedDisk(at disk: URL, baseDisk: URL?, capacity: Int) throws {
        let size: Int
        if let baseDisk {
            size = try openStack(at: disk, baseDisk: baseDisk).size
        } else {
            _ = try VMFileIdentity(of: disk)
            let image = try DiskImage(opening: .open(url: disk, mode: .readOnly))
            guard image.format == .asif, image.parentUUID == nil, image.layerType == nil else {
                throw AgentVMError("The source VM does not have a standalone ASIF disk.")
            }
            size = image.size
        }
        guard VMResourceBounds.diskGiB.contains(capacity), size == capacity << 30 else {
            throw AgentVMError("The VM disk capacity does not match its saved settings.")
        }
    }

    private func copyPlatform(from source: URL, to stage: URL, identity: VMHardware.Identity) throws {
        for name in ["hardware", "auxiliary"] {
            try VMBaseStore.copyFile(at: source.appending(path: name), to: stage.appending(path: name), mode: 0o600)
        }
        try identity.write(to: stage)
    }

    private func stageClone(
        from source: URL, into stage: URL, identity: VMHardware.Identity, capacity: Int, refreshing: Bool
    ) throws {
        try copyPlatform(from: source, to: stage, identity: identity)
        let disk = stage.appending(path: "disk.asif")
        let baseDisk = source.appending(path: "disk.asif")
        if refreshing {
            let base = try Self.openBaseDisk(at: baseDisk)
            guard capacity > 0, capacity <= Int.max >> 30, base.size == capacity << 30 else {
                throw AgentVMError("The base disk capacity does not match the saved settings.")
            }
            try VMBaseStore.copyFile(at: baseDisk, to: disk, mode: 0o600)
        } else {
            try Self.createOverlay(at: disk, baseDisk: baseDisk, capacity: capacity)
        }
    }
}
