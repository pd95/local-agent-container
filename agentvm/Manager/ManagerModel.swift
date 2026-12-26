import Foundation

@MainActor
@Observable
final class ManagerModel {
    let library: VMLibrary
    private(set) var records: [VMRecord] = []
    private(set) var attempts: [VMCreationAttempt] = []
    private(set) var bases: [VMBaseRevision] = []
    private(set) var vmCatalogReadable = false
    private(set) var baseCatalogReadable = false
    private(set) var cleanVMs: Set<UUID> = []
    private(set) var startRequirements: [UUID: VMStartRequirement] = [:]
    private(set) var activeGuestSetups: Set<UUID> = []
    private(set) var guestSetupProgress: [UUID: VMGuestSetupCoordinator.Phase] = [:]
    private(set) var savingBases: Set<UUID> = []
    private(set) var cloningBases: Set<UUID> = []
    private(set) var cloningVMs: Set<UUID> = []
    private(set) var baseTests: [UUID: VMBaseTest] = [:]
    private(set) var activeTests: Set<UUID> = []
    private(set) var baseTestLeases: Set<UUID> = []
    private(set) var busyTestVMs: Set<UUID> = []
    private(set) var testBoots: [UUID: VMBoot] = [:]
    private(set) var boots: [UUID: VMBoot] = [:]
    private(set) var starting: Set<UUID> = []
    private(set) var trashing: Set<UUID> = []
    private(set) var startupFailures: [UUID: String] = [:]
    private(set) var developerToolsReports: [UUID: GuestDeveloperToolsReport] = [:]
    private(set) var codexMigrations: [UUID: VMCodexMigration.Phase] = [:]
    private(set) var readyRefreshVMs: Set<UUID> = []
    private(set) var setupPlans: [UUID: GuestSetupPlan] = [:]
    private(set) var progress: Double?
    private(set) var cancelling = false
    private(set) var activeAttempt: UUID?
    private(set) var administratorRevision = 0
    private var pendingTrashCredentials: [VMLibraryTrash.CredentialRetry] = []
    private(set) var retryingTrashCredentials = false
    var selection: UUID?
    var notice: String?

    @ObservationIgnored private var restore: VMRestore?

    var trashCredentialRetries: [VMLibraryTrash.CredentialRetry] {
        guard !pendingTrashCredentials.isEmpty, let identity = try? VMBaseTest.Directory.identity(at: library.root)
        else { return [] }
        return pendingTrashCredentials.filter { $0.libraryDirectory == identity }
    }

    var hasOwnedOperations: Bool {
        activeAttempt != nil || !starting.isEmpty || !savingBases.isEmpty || !cloningBases.isEmpty
            || !cloningVMs.isEmpty || !activeTests.isEmpty || !trashing.isEmpty || retryingTrashCredentials
    }

    var currentBases: [VMBaseRevision] { VMBaseStore.currentRevisions(in: bases) }

    func currentBase(inFamilyOf base: VMBaseRevision) -> VMBaseRevision? {
        currentBases.first { $0.familyID == base.familyID }
    }

    func previousRevisions(of base: VMBaseRevision) -> [VMBaseRevision] {
        bases.filter { $0.familyID == base.familyID && $0.number < base.number }.sorted { $0.number > $1.number }
    }

    func refreshDraft(for base: VMBaseRevision) -> VMRecord? {
        records.first { $0.refreshSourceRevisionID == base.id && isRefreshPending($0) }
    }

    func isRefreshPending(_ record: VMRecord) -> Bool {
        record.refreshSourceRevisionID != nil && VMBaseStore.publishedRevision(from: record, in: bases) == nil
    }

    init(library: VMLibrary) {
        self.library = library
    }

    func reload() {
        progress = restore?.progress
        var readVMs = false
        var readBases = false
        defer {
            vmCatalogReadable = readVMs
            baseCatalogReadable = readBases
        }
        do {
            let savedAttempts = try library.attempts()
            let savedRecords = try library.records().filter { $0.temporaryTest != true }
            let store = VMBaseStore(library: library)
            let catalog = Result { try store.revisions() }
            let knownRevisions = (try? catalog.get()) ?? []
            records = savedRecords.map { (try? store.recoverPublishedRefresh($0, in: knownRevisions)) ?? $0 }
            readVMs = true
            let recordIDs = Set(records.map(\.id))
            attempts = savedAttempts.filter { !recordIDs.contains($0.id) }
            boots = Dictionary(
                uniqueKeysWithValues: records.compactMap { record in
                    VMRuntime(library: library, record: record).status().map { (record.id, $0) }
                })
            setupPlans = Dictionary(
                uniqueKeysWithValues: records.compactMap { record in
                    guard record.setupPlan != nil else { return nil }
                    let runtime = VMRuntime(library: library, record: record)
                    return (try? runtime.setupSnapshot(boot: boots[record.id])).map { (record.id, $0) }
                })
            developerToolsReports = Dictionary(
                uniqueKeysWithValues: records.compactMap { record in
                    let runtime = VMRuntime(library: library, record: record)
                    return VMDeveloperToolsRun.readStatus(in: runtime).map { (record.id, $0) }
                })
            codexMigrations = Dictionary(
                uniqueKeysWithValues: records.filter { $0.copyCodexOnUpgrade == true }.map { record in
                    let migration = VMCodexMigration(library: library, replacement: record)
                    return (record.id, migration.phase(records: records, boots: boots))
                })
            cleanVMs = Set(
                records.compactMap { record in
                    let runtime = VMRuntime(library: library, record: record)
                    guard boots[record.id] == nil, !VMFileLock.isHeld(at: runtime.lock), runtime.hasCleanShutdown()
                    else { return nil }
                    return record.id
                })
            readyRefreshVMs = Set(
                records.compactMap { record in
                    guard record.refreshSourceRevisionID != nil, cleanVMs.contains(record.id),
                        VMRuntime(library: library, record: record).refreshIsReadyToSave()
                    else { return nil }
                    return record.id
                })
            startRequirements = Dictionary(
                uniqueKeysWithValues: records.map { record in
                    let runtime = VMRuntime(library: library, record: record)
                    let unavailable: VMStartRequirement = runtime.automaticSetupAccount == nil ? .normal : .isolated
                    return (record.id, (try? runtime.startRequirement()) ?? unavailable)
                })
            activeGuestSetups = Set(
                records.compactMap { record in
                    let runtime = VMRuntime(library: library, record: record)
                    return runtime.automaticSetupAccount != nil && VMFileLock.isHeld(at: runtime.privateSetupLock)
                        ? record.id : nil
                })
            bases = try catalog.get()
            readBases = true
            reloadBaseTests()
            let visible = records.map(\.id) + attempts.map(\.id) + bases.map(\.id)
            if let selection, !visible.contains(selection) { self.selection = nil }
            if selection == nil, visible.count == 1 { selection = visible.first }
        } catch {
            notice = error.localizedDescription
        }
    }

    private func reloadBaseTests() {
        let store = VMBaseTestStore(library: library)
        var observed: [UUID: VMBaseTest] = [:]
        var busyVMs: Set<UUID> = []
        var leases: Set<UUID> = []
        var boots: [UUID: VMBoot] = [:]
        for base in bases {
            if store.isBusy(base.id) { leases.insert(base.id) }
            do {
                guard let test = try store.journal(base.id) else { continue }
                observed[base.id] = test
                if let runtime = try store.runtime(for: test) {
                    if VMFileLock.isHeld(at: runtime.lock) { busyVMs.insert(base.id) }
                    boots[base.id] = runtime.status()
                }
            } catch {
                notice = error.localizedDescription
            }
        }
        baseTests = observed
        baseTestLeases = leases
        busyTestVMs = busyVMs
        testBoots = boots
    }

    func observeLibrary() async {
        while !Task.isCancelled {
            reload()
            do {
                try await Task.sleep(for: .milliseconds(700))
            } catch {
                return
            }
        }
    }

    @discardableResult
    func create(
        _ options: VMCreation, replacing previous: VMCreationAttempt?, password: String? = nil,
        rememberAdministrator: Bool = false
    ) async -> Process? {
        guard activeAttempt == nil else { return nil }
        do {
            _ = try options.validatedImage()
            if options.guestAccount != nil, password == nil {
                throw AgentVMError("Re-enter the guest password before retrying the restore.")
            }
            var attempt: VMCreationAttempt
            if let previous {
                attempt = previous
                attempt.options = options
            } else {
                attempt = try library.begin(options)
            }
            selection = attempt.id
            activeAttempt = attempt.id
            let operation = VMRestore(library: library)
            restore = operation
            defer {
                restore = nil
                activeAttempt = nil
                cancelling = false
                reload()
            }
            let record = try await operation.run(attempt)
            restore = nil
            if rememberAdministrator, let password { saveAdministrator(for: record, password: password) }
            reload()
            let legacyInstallers = record.setupPlan == nil ? options.installers : nil
            return await start(record, password: password, installers: legacyInstallers)
        } catch {
            reload()
            if attempts.first(where: { $0.id == selection })?.message == nil {
                notice = error.localizedDescription
            }
            return nil
        }
    }

    func cancel() {
        cancelling = true
        restore?.cancel()
    }

    func discard(_ attempt: VMCreationAttempt) {
        do {
            try library.discard(attempt.id)
            if selection == attempt.id { selection = nil }
            reload()
        } catch {
            notice = error.localizedDescription
        }
    }

    @discardableResult
    func start(
        _ record: VMRecord, password: String? = nil, installers: VMInstallerSelection? = nil, offline: Bool? = nil,
        rememberAdministrator: Bool = false
    ) async -> Process? {
        guard starting.insert(record.id).inserted else { return nil }
        startupFailures[record.id] = nil
        defer {
            starting.remove(record.id)
            guestSetupProgress[record.id] = nil
            reload()
        }
        let runtime = VMRuntime(library: library, record: record)
        do {
            let started = try await runtime.startWithGuestSetup(
                showConsole: true, offline: offline, password: password, installers: installers
            ) { phase in
                self.guestSetupProgress[record.id] = phase
            }
            if started.setupRunner != nil, let warning = started.boot.startupWarning { notice = warning }
            if rememberAdministrator, let password { saveAdministrator(for: record, password: password) }
            return started.setupRunner
        } catch {
            var message = error.localizedDescription
            if installers != nil {
                if (try? runtime.startRequirement()) == .verifyGuestSetup {
                    message += " Choose Finish Verification first."
                }
                message += " \(VMStartup.installerRetryHint)"
            }
            startupFailures[record.id] = message
            return nil
        }
    }

    private func saveAdministrator(for record: VMRecord, password: String) {
        guard let username = record.guestAccount?.username else { return }
        do {
            try VMAdministratorKeychain.Subject(vm: record).save(
                .init(username: username, password: password), in: library, matching: record)
            administratorRevision += 1
        } catch {
            notice = "Could not remember the guest password. \(error.localizedDescription)"
        }
    }

    func startDeveloperTools(
        _ record: VMRecord, installers: VMInstallerSelection, savedAdministrator: VMAdministratorKeychain.Target? = nil,
        expectedUsername: String? = nil
    ) async throws {
        guard starting.insert(record.id).inserted else { throw AgentVMError("This VM is already starting.") }
        defer {
            starting.remove(record.id)
            reload()
        }
        let authorization: (VMAdministratorKeychain.Target, VMAdministratorKeychain.Entry)?
        if let savedAdministrator {
            let subject = VMAdministratorKeychain.Subject(vm: record)
            guard installers.isLocalCLTOnly, try subject.target(in: library) == savedAdministrator else {
                throw VMAdministratorKeychain.Failure.changed
            }
            do {
                guard let entry = try VMAdministratorKeychain(target: savedAdministrator).entry(),
                    entry.credential.username == expectedUsername, !entry.summary.inherited
                else { throw VMAdministratorKeychain.Failure.changed }
                authorization = (savedAdministrator, entry)
            } catch {
                throw AgentVMError(
                    "The saved administrator couldn’t be used. Clear the option to approve in the guest.")
            }
        } else {
            authorization = nil
        }
        _ = try await VMRuntime(library: library, record: record).start(
            showConsole: true, offline: installers.needsNetwork ? false : nil, installers: installers,
            savedAdministrator: authorization)
        selection = record.id
    }

    func completeManualSetupStep(_ step: GuestSetupPlan.Step, for record: VMRecord, bootID: UUID? = nil) {
        do {
            try VMRuntime(library: library, record: record).completeManualSetupStep(step, bootID: bootID)
            reload()
        } catch {
            notice = error.localizedDescription
        }
    }

    func pausedSetupMedia(for record: VMRecord) throws -> VMInstallerSelection? {
        try VMRuntime(library: library, record: record).pausedSetupMedia()
    }

    func retrySavedSetup(_ record: VMRecord, replacing selected: VMInstallerSelection) throws {
        try VMRuntime(library: library, record: record).retrySavedSetup(replacing: selected)
        reload()
    }

    func saveBase(from source: VMRecord, name: String) async throws {
        try await publishBase(from: source) { try $0.save(source: source, name: name) }
    }

    func saveRevision(from source: VMRecord, replacing base: VMBaseRevision) async throws {
        try await publishBase(from: source) { try $0.saveRevision(source: source, replacing: base) }
    }

    func rename(_ record: VMRecord, to name: String) async throws {
        let runtime = VMRuntime(library: library, record: record)
        try await Task.detached { try runtime.rename(name) }.value
        selection = record.id
        reload()
    }

    func rename(_ base: VMBaseRevision, to name: String) async throws {
        let store = VMBaseStore(library: library)
        try await Task.detached { try store.rename(base, to: name) }.value
        selection = base.id
        reload()
    }

    func updateResources(_ record: VMRecord, cpuCount: Int, memoryGiB: Int) throws {
        try VMRuntime(library: library, record: record).updateResources(cpuCount: cpuCount, memoryGiB: memoryGiB)
        reload()
    }

    func updateSharedFolders(
        _ record: VMRecord, folders: [VMSharedFolder], replacing original: [VMSharedFolder]
    ) throws {
        try VMRuntime(library: library, record: record).updateSharedFolders(folders, replacing: original)
        reload()
    }

    private var credentialWarning: VMAdministratorKeychain.Warning {
        { [weak self] message in
            Task { @MainActor in self?.notice = message }
        }
    }

    private func publishBase(from source: VMRecord, save: @escaping @Sendable (VMBaseStore) throws -> VMBaseRevision)
        async throws
    {
        guard savingBases.insert(source.id).inserted else {
            throw AgentVMError("AgentVM is already saving a base from this VM.")
        }
        defer {
            savingBases.remove(source.id)
            reload()
        }
        let store = VMBaseStore(library: library, warn: credentialWarning)
        let revision = try await Task.detached(priority: .userInitiated) { try save(store) }.value
        selection = revision.id
    }

    func createClone(from base: VMBaseRevision, options: VMCloneOptions) async throws {
        try await createFromBase(base) { try await $0.createVM(from: base, options: options) }
    }

    func makePermanent(_ record: VMRecord) {
        defer { reload() }
        do {
            let trash = VMLibraryTrash(library: library)
            try trash.makePermanent(trash.candidate(for: .vm(record)))
            notice = "“\(record.name)” is now permanent."
        } catch {
            notice = error.localizedDescription
        }
    }

    func suggestedCloneName(for source: VMRecord) -> String {
        suggestedVMName("\(source.name) Copy", fallback: "VM Copy")
    }

    func suggestedUpgradeName(for source: VMRecord) -> String {
        suggestedVMName("\(source.name) Replacement", fallback: "VM Replacement")
    }

    private func suggestedVMName(_ label: String, fallback: String) -> String {
        let used = Set(records.map { library.canonicalName($0.name) })
        let stem = label.utf8.count <= 68 ? label : fallback
        var candidate = stem
        var number = 2
        while used.contains(library.canonicalName(candidate)) {
            candidate = "\(stem) \(number)"
            number += 1
        }
        return candidate
    }

    func createClone(from source: VMRecord, options: VMCloneOptions) async throws -> VMRecord {
        guard cloningVMs.insert(source.id).inserted else {
            throw AgentVMError("AgentVM is already cloning this VM.")
        }
        defer {
            cloningVMs.remove(source.id)
            reload()
        }
        let record = try await VMCloneStore(library: library, warn: credentialWarning)
            .createVM(from: source, options: options)
        selection = record.id
        return record
    }

    func prepareUpgrade(from source: VMRecord, to target: VMBaseRevision, options: VMCloneOptions) async throws {
        guard cloningVMs.insert(source.id).inserted else {
            throw AgentVMError("An operation is already preparing a VM from this one.")
        }
        defer {
            cloningVMs.remove(source.id)
            reload()
        }
        let store = VMCloneStore(library: library, warn: credentialWarning)
        let replacement = try await store.prepareUpgrade(from: source, to: target, options: options)
        selection = replacement.id
    }

    func transferCodex(_ role: GuestCodexMigration.Role, for replacement: VMRecord) async {
        let migration = VMCodexMigration(library: library, replacement: replacement)
        guard let record = migration.runner(for: role, records: records), starting.insert(record.id).inserted else {
            return
        }
        defer {
            starting.remove(record.id)
            reload()
        }
        do {
            let runtime = VMRuntime(library: library, record: record)
            guard try runtime.startRequirement() == .normal else {
                throw AgentVMError("Finish guest setup from the VM’s details before copying Codex data.")
            }
            let boot = try await runtime.start(showConsole: true)
            try migration.queue(role, on: runtime, boot: boot)
        } catch {
            notice = error.localizedDescription
        }
    }

    func skipCodexMigration(for replacement: VMRecord) {
        do {
            try VMCodexMigration(library: library, replacement: replacement).skip()
            reload()
        } catch {
            notice = error.localizedDescription
        }
    }

    @discardableResult
    func refresh(_ base: VMBaseRevision, networkOnStart: Bool) async throws -> VMRecord {
        let record = try await createFromBase(base) {
            try await $0.createRefresh(from: base, networkOnStart: networkOnStart)
        }
        await start(record)
        return record
    }

    @discardableResult
    private func createFromBase(_ base: VMBaseRevision, create: (VMCloneStore) async throws -> VMRecord)
        async throws -> VMRecord
    {
        guard cloningBases.insert(base.id).inserted else {
            throw AgentVMError("AgentVM is already creating a VM from this base.")
        }
        defer {
            cloningBases.remove(base.id)
            reload()
        }
        let record = try await create(VMCloneStore(library: library, warn: credentialWarning))
        selection = record.id
        return record
    }

    func test(_ base: VMBaseRevision, checkAgain: Bool = false) async {
        await performBaseTest(base.id) { store in
            if checkAgain {
                try await store.checkAgain(base.id) { _ in self.reloadBaseTests() }
            } else {
                try await store.run(base) { _ in self.reloadBaseTests() }
            }
        }
    }

    func discardTest(_ test: VMBaseTest) async {
        await performBaseTest(test.baseID) { store in
            try await store.discard(test.baseID, expectedRunID: test.vmID)
        }
    }

    private func performBaseTest(
        _ baseID: UUID, _ operation: (VMBaseTestStore) async throws -> Void
    ) async {
        guard activeTests.insert(baseID).inserted else { return }
        defer {
            activeTests.remove(baseID)
            reloadBaseTests()
        }
        do {
            try await operation(VMBaseTestStore(library: library))
        } catch {
            reloadBaseTests()
            if baseTests[baseID]?.message != error.localizedDescription { notice = error.localizedDescription }
        }
    }

    func request(_ request: VMRuntime.Request, forTestOf base: VMBaseRevision) {
        do {
            try VMBaseTestStore(library: library).request(request, for: base.id)
        } catch {
            notice = error.localizedDescription
        }
    }

    func openTestConsole(_ test: VMBaseTest) {
        do {
            try VMBaseTestStore(library: library).openConsole(for: test)
        } catch {
            notice = error.localizedDescription
        }
    }

    func setNetworkOnStart(_ connected: Bool, for record: VMRecord) {
        do {
            try VMRuntime(library: library, record: record).setNetworkOnStart(connected)
        } catch {
            notice = error.localizedDescription
        }
        reload()
    }

    func setGuestCommandsOnStart(_ enabled: Bool, for record: VMRecord) {
        do {
            try VMRuntime(library: library, record: record).setGuestCommandsOnStart(enabled)
        } catch {
            notice = error.localizedDescription
        }
        reload()
    }

    func setAutomaticGuestUpdates(_ enabled: Bool, for record: VMRecord) {
        do {
            try VMRuntime(library: library, record: record).setAutomaticGuestUpdates(enabled)
        } catch {
            notice = error.localizedDescription
        }
        reload()
    }

    func moveToTrash(_ item: VMLibraryTrash.Candidate) async {
        guard trashing.isDisjoint(with: item.ids) else { return }
        trashing.formUnion(item.ids)
        defer {
            trashing.subtract(item.ids)
            reload()
        }
        let trash = VMLibraryTrash(library: library)
        let report = await Task.detached { trash.moveAndForget(item) }.value
        pendingTrashCredentials.append(contentsOf: report.credentialRetries)
        let moved = "Moved \(item.displayName) to Finder Trash. The files use disk space until the Trash is emptied."
        let issues = report.credentialFailures
        var message = report.moveFailure ?? moved
        if !issues.isEmpty {
            message += " Could not forget saved credentials for \(issues.joined(separator: " "))"
        }
        notice = message
        administratorRevision += 1
    }

    func retryTrashCredentialCleanup(_ confirmed: [VMLibraryTrash.CredentialRetry]) async {
        let pending = trashCredentialRetries.filter { confirmed.contains($0) }
        guard !retryingTrashCredentials, !pending.isEmpty else { return }
        retryingTrashCredentials = true
        defer { retryingTrashCredentials = false }
        pendingTrashCredentials.removeAll { pending.contains($0) }
        let trash = VMLibraryTrash(library: library)
        let result = await Task.detached {
            var remaining: [VMLibraryTrash.CredentialRetry] = []
            var issues: [String] = []
            for retry in pending {
                do {
                    try trash.retryCredentialCleanup(retry)
                } catch {
                    if !(error is VMLibraryTrash.CredentialRetryFailure) { remaining.append(retry) }
                    issues.append("“\(retry.subject.name)” — \(error.localizedDescription)")
                }
            }
            return (remaining, issues)
        }.value
        pendingTrashCredentials.append(contentsOf: result.0)
        notice =
            result.1.isEmpty
            ? "Removed the saved credentials from the Mac Keychain."
            : "Could not forget saved credentials for \(result.1.joined(separator: " "))"
        administratorRevision += 1
    }

    func request(_ request: VMRuntime.Request, for record: VMRecord, bootID: UUID? = nil) {
        let runtime = VMRuntime(library: library, record: record)
        do {
            guard let current = runtime.status() else { throw AgentVMError("The VM is no longer running.") }
            guard bootID == nil || current.id == bootID else {
                throw AgentVMError("The VM restarted. Check the current boot and try again.")
            }
            try runtime.request(request, boot: current)
            if request == .stop {
                notice = "Shutdown requested."
            }
        } catch {
            notice = error.localizedDescription
        }
    }

    func stopWaiting(_ record: VMRecord, id: VMAttention.ID) {
        do {
            try VMRuntime(library: library, record: record).stopWaiting(id)
            notice = "Stopped waiting. macOS may still shut down."
        } catch {
            notice = error.localizedDescription
        }
    }

    func forceStop(_ record: VMRecord, bootID: UUID) {
        let runtime = VMRuntime(library: library, record: record)
        do {
            guard let boot = runtime.status(), boot.id == bootID, boot.shutdown == .forceAvailable else {
                throw AgentVMError("The VM is no longer waiting to shut down.")
            }
            try runtime.request(.forceStop, boot: boot)
            notice = "Force stop requested."
        } catch {
            notice = error.localizedDescription
        }
    }
}
