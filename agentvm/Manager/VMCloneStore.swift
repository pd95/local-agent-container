import Darwin
import DiskImageKit
import Foundation

struct VMCloneOptions: Sendable {
    var name = ""
    var cpuCount: Int
    var memoryGiB: Int
    var networkOnStart = false

    init(base: VMBaseRevision) {
        cpuCount = base.cpuCount
        memoryGiB = base.memoryGiB
    }
}

struct VMCloneStore: Sendable {
    let library: VMLibrary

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
    private func create(
        from selected: VMBaseRevision, options: VMCloneOptions, testRunID: UUID? = nil,
        refreshing: Bool = false, didStage: ((URL) throws -> Void)? = nil
    ) async throws -> VMRecord {
        let bases = VMBaseStore(library: library)
        try library.prepare()
        let lease = try VMFileLock(at: bases.leaseURL(selected.id))
        defer { lease.release() }
        let base = try bases.revision(selected.id)
        guard try bases.currentRevisions().contains(selected) else {
            throw AgentVMError("Select the current base revision and try again.")
        }
        let id = testRunID ?? UUID()
        var requestedName = testRunID == nil ? options.name : "Test VM \(id.uuidString)"
        if refreshing {
            let records = try library.records()
            guard !records.contains(where: { $0.refreshSourceRevisionID == base.id }) else {
                throw AgentVMError("Open the existing refresh VM for this base.")
            }
            let label = "\(base.name) Refresh \(base.number + 1)"
            if (try? VMCreation.validatedName(label)) != nil,
                !records.contains(where: { library.canonicalName($0.name) == library.canonicalName(label) })
            {
                requestedName = label
            }
        }
        let name = try VMCreation.validatedName(requestedName)
        let networkOnStart = testRunID == nil && options.networkOnStart
        try library.checkNameAvailability(name)
        let minimum = try base.resourceMinimum()
        try VMResourceBounds.host(minimum: minimum).validate(cpu: options.cpuCount, memory: options.memoryGiB)
        let stage = library.root.appending(path: ".cloning-\(id.uuidString)", directoryHint: .isDirectory)
        try registerStage(at: stage)
        defer {
            if FileManager.default.fileExists(atPath: stage.path) {
                do {
                    try FileManager.default.removeItem(at: stage)
                } catch {
                    NSLog("Could not remove a partial clone at %@: %@", stage.path, error.localizedDescription)
                }
            }
        }
        try didStage?(stage)

        let source = bases.directory(base.id)
        let baseDisk = source.appending(path: "disk.asif")
        let identity = VMHardware.newIdentity()
        try await Task.detached(priority: .userInitiated) {
            try stageClone(
                from: source, into: stage, identity: identity, capacity: base.diskGiB, refreshing: refreshing)
        }.value
        try Task.checkCancellation()
        try autoreleasepool {
            _ = try VMHardware.configuration(
                directory: stage, cpuCount: options.cpuCount, memoryGiB: options.memoryGiB,
                networkConnected: networkOnStart, offersGuestSetup: true, baseDisk: refreshing ? nil : baseDisk)
        }

        let record = VMRecord(
            id: id, name: name, release: base.release, build: base.build, diskGiB: base.diskGiB,
            cpuCount: options.cpuCount, memoryGiB: options.memoryGiB, minimumResources: minimum,
            baseRevisionID: refreshing ? nil : base.id, networkOnStart: networkOnStart,
            temporaryTest: testRunID == nil ? nil : true, refreshSourceRevisionID: refreshing ? base.id : nil)
        return try library.publish(record, from: stage)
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

    private func stageClone(
        from source: URL, into stage: URL, identity: VMHardware.Identity, capacity: Int, refreshing: Bool
    ) throws {
        for name in ["hardware", "auxiliary"] {
            try VMBaseStore.copyFile(
                at: source.appending(path: name), to: stage.appending(path: name), mode: 0o600)
        }
        try identity.write(to: stage)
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
