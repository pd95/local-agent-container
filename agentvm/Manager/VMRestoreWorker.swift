import AppKit
import Foundation
import Virtualization

@MainActor
enum VMRestoreWorker {
    static func run(arguments: [String]) async -> Never {
        do {
            guard arguments.count == 3, let id = UUID(uuidString: arguments[2]) else {
                throw AgentVMError("Invalid VM restore worker arguments.")
            }
            let library = VMLibrary(root: URL(filePath: arguments[1], directoryHint: .isDirectory))
            guard VMFileLock.inheritedLease(matches: library.attemptLock(id)) else {
                throw AgentVMError("The installer did not receive the current restore lease.")
            }
            try await install(id: id, library: library)
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func install(id: UUID, library: VMLibrary) async throws {
        let work = library.attemptDirectory(id)
        let exchange = work.appending(path: "installer")
        let cancellation = exchange.appending(path: "cancel")
        let stage = work.appending(path: "partial")
        let attempt = try library.read(VMCreationAttempt.self, from: work.appending(path: "attempt.json"))
        guard attempt.id == id, attempt.status == .restoring else {
            throw AgentVMError("The restore attempt changed before installation.")
        }
        try attempt.options.guestAccount?.validateAutomaticSetup()
        let imageLease = try VMRestoreImageFileLease(attempt.options.validatedImage(), access: .read)
        defer { imageLease.release() }
        let imageURL = imageLease.url
        let image = try await VZMacOSRestoreImage.image(from: imageURL)
        if attempt.options.guestAccount != nil, image.operatingSystemVersion.majorVersion < 27 {
            throw AgentVMError("Guest account setup requires a macOS 27 or later restore image.")
        }
        let shares = try VMSharedFolder.validated(
            attempt.options.sharedFolders ?? [],
            supported: image.operatingSystemVersion.majorVersion >= VMSharedFolder.minimumGuestMajor, library: library)
        try attempt.options.installers?.validate(
            guestMajor: image.operatingSystemVersion.majorVersion, sharedFolders: shares ?? [])
        var setupPlan =
            if attempt.options.savesSetupPlan == true {
                try VMSetupPlan(id: id, installers: attempt.options.installers, reviewsUnattendedUse: true)
            } else { nil as VMSetupPlan? }
        guard !FileManager.default.fileExists(atPath: cancellation.path) else { throw CancellationError() }
        try FileManager.default.createDirectory(
            at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        if let draft = attempt.options.software, !draft.waiting.isEmpty {
            guard setupPlan != nil, image.operatingSystemVersion.majorVersion >= 15 else {
                throw AgentVMError("Software installation requires an AgentVM-Guest setup plan on macOS 15 or later.")
            }
            let queue = try draft.initialQueue(for: id)
            setupPlan?.softwareJobs = Set(queue.jobs.map(\.id))
            try library.write(queue, to: stage.appending(path: VMInstallationQueueStore.filename))
        }
        let (vm, minimum) = try VMHardware.create(options: attempt.options, image: image, directory: stage)
        let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: imageURL)
        let progressFile = exchange.appending(path: "progress.json")
        let watch = Task {
            while !Task.isCancelled {
                if FileManager.default.fileExists(atPath: cancellation.path) {
                    installer.progress.cancel()
                    return
                }
                try? library.write(installer.progress.fractionCompleted, to: progressFile)
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
            }
        }
        defer { watch.cancel() }
        try await installer.install()
        guard !FileManager.default.fileExists(atPath: cancellation.path) else { throw CancellationError() }
        let version = image.operatingSystemVersion
        let release = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        let record = VMRecord(
            id: id, name: attempt.options.name.trimmingCharacters(in: .whitespacesAndNewlines),
            release: release, build: image.buildVersion, diskGiB: attempt.options.diskGiB,
            cpuCount: attempt.options.cpuCount, memoryGiB: attempt.options.memoryGiB, minimumResources: minimum,
            networkOnStart: attempt.options.networkOnStart, guestAccount: attempt.options.guestAccount,
            sharedFolders: shares, setupPlan: setupPlan)
        try library.write(record, to: exchange.appending(path: "restored.json"))
    }
}
