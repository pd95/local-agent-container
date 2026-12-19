import Darwin
import DiskImageKit
import Foundation

struct VMBaseRevision: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let sourceVMID: UUID
    let release: String
    let build: String
    let diskGiB: Int
    let cpuCount: Int
    let memoryGiB: Int
    var minimumResources: VMResourceMinimum?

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

    func revisions() throws -> [VMBaseRevision] {
        try library.entries(in: library.basesDirectory).map { directory in
            guard let id = UUID(uuidString: directory.lastPathComponent) else {
                throw AgentVMError("The base revision directory is invalid.")
            }
            return try revision(id)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func revision(_ id: UUID) throws -> VMBaseRevision {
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
        return revision
    }

    func directory(_ id: UUID) -> URL {
        library.basesDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func leaseURL(_ id: UUID) -> URL {
        library.root.appending(path: ".base-\(id.uuidString).lock")
    }

    func checkedName(_ enteredName: String) throws -> String {
        let name = enteredName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 80,
            !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            throw AgentVMError("Enter a base name up to 80 bytes without control characters.")
        }
        let key = library.canonicalName(name)
        guard try !revisions().contains(where: { library.canonicalName($0.name) == key }) else {
            throw AgentVMError("A base already uses the name “\(name)”.")
        }
        return name
    }

    func save(source: VMRecord, name enteredName: String) throws -> VMBaseRevision {
        let name = try checkedName(enteredName)
        try library.prepare()
        let runtime = VMRuntime(library: library, record: source)
        let launch = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
        defer { launch.release() }
        guard !VMFileLock.isHeld(at: runtime.lock) else {
            throw AgentVMError("Shut down the VM before saving it as a base.")
        }
        let runner = try VMFileLock(at: runtime.lock)
        defer { runner.release() }
        let current = try library.read(VMRecord.self, from: runtime.directory.appending(path: "vm.json"))
        guard current == source else { throw AgentVMError("The source VM changed. Select it again.") }
        try runtime.requireGuestSetupComplete()
        guard source.baseRevisionID == nil else {
            throw AgentVMError("Saving a base requires a VM restored directly from macOS installation media.")
        }
        guard runtime.hasCleanShutdown() else {
            throw AgentVMError("Start this VM and shut it down normally before saving it as a base.")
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
            minimumResources: source.minimumResources)
        try library.write(saved, to: stage.appending(path: "base.json"))

        let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
        defer { publish.release() }
        _ = try checkedName(name)
        guard renamex_np(stage.path, directory(id).path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not publish the base: \(String(cString: strerror(errno)))")
        }
        return saved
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
