import Darwin
import Foundation
import Testing

@testable import AgentVM

@MainActor
struct SonomaRestoreProofTests {
    private static let proofPrefix = "sonoma-proof-"

    @Test(.enabled(if: SonomaRestoreProofTests.isEnabled, "Run the AgentVM Sonoma Restore Proof scheme."))
    func downloadsSonoma() async throws {
        let catalog = try await VMRestoreImageReleaseService.fetch()
        let offer = try #require(catalog.offers.first { $0.build == "23G93" })
        let library = try existingLibrary() ?? makeLibrary()
        let root = library.root
        _ = try requireProofIdentity(library)
        let lock = try VMFileLock(at: root.appending(path: "proof-operation.lock"))
        defer { lock.release() }

        let progress = RestoreProofProgress()
        progress.title = "Downloading macOS 14.6.1…"
        progress.detail = "AgentVM is downloading Apple build 23G93 into a disposable library."
        progress.show()
        defer { progress.close() }
        try writeStatus("Downloading macOS 14.6.1 on \(try chipName())", to: root)

        let image = try await VMRestoreImageCache(library: library).acquire(offer) { update in
            switch update {
            case .downloading(let transfer):
                if let total = transfer.expected {
                    progress.restoreFraction = Double(transfer.received) / Double(total)
                }
            case .inspecting:
                progress.title = "Checking macOS 14.6.1…"
                progress.restoreFraction = nil
            }
        }
        let info = try await VMRestoreImageInfo.load(image)
        try #require(offer.matches(info) && isSonoma(info))
        try writeStatus("Downloaded and verified \(info.title). Run the Sonoma boot proof next.", to: root)
    }

    @Test(.enabled(if: SonomaRestoreProofTests.isEnabled, "Run the AgentVM Sonoma Restore Proof scheme."))
    func restoresAndBootsSonoma() async throws {
        let library = try #require(try existingLibrary(), "Run downloadsSonoma in the Sonoma proof scheme first.")
        let root = library.root
        let identity = try requireProofIdentity(library)
        let lock = try VMFileLock(at: root.appending(path: "proof-operation.lock"))
        defer { lock.release() }
        var succeeded = false
        defer {
            if succeeded {
                do {
                    let current = try requireProofIdentity(library)
                    guard current == identity else { throw AgentVMError("The proof library changed during the run.") }
                    try FileManager.default.removeItem(at: root)
                } catch {
                    Issue.record("Could not clean up Sonoma proof library at \(root.path): \(error)")
                }
            } else {
                print("Retained the Sonoma proof library at \(root.path).")
            }
        }
        let progress = RestoreProofProgress()
        progress.show()
        defer { progress.close() }
        let images = try await VMRestoreImageCache(library: library).availableImages()
        let entry = try #require(images.first { isSonoma($0.info) })
        let info = entry.info
        try writeStatus("Restoring or resuming \(info.title) on \(try chipName())", to: root)
        progress.title = "Restoring macOS 14.6.1…"
        progress.detail = "The disposable VM will boot with networking disconnected."
        var options = VMCreation(image: entry.url, name: "AgentVM Sonoma 14.6.1 Proof")
        options.diskGiB = 64
        options.cpuCount = max(4, info.resourceBounds.cpuCount.lowerBound)
        options.memoryGiB = max(8, info.resourceBounds.memoryGiB.lowerBound)
        options.networkOnStart = false

        let record = try await restoreOrResume(options, in: library, progress: progress)
        try validate(record, for: options)
        let runtime = VMRuntime(library: library, record: record)
        try #require(!VMFileLock.isHeld(at: runtime.lock))
        let bootID = UUID()
        let process = try runtime.spawn(bootID: bootID, showConsole: true, offline: true)
        do {
            try await verifyConsole(runtime, process: process, bootID: bootID, root: root, progress: progress)
        } catch {
            try await VMGuestSetupCoordinator.stopOwnedRunner(process)
            throw error
        }
        try await VMGuestSetupCoordinator.stopOwnedRunner(process)
        try #require(!VMFileLock.isHeld(at: runtime.lock))
        succeeded = true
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
            guard errno == ENOENT else { throw AgentVMError("Could not read the Sonoma installer receipt.") }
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

    private func isSonoma(_ info: VMRestoreImageInfo) -> Bool {
        info.build == "23G93" && info.version.majorVersion == 14
            && info.version.minorVersion == 6 && info.version.patchVersion == 1
    }

    private func validate(_ record: VMRecord, for options: VMCreation) throws {
        try #require(record.release == "14.6.1" && record.build == "23G93")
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
    ) async throws {
        let boot = try await runtime.waitForBoot(process, id: bootID)
        try #require(!boot.networkConnected)
        try writeStatus(
            "Awaiting Sonoma Setup Assistant in console PID \(process.processIdentifier) with boot \(bootID)", to: root)
        let deadline = ContinuousClock.now + .seconds(120)
        progress.title = "Checking the Sonoma guest console…"
        progress.detail = "Verification waits for the guest to show Setup Assistant."
        progress.shutdownDeadline = deadline
        let evidence = root.appending(path: "setup-assistant-\(bootID)")
        while process.isRunning, ContinuousClock.now < deadline {
            if (try? String(contentsOf: evidence, encoding: .utf8)) == "14.6.1 23G93\n" {
                print("Verified Sonoma Setup Assistant at \(runtime.library.root.path) on \(try chipName()).")
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The Sonoma guest did not show confirmed Setup Assistant before the proof deadline.")
    }

    private func makeLibrary() throws -> VMLibrary {
        let root = Self.proofParent.appending(path: Self.proofPrefix + UUID().uuidString, directoryHint: .isDirectory)
        guard mkdir(root.path, 0o700) == 0 else { throw AgentVMError("Could not create a disposable Sonoma library.") }
        try Data(root.lastPathComponent.utf8).write(to: root.appending(path: ".proof-owner"), options: .atomic)
        return VMLibrary(root: root)
    }

    private func existingLibrary() throws -> VMLibrary? {
        let contents = try FileManager.default.contentsOfDirectory(
            at: Self.proofParent, includingPropertiesForKeys: nil)
        let candidates = contents.filter { location in
            let name = location.lastPathComponent
            return name.hasPrefix(Self.proofPrefix)
                && UUID(uuidString: String(name.dropFirst(Self.proofPrefix.count))) != nil
        }
        try #require(candidates.count <= 1, "Keep one Sonoma proof library for this test.")
        return candidates.first.map { VMLibrary(root: $0, mustExist: true) }
    }

    private func requireProofIdentity(_ library: VMLibrary) throws -> (dev_t, ino_t) {
        let root = library.root
        try library.requireOwnedDirectory(root)
        let marker = root.appending(path: ".proof-owner")
        _ = try VMFileIdentity(of: marker)
        let owner = try String(contentsOf: marker, encoding: .utf8)
        var identity = stat()
        guard owner == root.lastPathComponent, lstat(root.path, &identity) == 0,
            identity.st_mode & S_IFMT == S_IFDIR, identity.st_uid == geteuid()
        else { throw AgentVMError("Could not verify the owner of the Sonoma proof library.") }
        return (identity.st_dev, identity.st_ino)
    }

    private static var proofParent: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build", directoryHint: .isDirectory)
    }

    private func writeStatus(_ message: String, to root: URL) throws {
        try Data((message + "\n").utf8).write(to: root.appending(path: "proof-status"), options: .atomic)
    }

    private func chipName() throws -> String {
        var value = [CChar](repeating: 0, count: 128)
        var size = value.count
        guard sysctlbyname("machdep.cpu.brand_string", &value, &size, nil, 0) == 0 else {
            throw AgentVMError("Could not identify the host processor.")
        }
        return String(decoding: value.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    nonisolated private static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "sonoma"
    }
}
