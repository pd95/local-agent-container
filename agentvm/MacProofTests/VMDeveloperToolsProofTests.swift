import AppKit
import Darwin
import SwiftUI
import Testing

@testable import AgentVM

@MainActor
struct VMDeveloperToolsProofTests {
    private struct Cue: Encodable {
        let managerPID: Int32
        let installer: String
        let tool: GuestDeveloperTool
    }

    private let cue = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/developer-tools-proof.json")
    private let account = VMGuestAccount(
        fullName: "Developer Tools Proof", username: "toolsproof", installGuestAutomatically: true)

    private var credential: URL { cue.deletingPathExtension().appendingPathExtension("credential") }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func installsAndCompilesWithCLTThroughManagerInAnOfflineGuest() async throws {
        let result = try await run(.commandLineTools, installer: "Command_Line_Tools_for_Xcode_27.3.dmg")
        #expect(result.version == "27.3.0.0.1796019205")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func preparesGuestForSavedAdministratorCLT() async throws {
        try await prepareSavedAdministratorGuest(in: .developerToolsKeychain)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func preparesSourceForGuestPasswordCopy() async throws {
        try await prepareSavedAdministratorGuest(in: .passwordCopy)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func preparesSourceForGuestAdministratorEnrollment() async throws {
        try await prepareSavedAdministratorGuest(in: .administratorEnrollment)
    }

    static let savedAdministratorProofPassword = "AgentVM-proof-!$'\"\\-CLT"
    static let passwordCopyProofPassword = "agentvmproof1234"

    private func prepareSavedAdministratorGuest(in workspace: AssistedRestoreCheckpoint.Workspace) async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, leases) = try await seed.workingCopy(for: workspace, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: source)
        let password =
            workspace == .passwordCopy ? Self.passwordCopyProofPassword : Self.savedAdministratorProofPassword
        do {
            try await prepareGuest(runtime, password: password)
            try requireCleanRetirement(runtime)
            if workspace == .developerToolsKeychain {
                let target = try VMAdministratorKeychain.Subject(vm: source).target(in: work.library)
                try VMAdministratorKeychain(target: target).save(.init(username: account.username, password: password))
            }
        } catch {
            try work.removeVerifiedLibrary(matching: checkpoint)
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func installsAndCompilesCLTWithTheSavedAdministrator() async throws {
        try await runSavedAdministratorCLT(usesWrongPassword: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func rejectsTheWrongSavedAdministratorBeforeInstallingCLT() async throws {
        try await runSavedAdministratorCLT(usesWrongPassword: true)
    }

    private func runSavedAdministratorCLT(usesWrongPassword: Bool) async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, leases) = try await seed.workingCopy(
            for: .developerToolsKeychain, guestAccount: account, requireExisting: true)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let record = try ordinaryRecord(.init(library: work.library, record: source))
        let runtime = VMRuntime(library: work.library, record: record)
        let target = try VMAdministratorKeychain.Subject(vm: record).target(in: work.library)
        let store = VMAdministratorKeychain(target: target)
        let root = (0..<5).reduce(URL(filePath: #filePath)) { directory, _ in directory.deletingLastPathComponent() }
        let installer = root.appending(path: "agentvm/.agentvm/installers/Command_Line_Tools_for_Xcode_27.3.dmg")
        do {
            if usesWrongPassword {
                try store.save(.init(username: account.username, password: "Wrong-AgentVM-proof-password!"))
            }
            let model = ManagerModel(library: work.library)
            try await model.startDeveloperTools(
                record, installers: .init(tools: [.commandLineTools: installer], additionalFiles: []),
                savedAdministrator: target, expectedUsername: account.username)
            if usesWrongPassword {
                try await waitForSavedPasswordRejection(in: runtime)
            } else {
                let result = try await waitForInstallation(
                    runtime, tool: .commandLineTools, deadline: .now + .seconds(160), requiresSavedAdministrator: true)
                #expect(result.version == "27.3.0.0.1796019205")
            }
        } catch {
            try await stop(runtime)
            try store.forget()
            try work.removeVerifiedLibrary(matching: checkpoint)
            throw error
        }
        try await stop(runtime)
        try store.forget()
        try work.removeVerifiedLibrary(matching: checkpoint)
    }

    private func waitForSavedPasswordRejection(in runtime: VMRuntime) async throws {
        let deadline = ContinuousClock.now + .seconds(50)
        while .now < deadline {
            if let boot = runtime.status(), let report = VMDeveloperToolsRun.readStatus(in: runtime),
                report.jobID == boot.id
            {
                try #require(!boot.networkConnected)
                try #require(report.results.isEmpty, "The wrong password reached the CLT installer.")
                let rejected = report.message?.hasPrefix("The guest rejected the saved password.") == true
                if report.phase == .approval, rejected {
                    return
                }
                if report.phase.isFinished {
                    throw AgentVMError(report.message ?? "The wrong-password check did not reach the native prompt.")
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("macOS did not report what happened to the wrong saved password.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func preparesGuestForXcodeInstallation() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, leases) = try await seed.workingCopy(for: .developerToolsXcode, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: source)
        do {
            let location = xcodeCredential(for: runtime)
            let password: String
            if let saved = try readCredential(at: location) {
                password = saved
            } else {
                try #require(try runtime.readGuestSetupJournal() == nil)
                try #require(try runtime.recordedFirstStartup() == nil)
                password = newPassword()
                try writeCredential(password, to: location)
            }
            try await prepareGuest(runtime, password: password)
            try requireCleanRetirement(runtime)
        } catch {
            try work.removeVerifiedLibrary(matching: checkpoint)
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func installsAndVerifiesXcodeThroughManagerInAnOfflineGuest() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, leases) = try await seed.workingCopy(
            for: .developerToolsXcode, guestAccount: account, requireExisting: true)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: source)
        try clearInteractionFiles()
        defer { removeInteractionFiles() }
        let result: GuestDeveloperToolsReport.Result
        do {
            let password = try #require(try readCredential(at: xcodeCredential(for: runtime)))
            let record = try ordinaryRecord(runtime)
            try writeCredential(password, to: credential)
            result = try await inspectManager(
                record, library: work.library, tool: .xcode, installer: "Xcode_27.3.xip",
                deadline: ContinuousClock.now + .seconds(230))
        } catch {
            try work.removeVerifiedLibrary(matching: checkpoint)
            throw error
        }
        try work.removeVerifiedLibrary(matching: checkpoint)
        #expect(result.version == "27.3" && result.build == "27C47")
        #expect(result.needsFirstLaunch != true)
        #expect(result.xcodeBuild?.isValid == true && result.xcodeBuild?.build == "27C47")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func verifiesOnlineToolsInTheSavedDemo() async throws {
        let library = VMLibrary.configured(environment: [:])
        let matches = try library.records().filter { $0.name == "AgentVM Demo — Setup Checklist" }
        try #require(matches.count == 1)
        let runtime = VMRuntime(library: library, record: try #require(matches.first))
        let expected: Set<GuestDeveloperTool> = [.commandLineTools, .codex, .homebrew]
        let deadline = ContinuousClock.now + .seconds(100)
        while ContinuousClock.now < deadline {
            if let boot = runtime.status(), let report = VMDeveloperToolsRun.readStatus(in: runtime),
                report.jobID == boot.id
            {
                try #require(boot.networkConnected && boot.privateSetupEndpoint == nil)
                if report.phase.isFinished {
                    let failures = report.results.compactMap(\.failure).joined(separator: " ")
                    guard report.phase == .complete else {
                        throw AgentVMError(report.message ?? "Online setup ended in \(report.phase). \(failures)")
                    }
                    #expect(Set(report.results.map(\.tool)) == expected)
                    #expect(report.results.allSatisfy { $0.version != nil && $0.failure == nil })
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The saved demo did not report a completed online installation in the proof window.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func verifiesHomebrewInTheSavedOfflineDemo() async throws {
        let library = VMLibrary.configured(environment: [:])
        let matches = try library.records().filter { $0.name == "AgentVM Demo — Setup Checklist" }
        try #require(matches.count == 1)
        let runtime = VMRuntime(library: library, record: try #require(matches.first))
        let deadline = ContinuousClock.now + .seconds(100)
        while ContinuousClock.now < deadline {
            if let boot = runtime.status(), let report = VMDeveloperToolsRun.readStatus(in: runtime),
                report.jobID == boot.id
            {
                try #require(!boot.networkConnected)
                if report.phase.isFinished {
                    let result = report.results.first { $0.tool == .homebrew }
                    guard report.phase == .complete else {
                        let message = result?.failure ?? report.message ?? "Homebrew setup ended in \(report.phase)."
                        throw AgentVMError(message)
                    }
                    let run = VMDeveloperToolsRun(runtime: runtime, id: boot.id)
                    if !FileManager.default.fileExists(atPath: run.directory.path) {
                        #expect(result?.version == "7.0.17")
                        #expect(boot.installerShare == .attached)
                        return
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The saved demo did not report a verified Homebrew version within the proof window.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func verifiesCodexArchiveInTheSavedOfflineDemo() async throws {
        let library = VMLibrary.configured(environment: [:])
        let matches = try library.records().filter { $0.name == "AgentVM Demo — Setup Checklist" }
        try #require(matches.count == 1)
        let runtime = VMRuntime(library: library, record: try #require(matches.first))
        let deadline = ContinuousClock.now + .seconds(100)
        while ContinuousClock.now < deadline {
            if let boot = runtime.status(), let report = VMDeveloperToolsRun.readStatus(in: runtime),
                report.jobID == boot.id, report.phase.isFinished
            {
                try #require(boot.networkConnected == false && boot.privateSetupEndpoint == nil)
                try #require(boot.installerShare == .attached)
                let result = try #require(report.results.first { $0.tool == .codex })
                guard report.phase == .complete else {
                    throw AgentVMError(result.failure ?? report.message ?? "The local Codex install did not complete.")
                }
                #expect(result.version != nil && result.failure == nil)
                let run = VMDeveloperToolsRun(runtime: runtime, id: boot.id)
                if !FileManager.default.fileExists(atPath: run.directory.path) { return }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The saved demo did not verify and retire the local Codex archive within the proof window.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func verifiesSharedInstallersInRegularLibrary() async throws {
        let library = VMLibrary.configured(environment: [:])
        let matches = try library.records().filter {
            $0.name == "AgentVM Proof — Installers" && $0.guestAccount?.username == "installerproof"
        }
        try #require(matches.count == 1)
        let runtime = VMRuntime(library: library, record: try #require(matches.first))
        let deadline = ContinuousClock.now + .seconds(210)
        while ContinuousClock.now < deadline {
            if let boot = runtime.status(), let report = VMDeveloperToolsRun.readStatus(in: runtime),
                boot.id == report.jobID, report.phase.isFinished
            {
                guard report.phase == .complete else {
                    let failure = report.results.compactMap(\.failure).joined(separator: " ")
                    throw AgentVMError(report.message ?? "Installer ended in \(report.phase). \(failure)")
                }
                #expect(!boot.networkConnected && boot.additionalInstallerFiles == true)
                let clt = report.results.first { $0.tool == .commandLineTools }
                let xcode = report.results.first { $0.tool == .xcode }
                #expect(clt?.version == "27.3.0.0.1796019205")
                #expect(xcode?.version == "27.3" && xcode?.build == "27C47")
                let run = VMDeveloperToolsRun(runtime: runtime, id: boot.id)
                let files = run.directory.appending(path: GuestDeveloperToolsJob.additionalFilesName)
                #expect(try FileManager.default.contentsOfDirectory(atPath: files.path) == ["README.md"])
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The regular-library VM did not report a completed installation within this proof window.")
    }

    private func run(_ tool: GuestDeveloperTool, installer: String) async throws -> GuestDeveloperToolsReport.Result {
        let deadline = ContinuousClock.now + .seconds(230)
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        try clearInteractionFiles()
        defer { removeInteractionFiles() }
        let password = newPassword()
        let (work, leases) = try await seed.workingCopy(for: .developerTools, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: source)
        let result: GuestDeveloperToolsReport.Result
        do {
            try await prepareGuest(runtime, password: password)
            let record = try ordinaryRecord(runtime)
            try writeCredential(password, to: credential)
            result = try await inspectManager(
                record, library: work.library, tool: tool, installer: installer, deadline: deadline)
        } catch {
            try work.removeVerifiedLibrary(matching: checkpoint)
            throw error
        }
        try work.removeVerifiedLibrary(matching: checkpoint)
        return result
    }

    private func prepareGuest(_ runtime: VMRuntime, password: String) async throws {
        let progress = RestoreProofProgress()
        progress.title = "Preparing a disposable Developer Tools VM…"
        progress.show()
        defer { progress.close() }
        _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
            password: password, until: .retired
        ) { progress.title = $0.rawValue }
    }

    private func clearInteractionFiles() throws {
        for url in [cue, credential] {
            guard unlink(url.path) == 0 || errno == ENOENT else {
                throw AgentVMError("Could not clear the previous Developer Tools proof interaction files.")
            }
        }
    }

    private func removeInteractionFiles() {
        _ = unlink(cue.path)
        _ = unlink(credential.path)
    }

    private func xcodeCredential(for runtime: VMRuntime) -> URL {
        runtime.directory.appending(path: ".xcode-proof-credential")
    }

    private func newPassword() -> String {
        UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    private func writeCredential(_ password: String, to location: URL) throws {
        let descriptor = open(location.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw AgentVMError("Could not publish the disposable proof credential.") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: Data(password.utf8))
    }

    private func readCredential(at location: URL) throws -> String? {
        let descriptor = open(location.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw AgentVMError("Could not read the disposable proof credential.") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            info.st_mode & 0o777 == 0o600, info.st_nlink == 1, info.st_size == 32,
            let data = try file.read(upToCount: 33), data.count == 32,
            data.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw AgentVMError("The disposable proof credential is invalid.") }
        return String(decoding: data, as: UTF8.self)
    }

    private func requireCleanRetirement(_ runtime: VMRuntime) throws {
        let journal = try #require(try runtime.readGuestSetupJournal())
        try #require(journal.provesRetirement && runtime.hasCleanShutdown(bootID: journal.request.bootID))
    }

    private func ordinaryRecord(_ runtime: VMRuntime) throws -> VMRecord {
        let locks = try runtime.lockStoppedRecord(busy: "The disposable proof VM is still running.")
        defer { for lock in locks.reversed() { lock.release() } }
        try requireCleanRetirement(runtime)
        var record = runtime.record
        record.name = "Developer Tools Proof"
        record.guestAccount = nil
        record.networkOnStart = false
        try runtime.library.write(record, to: runtime.directory.appending(path: "vm.json"))
        return record
    }

    private func inspectManager(
        _ record: VMRecord, library: VMLibrary, tool: GuestDeveloperTool, installer: String,
        deadline: ContinuousClock.Instant
    ) async throws -> GuestDeveloperToolsReport.Result {
        let root = (0..<5).reduce(URL(filePath: #filePath)) { directory, _ in directory.deletingLastPathComponent() }
        let source = root.appending(path: "agentvm/.agentvm/installers").appending(path: installer)
        _ = try tool.installer(at: source)
        let window = NSWindow(contentViewController: NSHostingController(rootView: ManagerView(library: library)))
        window.title = "AgentVM Installer Proof"
        window.setContentSize(NSSize(width: 940, height: 680))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        defer { window.close() }
        try library.write(Cue(managerPID: getpid(), installer: source.path, tool: tool), to: cue)
        let runtime = VMRuntime(library: library, record: record)
        do {
            let result = try await waitForInstallation(runtime, tool: tool, deadline: deadline)
            try await stop(runtime)
            return result
        } catch {
            try await stop(runtime)
            throw error
        }
    }

    private func waitForInstallation(
        _ runtime: VMRuntime, tool: GuestDeveloperTool, deadline: ContinuousClock.Instant,
        requiresSavedAdministrator: Bool = false
    ) async throws -> GuestDeveloperToolsReport.Result {
        while ContinuousClock.now < deadline {
            if let status = runtime.status(), let report = VMDeveloperToolsRun.readStatus(in: runtime) {
                try #require(!status.networkConnected)
                if report.phase.isFinished {
                    let result = report.results.first { $0.tool == tool }
                    guard report.phase == .complete else {
                        throw AgentVMError(result?.failure ?? report.message ?? "Installer ended in \(report.phase).")
                    }
                    if requiresSavedAdministrator {
                        try #require(report.usedSavedAdministrator == true)
                        try #require(report.cltWasAbsent == true)
                    }
                    let media = VMDeveloperToolsRun(runtime: runtime, id: report.jobID).directory
                    if !FileManager.default.fileExists(atPath: media.path) { return try #require(result) }
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The native installer has not reported a verified result within this proof window.")
    }

    private func stop(_ runtime: VMRuntime) async throws {
        guard let boot = runtime.status() else { return }
        try runtime.request(.stop, boot: boot)
        let deadline = ContinuousClock.now + .seconds(32)
        while VMFileLock.isHeld(at: runtime.lock), ContinuousClock.now < deadline {
            if let current = runtime.status(), current.id == boot.id, current.shutdown == .forceAvailable {
                try runtime.request(.forceStop, boot: current)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        try #require(!VMFileLock.isHeld(at: runtime.lock))
    }
}
