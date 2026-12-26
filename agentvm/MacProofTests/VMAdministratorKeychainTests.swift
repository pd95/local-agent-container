import Foundation
import Security
import Testing

@testable import AgentVM

@MainActor
struct VMAdministratorKeychainTests {
    private struct Fixture: Codable {
        let vm: UUID
        let base: UUID
        let revision: UUID
        let plantedBy: Int32
    }

    private var library: VMLibrary {
        let project = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return VMLibrary(root: project.appending(path: ".build/keychain-administrator-proof"))
    }

    private var witness: URL { library.root.appending(path: "owned-keychain-proof.json") }

    @Test func separatesVMsAndBaseRevisionsByStableIdentity() throws {
        let id = UUID()
        let data = VMHardware.newIdentity().machineIdentifier
        let target = try VMAdministratorKeychain.Target.vm(id, machineIdentity: data)
        let same = try VMAdministratorKeychain.Target.vm(id, machineIdentity: data)
        let differentRecord = try VMAdministratorKeychain.Target.vm(UUID(), machineIdentity: data)
        let differentMachine = try VMAdministratorKeychain.Target.vm(
            id, machineIdentity: VMHardware.newIdentity().machineIdentifier)
        #expect(target == same)
        #expect(target != differentRecord)
        #expect(target != differentMachine)
        #expect(target.scope != VMAdministratorKeychain.Target.baseRevision(id).scope)
        #expect(VMAdministratorKeychain.Target.baseRevision(id) != .baseRevision(UUID()))
    }

    @Test func forgottenLegacyEntryCannotBeRestoredByAnOutstandingUpdate() {
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let account = GuestAdministratorVerification.Account(session: session, username: "proof")
        let legacy = GuestAdministratorVerification.Status(boot: UUID(), account: account, saved: true, generation: nil)
        let absent = GuestAdministratorVerification.Status(
            boot: legacy.boot, account: account, saved: false, generation: nil)
        #expect(!VMGuestAdministratorController.matchesSavedEntry(legacy, nil))
        #expect(VMGuestAdministratorController.matchesSavedEntry(absent, nil))
    }

    @Test func aMatchingXcodeRequestCannotArmTheSavedAdministratorListener() {
        let digest = String(repeating: "a", count: 64)
        let jobID = UUID()
        let request = GuestCLTAuthorization.Request(
            job: jobID, manifestDigest: digest, username: "proof", accountID: UUID())
        let grant = GuestCLTAuthorization.Grant(
            vm: UUID(), machineIdentifier: digest, request: request, password: "synthetic", generation: UUID())
        let archive = GuestDeveloperToolsJob.Media(tool: .xcode, format: "xip", bytes: 10, digest: digest)
        var job = GuestDeveloperToolsJob(id: jobID, media: [archive], xcodeAgreement: digest)
        #expect(job.isValid)
        #expect(!grant.authorizes(job, digest: digest))
        job.usesSavedAdministrator = true
        #expect(!job.isValid && !grant.authorizes(job, digest: digest))
        job.xcodeAgreement = nil
        #expect(!job.isValid && !grant.authorizes(job, digest: digest))
        let clt = GuestDeveloperToolsJob.Media(tool: .commandLineTools, format: "dmg", bytes: 10, digest: digest)
        job = .init(id: jobID, media: [clt, archive], usesSavedAdministrator: true)
        #expect(!grant.authorizes(job, digest: digest))
        job = .init(id: jobID, media: [clt], usesSavedAdministrator: true)
        #expect(grant.authorizes(job, digest: digest))
        #expect(!grant.authorizes(job, digest: String(repeating: "b", count: 64)))
        job.usesSavedAdministrator = nil
        #expect(!grant.authorizes(job, digest: digest))
    }

    @Test func boundCredentialsRequireTheSameAccountEvenWhenNamesMatch() {
        let accountID = UUID()
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let account = GuestAdministratorVerification.Account(session: session, username: "proof", accountID: accountID)
        let legacy = VMAdministratorKeychain.Summary(username: "proof", generation: nil)
        var bound = legacy
        bound.accountID = accountID
        #expect(legacy.matches(username: "proof", accountID: nil))
        #expect(bound.matches(account))
        #expect(!bound.matches(username: "proof", accountID: UUID()))
        #expect(!bound.matches(username: "proof", accountID: nil))
        #expect(!bound.matches(username: "other", accountID: accountID))
        let grant = GuestCLTAuthorization.Request(
            job: UUID(), manifestDigest: "proof", username: "proof", accountID: accountID)
        var changed = grant
        changed.accountID = UUID()
        #expect(!grant.accepts(changed))
        changed.accountID = nil
        #expect(!grant.accepts(changed))
        #expect(changed.accepts(grant))
    }

    @Test func unmatchedAccountRequiresAnExplicitReplacementBeforeReadingThePassword() throws {
        let account = GuestAdministratorVerification.Account(
            session: .init(guestBoot: UUID(), user: 501, app: UUID()), username: "proof", accountID: UUID())
        let status = GuestAdministratorVerification.Status(
            boot: UUID(), account: account, saved: false, generation: UUID())
        let recheck = VMGuestAdministratorController.Request(vm: UUID(), status: status, candidate: nil)
        #expect(throws: VMAdministratorKeychain.Failure.self) {
            try recheck.requireMatchingAccountOrReplacement()
        }
        let replacement = VMGuestAdministratorController.Request(
            vm: recheck.vm, status: status, candidate: try credential(1))
        try replacement.requireMatchingAccountOrReplacement()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func rejectsAConcurrentReplacementOrDeletion() throws {
        let target = VMAdministratorKeychain.Target.baseRevision(UUID())
        let store = VMAdministratorKeychain(target: target, service: "local.agentctl.agentvm.keychain-proof")
        defer { try? store.forget() }
        let first = try credential(1)
        let second = try credential(2)
        try store.replace(first, ifCurrent: nil)
        let entry = try #require(try store.entry())
        let generation = try #require(entry.generation)
        #expect(try store.summary()?.generation == generation)
        let accountID = UUID()
        try store.replace(second, ifCurrent: entry, accountID: accountID)
        #expect(try store.summary()?.generation != generation)
        #expect(try store.summary()?.accountID == accountID)
        #expect(throws: VMAdministratorKeychain.Failure.self) { try store.replace(first, ifCurrent: entry) }
        #expect(try store.savedUsername() == second.username)
        let current = try #require(try store.entry())
        try store.replace(second, ifCurrent: current, accountID: accountID, inherited: true)
        #expect(try store.summary()?.inherited == true)
        #expect(throws: VMAdministratorKeychain.Failure.self) { try store.replace(first, ifCurrent: current) }
        let latest = try #require(try store.entry())
        try store.forget()
        #expect(throws: VMAdministratorKeychain.Failure.self) { try store.replace(first, ifCurrent: latest) }
        #expect(try store.savedUsername() == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func guestEnrollmentPreservesAnExistingPassword() throws {
        let machine = VMHardware.newIdentity()
        let target = try VMAdministratorKeychain.Target.vm(UUID(), machineIdentity: machine.machineIdentifier)
        let store = VMAdministratorKeychain(target: target, service: "local.agentctl.agentvm.keychain-proof")
        defer { try? store.forget() }
        let first = try credential(1)
        let second = try credential(2)
        #expect(try store.addIfAbsent(first))
        #expect(try !store.addIfAbsent(second))
        let entry = try #require(try store.read())
        #expect(entry.username == first.username)
        let passwordMatches = entry.password == first.password
        #expect(passwordMatches)
        try store.forget()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func savesVMAndBaseRevisionPasswordsBeforeRebuild() async throws {
        let group = try #require(VMAdministratorKeychain.accessGroup, "Use the signed AgentVM build.")
        try verifySignedBundle(group: group)
        try #require(!FileManager.default.fileExists(atPath: library.root.path), "Clean up the previous proof first.")
        let fixture = Fixture(
            vm: UUID(), base: UUID(), revision: UUID(), plantedBy: ProcessInfo.processInfo.processIdentifier)
        try library.prepare()
        try library.write(fixture, to: witness)
        let machine = VMRecord(
            id: fixture.vm, name: "Keychain Proof VM", release: "27.3", build: "26C62", diskGiB: 32, cpuCount: 2,
            memoryGiB: 4)
        let directory = library.instance(machine.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try VMHardware.newIdentity().write(to: directory)
        try library.write(machine, to: directory.appending(path: "vm.json"))
        for (id, lineage) in [
            (fixture.base, nil),
            (fixture.revision, VMBaseRevision.Lineage(familyID: fixture.base, predecessorID: fixture.base, number: 2)),
        ] {
            let base = VMBaseRevision(
                id: id, name: "Keychain Proof Base", sourceVMID: fixture.vm, release: "27.3", build: "26C62",
                diskGiB: 32, cpuCount: 2, memoryGiB: 4, lineage: lineage)
            let directory = VMBaseStore(library: library).directory(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try library.write(base, to: directory.appending(path: "base.json"))
        }
        for (index, store) in try stores(fixture).enumerated() {
            try store.save(credential(index))
        }
        try await verifyUnrelatedProcessCannotRead(group: group, revision: fixture.revision)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func readsRenamedVMAndExactBaseRevisionPasswordsAfterRebuild() throws {
        let fixture = try library.read(Fixture.self, from: witness)
        try #require(fixture.plantedBy != ProcessInfo.processInfo.processIdentifier, "Restart the signed test host.")
        let vmURL = library.instance(fixture.vm).appending(path: "vm.json")
        var record = try library.read(VMRecord.self, from: vmURL)
        record.name = "Renamed Keychain Proof VM"
        try library.write(record, to: vmURL)
        let baseStore = VMBaseStore(library: library)
        let current = try baseStore.revision(fixture.revision)
        let renamed = "Renamed Keychain Proof Base"
        try baseStore.rename(current, to: renamed)
        #expect(try baseStore.revision(fixture.base).name == renamed)
        #expect(try baseStore.revision(fixture.revision).name == renamed)
        let stores = try stores(fixture)
        for (index, store) in stores.enumerated() {
            let entry = try #require(try store.read())
            let expected = try credential(index)
            #expect(entry.username == expected.username)
            let passwordMatches = entry.password == expected.password
            #expect(passwordMatches)
        }
        let vm = try #require(stores.first)
        try vm.save(credential(3))
        #expect(try vm.savedUsername() == "proof-3")
        try vm.forget()
        #expect(try vm.savedUsername() == nil)
        for (index, store) in stores.dropFirst().enumerated() {
            #expect(try store.savedUsername() == "proof-\(index + 1)")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func removesTheIsolatedKeychainProof() throws {
        try library.requireOwnedDirectory(library.root)
        let fixture = try library.read(Fixture.self, from: witness)
        for store in try stores(fixture) { try store.forget() }
        try FileManager.default.removeItem(at: library.root)
    }

    private func stores(_ fixture: Fixture) throws -> [VMAdministratorKeychain] {
        let record = try #require(try library.records().first { $0.id == fixture.vm })
        let store = VMBaseStore(library: library)
        let subjects = [
            VMAdministratorKeychain.Subject(vm: record),
            .init(base: try store.revision(fixture.base)),
            .init(base: try store.revision(fixture.revision)),
        ]
        return try subjects.map { subject in
            let target = try subject.target(in: library)
            return VMAdministratorKeychain(target: target, service: "local.agentctl.agentvm.keychain-proof")
        }
    }

    private func credential(_ index: Int) throws -> VMAdministratorKeychain.Credential {
        try .init(username: "proof-\(index)", password: "synthetic-!@#$%\\'\"-\(index)")
    }

    private func verifySignedBundle(group: String) throws {
        let app = Bundle.main.bundleURL
        #expect(FileManager.default.fileExists(atPath: app.appending(path: "Contents/embedded.provisionprofile").path))
        let guest = app.appending(path: "Contents/Resources/AgentVM Setup/AgentVM-Guest.app")
        var guestCode: SecStaticCode?
        try #require(SecStaticCodeCreateWithPath(guest as CFURL, [], &guestCode) == errSecSuccess)
        var info: CFDictionary?
        let code = try #require(guestCode)
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        try #require(SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess)
        let details = info as? [String: Any]
        let entitlements = details?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let groups = entitlements?["keychain-access-groups"] as? [String]
        #expect(groups?.contains(group) != true)
        #expect(entitlements?["com.apple.application-identifier"] as? String != group)
    }

    private func verifyUnrelatedProcessCannotRead(group: String, revision: UUID) async throws {
        let source = """
            import Darwin
            import Foundation
            import LocalAuthentication
            import Security

            guard CommandLine.arguments.count == 3 else { exit(2) }
            let context = LAContext()
            context.interactionNotAllowed = true
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccessGroup as String: CommandLine.arguments[1],
                kSecAttrAccount as String: CommandLine.arguments[2],
                kSecAttrService as String: "local.agentctl.agentvm.keychain-proof.base-revision",
                kSecUseDataProtectionKeychain as String: true,
                kSecAttrSynchronizable as String: false,
                kSecReturnData as String: true,
                kSecUseAuthenticationContext as String: context,
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            exit(item == nil && (status == errSecMissingEntitlement || status == errSecItemNotFound) ? 0 : 1)
            """
        let input = library.root.appending(path: "UnrelatedKeychainClient.swift")
        let client = library.root.appending(path: "unrelated-keychain-client")
        try Data(source.utf8).write(to: input, options: .withoutOverwriting)
        let compiler = try await runProofProcess(
            URL(filePath: "/usr/bin/xcrun"), arguments: ["swiftc", input.path, "-o", client.path])
        try #require(compiler == 0, "Could not compile the unrelated Keychain client.")
        let status = try await runProofProcess(client, arguments: [group, revision.uuidString])
        #expect(status == 0, "An unrelated process must be denied by Keychain.")
    }

    private func runProofProcess(_ executable: URL, arguments: [String]) async throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(25)
        while process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(!process.isRunning, "The unrelated Keychain client timed out.")
        return process.terminationStatus
    }
}
