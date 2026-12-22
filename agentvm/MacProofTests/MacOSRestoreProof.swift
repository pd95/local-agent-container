import Darwin
import Foundation
import Testing

@testable import AgentVM

@MainActor
struct MacOSRestoreProof {
    enum Release {
        case monterey, ventura, sonoma
        case cached(VMRestoreImageCatalog.Key)

        var version: OperatingSystemVersion {
            switch self {
            case .monterey: OperatingSystemVersion(majorVersion: 12, minorVersion: 6, patchVersion: 0)
            case .ventura: OperatingSystemVersion(majorVersion: 13, minorVersion: 6, patchVersion: 0)
            case .sonoma: OperatingSystemVersion(majorVersion: 14, minorVersion: 6, patchVersion: 1)
            case .cached(let key):
                OperatingSystemVersion(
                    majorVersion: key.major, minorVersion: key.minor, patchVersion: key.patch)
            }
        }

        var build: String {
            switch self {
            case .monterey: "21G115"
            case .ventura: "22G120"
            case .sonoma: "23G93"
            case .cached(let key): key.build
            }
        }

        var recordVersion: String { "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)" }
        var displayVersion: String {
            version.patchVersion == 0 ? "\(version.majorVersion).\(version.minorVersion)" : recordVersion
        }
        var label: String {
            switch self {
            case .monterey: "Monterey"
            case .ventura: "Ventura"
            case .sonoma: "Sonoma"
            case .cached: "macOS"
            }
        }
        var proofPrefix: String {
            if case .cached = self { return MacOSRestoreProof.cachedProofPrefix }
            return "\(label.lowercased())-proof-"
        }
        var name: String {
            if case .cached = self { return "AgentVM macOS \(displayVersion) (\(build)) Proof" }
            return "AgentVM \(label) \(displayVersion) Proof"
        }
    }

    private struct CachedPreparation: Codable {
        let image: VMRestoreImageCatalog.Key
        let options: VMCreation
    }

    private nonisolated static let cachedProofPrefix = "cached-restore-proof-"
    private static let cachedPreparationFile = "cached-preparation.json"

    let release: Release

    nonisolated static func isEnabled(_ action: String) -> Bool {
        ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == action
    }

    func download() async throws {
        let catalog = try await VMRestoreImageReleaseService.fetch()
        let offer = try #require(catalog.offers.first { $0.build == release.build })
        let library = try existingLibrary() ?? makeLibrary()
        let root = library.root
        _ = try Self.requireProofIdentity(library)
        let lock = try VMFileLock(at: root.appending(path: "proof-operation.lock"))
        defer { lock.release() }

        let progress = RestoreProofProgress()
        progress.title = "Downloading macOS \(release.displayVersion)…"
        progress.detail = "AgentVM is downloading Apple build \(release.build) into a disposable library."
        progress.show()
        defer { progress.close() }
        try writeStatus("Downloading macOS \(release.displayVersion) on \(try hostDescription())", to: root)

        let image = try await VMRestoreImageCache(library: library).acquire(offer) { update in
            switch update {
            case .downloading(let transfer):
                if let total = transfer.expected {
                    progress.restoreFraction = Double(transfer.received) / Double(total)
                }
            case .inspecting:
                progress.title = "Checking macOS \(release.displayVersion)…"
                progress.restoreFraction = nil
            }
        }
        let info = try await VMRestoreImageInfo.load(image)
        try #require(offer.matches(info) && matchesRelease(info))
        try writeStatus("Downloaded and verified \(info.title) on \(try hostDescription()).", to: root)
    }

    func restore() async throws {
        try await restore(in: requireDownloadedLibrary())
    }

    static func prepareNextCachedImage() async throws {
        let lock = try VMFileLock(at: proofParent.appending(path: ".cached-restore-prepare.lock"))
        defer { lock.release() }
        let previous = try existingLibrary(prefix: cachedProofPrefix)
        try #require(previous == nil, "Boot or discard the current cached proof before preparing another one.")
        let receipts = VMRestoreImageBootHistory().receipts()
        let cache = VMRestoreImageCache(library: .configured())
        let entries = try await cache.availableImages()
        let entry = try #require(
            entries.first { receipts[imageKey($0.info)] == nil },
            "Every compatible cached build already has an observed boot on this Mac.")
        let lease = try VMRestoreImageFileLease(entry.url, access: .read)
        defer { lease.release() }
        try #require(lease.holds(entry.identity), "The cached IPSW changed before the proof started.")
        let image = imageKey(entry.info)
        let proof = MacOSRestoreProof(release: .cached(image))
        let preparation = CachedPreparation(image: image, options: proof.options(for: entry))
        let library = try proof.makeLibrary(preparation: preparation)
        try await proof.restore(in: library, preparedOptions: preparation.options)
    }

    static func bootPreparedCachedImage() async throws {
        let (library, preparation) = try cachedPreparation()
        let proof = MacOSRestoreProof(release: .cached(preparation.image))
        try await proof.boot(in: library, preparedOptions: preparation.options)
    }

    static func discardPreparedCachedImage() throws {
        let (library, preparation) = try cachedPreparation()
        try MacOSRestoreProof(release: .cached(preparation.image)).discard(library)
    }

    private static func cachedPreparation() throws -> (VMLibrary, CachedPreparation) {
        let library = try #require(
            try existingLibrary(prefix: cachedProofPrefix),
            "Prepare a cached restore proof first.")
        _ = try requireProofIdentity(library)
        let preparation = try library.read(
            CachedPreparation.self, from: library.root.appending(path: cachedPreparationFile))
        return (library, preparation)
    }

    private static func imageKey(_ info: VMRestoreImageInfo) -> VMRestoreImageCatalog.Key {
        .init(info.version, build: info.build)
    }

    private func restore(in library: VMLibrary, preparedOptions: VMCreation? = nil) async throws {
        let root = library.root
        _ = try Self.requireProofIdentity(library)
        let lock = try VMFileLock(at: root.appending(path: "proof-operation.lock"))
        defer { lock.release() }
        let progress = RestoreProofProgress()
        progress.title = "Restoring macOS \(release.displayVersion)…"
        progress.detail = "The disposable VM will stay stopped after the restore."
        progress.show()
        defer { progress.close() }
        let options = if let preparedOptions { preparedOptions } else { try await self.options(for: library) }
        try writeStatus("Restoring macOS \(release.displayVersion) on \(try hostDescription())", to: root)
        let record = try await restoreOrResume(options, in: library, progress: progress)
        try validate(record, for: options)
        try writeStatus("Restored macOS \(record.release) (\(record.build)) on \(try hostDescription()).", to: root)
    }

    func boot(restoringIfNeeded: Bool = false) async throws {
        try await boot(in: requireDownloadedLibrary(), restoringIfNeeded: restoringIfNeeded)
    }

    private func boot(in library: VMLibrary, restoringIfNeeded: Bool = false, preparedOptions: VMCreation? = nil)
        async throws
    {
        let root = library.root
        let identity = try Self.requireProofIdentity(library)
        let lock = try VMFileLock(at: root.appending(path: "proof-operation.lock"))
        defer { lock.release() }
        var succeeded = false
        defer {
            if succeeded {
                do { try retire(library, identity: identity) } catch {
                    Issue.record("Could not clean up the proof library at \(root.path): \(error)")
                }
            } else {
                print("Retained the proof library at \(root.path).")
            }
        }
        let progress = RestoreProofProgress()
        progress.show()
        defer { progress.close() }
        let options = if let preparedOptions { preparedOptions } else { try await self.options(for: library) }
        progress.title = "Starting macOS \(release.displayVersion)…"
        progress.detail = "The disposable VM will boot with networking disconnected."
        let record: VMRecord
        if restoringIfNeeded {
            record = try await restoreOrResume(options, in: library, progress: progress)
        } else {
            let records = try library.records()
            try #require(records.count == 1, "Run the restore proof before starting the boot proof.")
            record = try #require(records.first)
        }
        try validate(record, for: options)
        let runtime = VMRuntime(library: library, record: record)
        try #require(!VMFileLock.isHeld(at: runtime.lock))
        let bootID = UUID()
        let process = try runtime.spawn(bootID: bootID, showConsole: true, offline: true)
        let observedAt: Date
        do {
            observedAt = try await verifyConsole(
                runtime, process: process, bootID: bootID, root: root, progress: progress)
        } catch {
            let startup = (try? String(contentsOf: runtime.logFile, encoding: .utf8)) ?? ""
            let host = (try? hostDescription()) ?? "unknown host"
            print("Offline boot \(bootID) failed observation on \(host): \(startup)")
            try await VMGuestSetupCoordinator.stopOwnedRunner(process)
            throw error
        }
        try await VMGuestSetupCoordinator.stopOwnedRunner(process)
        try #require(!VMFileLock.isHeld(at: runtime.lock))
        succeeded = true
        let image = VMRestoreImageCatalog.Key(release.version, build: record.build)
        try VMRestoreImageBootHistory().record(.init(image: image, host: .current(), observedAt: observedAt))
    }

    func discard() throws {
        try discard(requireDownloadedLibrary())
    }

    private func discard(_ library: VMLibrary) throws {
        let identity = try Self.requireProofIdentity(library)
        let lock = try VMFileLock(at: library.root.appending(path: "proof-operation.lock"))
        defer { lock.release() }
        try retire(library, identity: identity)
    }

    private func retire(_ library: VMLibrary, identity: (dev_t, ino_t)) throws {
        let root = library.root
        let records = try library.records()
        let attempts = try library.attempts()
        let bases = try VMBaseStore(library: library).revisions()
        try #require(records.count + attempts.count <= 1 && bases.isEmpty)
        var locks: [VMFileLock] = []
        defer {
            for lock in locks { lock.release() }
        }
        if let record = records.first {
            try #require(record.build == release.build && record.name == release.name)
            let runtime = VMRuntime(library: library, record: record)
            locks.append(try VMFileLock(at: runtime.directory.appending(path: "launch.lock")))
            locks.append(try VMFileLock(at: runtime.lock))
        }
        if let attempt = attempts.first {
            try #require(attempt.options.name == release.name)
            locks.append(try library.lockAttempt(attempt.id))
        }
        let installers = VMRestoreImageCache(library: library).directory
        var imageLease: VMRestoreImageFileLease?
        defer { imageLease?.release() }
        if FileManager.default.fileExists(atPath: installers.path) {
            try library.requireOwnedDirectory(installers)
            locks.append(try VMFileLock(at: installers.appending(path: ".\(release.build).lock")))
            let image = installers.appending(path: "macOS-\(release.build).ipsw")
            if FileManager.default.fileExists(atPath: image.path) {
                let original = try VMFileIdentity(of: image)
                let lease = try VMRestoreImageFileLease(image, access: .change)
                imageLease = lease
                try #require(lease.holds(original))
                try #require(VMFileIdentity(of: image) == original)
            }
        }
        try #require(library.records() == records)
        let currentAttempts = try library.attempts()
        try #require(currentAttempts.map(\.id) == attempts.map(\.id))
        let current = try Self.requireProofIdentity(library)
        try #require(current == identity)
        let retired = root.deletingLastPathComponent().appending(path: ".retired-\(UUID().uuidString)")
        guard renamex_np(root.path, retired.path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not retire the disposable proof library at \(root.path).")
        }
        let retiredIdentity = try Self.requireProofIdentity(VMLibrary(root: retired), ownerName: root.lastPathComponent)
        try #require(retiredIdentity == identity)
        try FileManager.default.removeItem(at: retired)
    }

    private func requireDownloadedLibrary() throws -> VMLibrary {
        try #require(try existingLibrary(), "Run the download phase for macOS \(release.displayVersion) first.")
    }

    private func options(for library: VMLibrary) async throws -> VMCreation {
        let images = try await VMRestoreImageCache(library: library).availableImages()
        let entry = try #require(images.first { matchesRelease($0.info) })
        return options(for: entry)
    }

    private func options(for entry: VMRestoreImageCache.Entry) -> VMCreation {
        let resources = entry.info.resourceBounds
        var options = VMCreation(image: entry.url, name: release.name)
        switch release {
        case .cached: break  // Use the same default disk size as Create VM.
        default: options.diskGiB = 64
        }
        options.cpuCount = min(max(4, resources.cpuCount.lowerBound), resources.cpuCount.upperBound)
        options.memoryGiB = min(max(8, resources.memoryGiB.lowerBound), resources.memoryGiB.upperBound)
        options.networkOnStart = false
        return options
    }

    private func restoreOrResume(_ options: VMCreation, in library: VMLibrary, progress: RestoreProofProgress)
        async throws -> VMRecord
    {
        let records = try library.records()
        let attempts = try library.attempts()
        let bases = try VMBaseStore(library: library).revisions()
        try #require(records.count + attempts.count <= 1 && bases.isEmpty)
        if let record = records.first { return record }
        guard let attempt = attempts.first else {
            return try await restore(library.begin(options), in: library, progress: progress)
        }
        try #require(attempt.options == options)
        let directory = library.attemptDirectory(attempt.id)
        let exchange = directory.appending(path: "installer", directoryHint: .isDirectory)
        let receipt = exchange.appending(path: "restored.json")
        let lock = try library.lockAttempt(attempt.id)
        defer { lock.release() }
        var receiptStatus = stat()
        if lstat(receipt.path, &receiptStatus) != 0 {
            guard errno == ENOENT else { throw AgentVMError("Could not read the installer receipt.") }
            lock.release()
            return try await restore(attempt, in: library, progress: progress)
        }
        try library.requireOwnedDirectory(exchange)
        try #require(!FileManager.default.fileExists(atPath: exchange.appending(path: "cancel").path))
        _ = try VMFileIdentity(of: receipt)
        let record = try library.read(VMRecord.self, from: receipt)
        try #require(record.id == attempt.id)
        try validate(record, for: options)
        let stage = directory.appending(path: "partial", directoryHint: .isDirectory)
        try library.requireOwnedDirectory(stage)
        for name in ["disk.asif", "hardware", "identity", "auxiliary", "mac-address"] {
            let file = try VMFileIdentity(of: stage.appending(path: name))
            try #require(file.size > 0)
        }
        let published = try library.publish(record, from: stage)
        try FileManager.default.removeItem(at: directory)
        return published
    }

    private func matchesRelease(_ info: VMRestoreImageInfo) -> Bool {
        info.build == release.build && info.version.majorVersion == release.version.majorVersion
            && info.version.minorVersion == release.version.minorVersion
            && info.version.patchVersion == release.version.patchVersion
    }

    private func validate(_ record: VMRecord, for options: VMCreation) throws {
        try #require(record.release == release.recordVersion && record.build == release.build)
        try #require(record.name == options.name && record.diskGiB == options.diskGiB)
        try #require(record.cpuCount == options.cpuCount && record.memoryGiB == options.memoryGiB)
        try #require(record.networkOnStart == false && record.guestAccount == nil && record.baseRevisionID == nil)
    }

    private func restore(_ attempt: VMCreationAttempt, in library: VMLibrary, progress: RestoreProofProgress)
        async throws -> VMRecord
    {
        let operation = VMRestore(library: library)
        let observe = Task {
            while !Task.isCancelled {
                progress.restoreFraction = operation.progress
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        defer { observe.cancel() }
        return try await operation.run(attempt)
    }

    private func verifyConsole(
        _ runtime: VMRuntime, process: Process, bootID: UUID, root: URL, progress: RestoreProofProgress
    ) async throws -> Date {
        let boot = try await runtime.waitForBoot(process, id: bootID)
        try #require(!boot.networkConnected)
        try writeStatus(
            "Awaiting Setup Assistant in console PID \(process.processIdentifier) with boot \(bootID)", to: root)
        let deadline = ContinuousClock.now + .seconds(120)
        progress.title = "Checking the macOS \(release.displayVersion) guest console…"
        progress.detail = "Verification waits for the guest to show Setup Assistant."
        progress.shutdownDeadline = deadline
        let evidence = root.appending(path: "setup-assistant-\(bootID)")
        while process.isRunning, ContinuousClock.now < deadline {
            if (try? String(contentsOf: evidence, encoding: .utf8)) == "\(release.displayVersion) \(release.build)\n" {
                print("Verified Setup Assistant for \(release.name) on \(try hostDescription()).")
                return .now
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        let state = process.isRunning ? "runner still active after 120 seconds" : "runner exited before observation"
        try writeStatus("Setup Assistant was not observed for boot \(bootID): \(state).", to: root)
        throw AgentVMError("Setup Assistant was not observed for macOS \(release.displayVersion): \(state).")
    }

    private func makeLibrary(preparation: CachedPreparation? = nil) throws -> VMLibrary {
        let name = release.proofPrefix + UUID().uuidString
        let root = Self.proofParent.appending(path: name, directoryHint: .isDirectory)
        guard mkdir(root.path, 0o700) == 0 else { throw AgentVMError("Could not create a disposable restore library.") }
        let library = VMLibrary(root: root)
        do {
            if let preparation {
                try library.write(preparation, to: root.appending(path: Self.cachedPreparationFile))
            }
            try Data(root.lastPathComponent.utf8).write(to: root.appending(path: ".proof-owner"), options: .atomic)
            return library
        } catch {
            try FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private func existingLibrary() throws -> VMLibrary? {
        try Self.existingLibrary(prefix: release.proofPrefix)
    }

    private static func existingLibrary(prefix: String) throws -> VMLibrary? {
        let contents = try FileManager.default.contentsOfDirectory(
            at: Self.proofParent, includingPropertiesForKeys: nil)
        let candidates = contents.filter { location in
            let name = location.lastPathComponent
            return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
        try #require(candidates.count <= 1, "Keep one proof library for this release.")
        return candidates.first.map { VMLibrary(root: $0, mustExist: true) }
    }

    private static func requireProofIdentity(_ library: VMLibrary, ownerName: String? = nil) throws -> (dev_t, ino_t) {
        let root = library.root
        try library.requireOwnedDirectory(root)
        let marker = root.appending(path: ".proof-owner")
        _ = try VMFileIdentity(of: marker)
        let owner = try String(contentsOf: marker, encoding: .utf8)
        var identity = stat()
        guard owner == (ownerName ?? root.lastPathComponent), lstat(root.path, &identity) == 0,
            identity.st_mode & S_IFMT == S_IFDIR, identity.st_uid == geteuid()
        else { throw AgentVMError("Could not verify the owner of the proof library.") }
        return (identity.st_dev, identity.st_ino)
    }

    private static var proofParent: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build", directoryHint: .isDirectory)
    }

    private func writeStatus(_ message: String, to root: URL) throws {
        try Data((message + "\n").utf8).write(to: root.appending(path: "proof-status"), options: .atomic)
    }

    private func hostDescription() throws -> String {
        try VMRestoreImageBootHistory.Host.current().description
    }

}
