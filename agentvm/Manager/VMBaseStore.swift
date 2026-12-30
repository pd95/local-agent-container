import Darwin
import DiskImageKit
import Foundation

struct VMBaseRevision: Codable, Equatable, Identifiable, Sendable {
    struct Lineage: Codable, Equatable, Sendable {
        let familyID: UUID
        let predecessorID: UUID
        let number: Int
    }

    let id: UUID
    var name: String
    let sourceVMID: UUID
    let release: String
    let build: String
    let diskGiB: Int
    let cpuCount: Int
    let memoryGiB: Int
    var minimumResources: VMResourceMinimum?
    var lineage: Lineage?
    var originRevisionID: UUID?
    var guestSystem: VMGuestSystem?
    var software: GuestSoftwareInventory?
    var unattendedUse: GuestSetupPlan.UnattendedUse?
    var verifiedNever: GuestSessionSettings.Login?

    var familyID: UUID { lineage?.familyID ?? id }
    var number: Int { lineage?.number ?? 1 }
    var revisionTitle: String { "Revision \(number)" }
    var guestVersion: GuestMacOSVersion? { guestSystem?.version ?? GuestMacOSVersion(release) }
    var supportsSharedFolders: Bool { (guestVersion?.major ?? 0) >= VMSharedFolder.minimumGuestMajor }

    var testRunIneligibility: String? {
        let observed = guestSystem.flatMap { $0.version == nil ? nil : $0.release }
        let knownRelease = observed ?? (lineage == nil && originRevisionID == nil ? release : nil)
        guard let knownRelease, let version = GuestMacOSVersion(knownRelease), version.major < 15 else { return nil }
        let detail =
            observed == nil ? "Its restore image is macOS \(knownRelease)." : "Last observed macOS is \(knownRelease)."
        return "Test Run requires macOS 15 or later. \(detail)"
    }

    func resourceMinimum() throws -> VMResourceMinimum {
        guard let memory = UInt64(exactly: memoryGiB), memory <= UInt64.max / VMResourceBounds.gibibyte else {
            throw AgentVMError("The selected base has invalid memory settings.")
        }
        return minimumResources
            ?? VMResourceMinimum(cpuCount: cpuCount, memoryBytes: memory * VMResourceBounds.gibibyte)
    }
}

struct VMBaseStore: Sendable {
    let library: VMLibrary
    var warn: VMAdministratorKeychain.Warning = VMAdministratorKeychain.reportWarning

    func revisions() throws -> [VMBaseRevision] {
        let snapshots = try library.entries(in: library.basesDirectory).map { directory in
            guard let id = UUID(uuidString: directory.lastPathComponent) else {
                throw AgentVMError("The base revision directory is invalid.")
            }
            return try snapshot(id)
        }
        var names: [UUID: String] = [:]
        for family in Set(snapshots.map(\.familyID)) {
            names[family] = try nameOverride(for: family)
        }
        return snapshots.map { snapshot in
            var revision = snapshot
            revision.name = names[snapshot.familyID] ?? snapshot.name
            return revision
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func currentRevisions(in revisions: [VMBaseRevision]) -> [VMBaseRevision] {
        Dictionary(grouping: revisions, by: \.familyID).values.compactMap { family in
            family.max { $0.number < $1.number }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func currentRevisions() throws -> [VMBaseRevision] {
        Self.currentRevisions(in: try revisions())
    }

    static func publishedRevision(from draft: VMRecord, in revisions: [VMBaseRevision]) -> VMBaseRevision? {
        guard let predecessor = draft.refreshSourceRevisionID else { return nil }
        return revisions.first {
            let origin = $0.lineage?.predecessorID ?? $0.originRevisionID
            return $0.sourceVMID == draft.id && origin == predecessor
        }
    }

    func revision(_ id: UUID) throws -> VMBaseRevision {
        var revision = try snapshot(id)
        if let name = try nameOverride(for: revision.familyID) { revision.name = name }
        return revision
    }

    func snapshot(_ id: UUID) throws -> VMBaseRevision {
        let revisionDirectory = directory(id)
        guard FileManager.default.fileExists(atPath: revisionDirectory.path) else {
            throw AgentVMError("Base revision \(id.uuidString) is missing from this library.")
        }
        try library.requireOwnedDirectory(library.basesDirectory)
        try library.requireOwnedDirectory(revisionDirectory)
        let url = revisionDirectory.appending(path: "base.json")
        let revision: VMBaseRevision
        do {
            revision = try library.read(VMBaseRevision.self, from: url)
        } catch CocoaError.fileReadNoSuchFile {
            throw AgentVMError("Base revision \(id.uuidString) is missing from this library.")
        }
        guard revision.id == id else { throw AgentVMError("The base record does not match its revision directory.") }
        guard revision.originRevisionID != id else { throw AgentVMError("The base has an invalid source revision.") }
        if let lineage = revision.lineage {
            guard lineage.number > 1, lineage.number < Int.max, lineage.familyID != id, lineage.predecessorID != id
            else {
                throw AgentVMError("The base has invalid revision history.")
            }
        }
        return revision
    }

    func directory(_ id: UUID) -> URL {
        library.basesDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func leaseURL(_ id: UUID) -> URL {
        library.root.appending(path: ".base-\(id.uuidString).lock")
    }

    static func validatedName(_ enteredName: String) throws -> String {
        let name = enteredName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 80,
            !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            throw AgentVMError("Enter a base name up to 80 bytes without control characters.")
        }
        return name
    }

    func checkedName(_ enteredName: String, excludingFamily family: UUID? = nil) throws -> String {
        let name = try Self.validatedName(enteredName)
        let key = library.canonicalName(name)
        guard try !revisions().contains(where: { $0.familyID != family && library.canonicalName($0.name) == key })
        else {
            throw AgentVMError("A base already uses the name “\(name)”.")
        }
        return name
    }

    func rename(_ expected: VMBaseRevision, to enteredName: String) throws {
        let name = try Self.validatedName(enteredName)
        let test = try VMBaseTestStore(library: library).lockOperation(expected.id)
        defer { test.release() }
        let revision = try VMFileLock(at: leaseURL(expected.id))
        defer { revision.release() }
        let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
        defer { publish.release() }
        guard try currentRevisions().contains(expected) else {
            throw AgentVMError("This base changed. Select its current revision before renaming it.")
        }
        let checked = try checkedName(name, excludingFamily: expected.familyID)
        try library.write(checked, to: nameOverrideURL(for: expected.familyID))
    }

    private func nameOverride(for family: UUID) throws -> String? {
        let file = nameOverrideURL(for: family)
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor == -1, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw AgentVMError("Could not open the base name record.") }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let limit = 1024
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            info.st_mode & 0o022 == 0, 0 < info.st_size, info.st_size <= limit,
            let data = try input.read(upToCount: limit + 1), data.count <= limit,
            let name = try? JSONDecoder().decode(String.self, from: data), let validated = try? Self.validatedName(name)
        else {
            throw AgentVMError("The base name record is invalid.")
        }
        return validated
    }

    private func nameOverrideURL(for family: UUID) -> URL {
        library.basesDirectory.appending(path: ".name-\(family.uuidString).json")
    }

    func save(source: VMRecord, name enteredName: String) throws -> VMBaseRevision {
        let name = try Self.validatedName(enteredName)
        if let origin = source.refreshSourceRevisionID {
            let lease = try VMFileLock(at: leaseURL(origin))
            defer { lease.release() }
            return try save(source: source, name: name, predecessor: nil)
        }
        return try save(source: source, name: name, predecessor: nil)
    }

    func saveRevision(source: VMRecord, replacing expected: VMBaseRevision) throws -> VMBaseRevision {
        guard source.refreshSourceRevisionID == expected.id, source.baseRevisionID == nil else {
            throw AgentVMError("This VM is not the working copy for the selected revision.")
        }
        let tests = VMBaseTestStore(library: library)
        let testLease = try tests.lockOperation(expected.id)
        defer { testLease.release() }
        let lease = try VMFileLock(at: leaseURL(expected.id))
        defer { lease.release() }
        guard try currentRevisions().contains(expected) else {
            throw AgentVMError("The current base revision changed. Open its current revision to start a new refresh.")
        }
        if let test = try tests.journal(expected.id), test.phase != .passed {
            throw AgentVMError("Finish or discard the current revision’s Test Run before saving a new revision.")
        }
        return try save(source: source, name: expected.name, predecessor: expected)
    }

    private func save(source: VMRecord, name: String, predecessor: VMBaseRevision?) throws -> VMBaseRevision {
        try library.prepare()
        let runtime = VMRuntime(library: library, record: source)
        let sourceLeases = try runtime.lockStoppedRecord(busy: "Shut down the VM before saving it as a base.")
        defer { for lease in sourceLeases.reversed() { lease.release() } }
        if source.refreshSourceRevisionID != nil {
            let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
            defer { publish.release() }
            try rejectPublishedRefresh(source)
            try runtime.readRefreshProgress()?.requireSupportedInstallations()
            let queue = try runtime.installationQueue.read()
            if queue.revision != source.id || !queue.jobs.isEmpty {
                guard runtime.refreshIsReadyToSave() else {
                    throw AgentVMError("Finish the queue, restart and finalize this refresh before saving.")
                }
            }
        }
        try runtime.requireGuestSetupComplete()
        guard source.baseRevisionID == nil, source.temporaryTest != true else {
            throw AgentVMError("Saving a base requires a VM restored directly from macOS installation media.")
        }
        guard runtime.hasCleanShutdown() else {
            throw AgentVMError("Start this VM and shut it down normally before saving it as a base.")
        }
        if predecessor == nil {
            _ = try checkedName(name)
            if let origin = source.refreshSourceRevisionID { _ = try snapshot(origin) }
        }

        let id = UUID()
        let stage = library.basesDirectory.appending(path: ".saving-\(id.uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            if FileManager.default.fileExists(atPath: stage.path) {
                do {
                    try FileManager.default.removeItem(at: stage)
                } catch {
                    NSLog("Could not remove a partial base at %@: %@", stage.path, error.localizedDescription)
                }
            }
        }
        try copySnapshot(from: runtime.directory, to: stage, diskGiB: source.diskGiB)
        guard runtime.hasCleanShutdown() else { throw AgentVMError("The source VM changed during the save.") }
        let saved = VMBaseRevision(
            id: id, name: name, sourceVMID: source.id, release: source.release, build: source.build,
            diskGiB: source.diskGiB, cpuCount: source.cpuCount, memoryGiB: source.memoryGiB,
            minimumResources: source.minimumResources,
            lineage: predecessor.map { .init(familyID: $0.familyID, predecessorID: $0.id, number: $0.number + 1) },
            originRevisionID: predecessor == nil ? source.refreshSourceRevisionID : nil,
            guestSystem: runtime.lastObservedShutdownSystem() ?? source.guestSystem,
            software: GuestSoftwareInventory.read(from: runtime.directory),
            unattendedUse: try runtime.unattendedChoice(), verifiedNever: runtime.verifiedNeverAtShutdown())
        try library.write(saved, to: stage.appending(path: "base.json"))

        let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
        defer { publish.release() }
        try rejectPublishedRefresh(source)
        if let predecessor {
            guard try currentRevisions().contains(predecessor) else {
                throw AgentVMError("The current base revision changed while AgentVM was saving the new revision.")
            }
        } else {
            _ = try checkedName(name)
            if let origin = saved.originRevisionID { _ = try snapshot(origin) }
        }
        guard renamex_np(stage.path, directory(id).path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not publish the base: \(String(cString: strerror(errno)))")
        }
        VMAdministratorKeychain.Subject(base: saved).inherit(from: .init(vm: source), in: library, warn: warn)
        if source.refreshSourceRevisionID != nil { try finishRefresh(source, published: saved) }
        return saved
    }

    private func rejectPublishedRefresh(_ source: VMRecord) throws {
        guard source.refreshSourceRevisionID != nil,
            let published = try Self.publishedRevision(from: source, in: revisions())
        else { return }
        try finishRefresh(source, published: published)
        throw AgentVMError("This refresh was already saved as “\(published.name)” \(published.revisionTitle).")
    }

    func recoverPublishedRefresh(_ source: VMRecord, in knownRevisions: [VMBaseRevision]) throws -> VMRecord {
        guard Self.publishedRevision(from: source, in: knownRevisions) != nil else { return source }
        let runtime = VMRuntime(library: library, record: source)
        let leases = try runtime.lockStoppedRecord(busy: "Shut down the VM to finish saving the refresh.")
        defer { for lease in leases.reversed() { lease.release() } }
        let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"))
        defer { publish.release() }
        guard let published = try Self.publishedRevision(from: source, in: revisions()) else { return source }
        return try finishRefresh(source, published: published)
    }

    @discardableResult
    private func finishRefresh(_ source: VMRecord, published: VMBaseRevision) throws -> VMRecord {
        var completed = source
        completed.refreshSourceRevisionID = nil
        completed.guestSystem = published.guestSystem
        do {
            try library.write(completed, to: library.instance(source.id).appending(path: "vm.json"))
        } catch {
            throw AgentVMError(
                "Saved “\(published.name)”, but could not finish updating the refresh VM. "
                    + "AgentVM can finish this after the VM is stopped and its library is writable.")
        }
        return completed
    }

    private func copySnapshot(from source: URL, to stage: URL, diskGiB: Int) throws {
        let sourceDisk = source.appending(path: "disk.asif")
        _ = try VMFileIdentity(of: sourceDisk)
        let geometry = try standaloneGeometry(at: sourceDisk)
        guard diskGiB > 0, diskGiB <= Int.max >> 30, geometry.size == diskGiB << 30 else {
            throw AgentVMError("The source VM’s disk capacity does not match the saved settings.")
        }
        for name in ["hardware", "auxiliary", "disk.asif"] {
            let destination = stage.appending(path: name)
            try Self.copyFile(at: source.appending(path: name), to: destination, mode: 0o400)
        }
        let copied = try standaloneGeometry(at: stage.appending(path: "disk.asif"))
        guard copied.size == geometry.size, copied.blocks == geometry.blocks, copied.blockSize == geometry.blockSize
        else {
            throw AgentVMError("The copied base disk does not match the source.")
        }
    }

    private func standaloneGeometry(at url: URL) throws -> (size: Int, blocks: Int, blockSize: DiskImage.BlockSize) {
        let image = try DiskImage(opening: .open(url: url, mode: .readOnly))
        guard image.format == .asif, image.layerType == nil, image.parentUUID == nil else {
            throw AgentVMError("Saving a base requires a VM restored directly from macOS installation media.")
        }
        return (image.size, image.blockCount, image.blockSize)
    }

    static func copyFile(at source: URL, to destination: URL, mode: mode_t) throws {
        _ = try VMFileIdentity(of: source)
        let flags = copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA_SPARSE | COPYFILE_NOFOLLOW)
        guard copyfile(source.path, destination.path, nil, flags) == 0 else {
            throw AgentVMError("Could not copy \(source.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        guard chmod(destination.path, mode) == 0 else {
            throw AgentVMError(
                "Could not set permissions on \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }
}
