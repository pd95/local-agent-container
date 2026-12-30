import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VMInlineProgress: View {
    let message: String

    init(_ message: String) { self.message = message }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ProgressView().controlSize(.small).padding(.top, 1)
            Text(message).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ManagerView: View {
    private struct ForceStopTarget {
        let record: VMRecord
        let bootID: UUID
    }

    private struct VMActionState {
        let boot: VMBoot?
        let starting: Bool
        let saving: Bool
        let clean: Bool
        let canSaveBase: Bool
        let automatic: Bool
        let requirement: VMStartRequirement
        let setupActive: Bool

        var needsAutomaticSetup: Bool { automatic && requirement != .normal }
        var canSave: Bool { boot == nil && clean && !starting && !saving && !setupActive }
        var showsMoreActions: Bool { !setupActive && (!needsAutomaticSetup || boot == nil) }
    }

    private enum ManagerSheet: Identifiable {
        case diskUsage
        case installerLibrary
        case installSoftware(VMRecord, VMBoot?)
        case create(VMCreationAttempt?)
        case saveBase(VMRecord)
        case clone(VMBaseRevision)
        case cloneVM(VMRecord)
        case upgrade(VMRecord)
        case refresh(VMBaseRevision)
        case firstStartup(VMRecord)
        case renameVM(VMRecord)
        case renameBase(VMBaseRevision)
        case additionalFiles(VMRecord)
        case retrySetup(VMRecord, VMInstallerSelection)
        case setupDetails(VMRecord)

        var id: String {
            switch self {
            case .diskUsage: "disk-usage"
            case .installerLibrary: "installer-library"
            case .installSoftware(let record, _): "install-software-\(record.id.uuidString)"
            case .create(let attempt): "create-\(attempt?.id.uuidString ?? "new")"
            case .saveBase(let record): "save-\(record.id.uuidString)"
            case .clone(let base): "clone-\(base.id.uuidString)"
            case .cloneVM(let record): "clone-vm-\(record.id.uuidString)"
            case .upgrade(let record): "upgrade-\(record.id.uuidString)"
            case .refresh(let base): "refresh-\(base.id.uuidString)"
            case .firstStartup(let record): "first-startup-\(record.id.uuidString)"
            case .renameVM(let record): "rename-vm-\(record.id.uuidString)"
            case .renameBase(let base): "rename-base-\(base.id.uuidString)"
            case .additionalFiles(let record): "additional-files-\(record.id.uuidString)"
            case .retrySetup(let record, _): "retry-setup-\(record.id.uuidString)"
            case .setupDetails(let record): "setup-details-\(record.id.uuidString)"
            }
        }
    }

    @State private var model: ManagerModel
    @State private var sheet: ManagerSheet?
    @State private var discardedAttempt: VMCreationAttempt?
    @State private var baseToTest: VMBaseRevision?
    @State private var revisionToSave: VMRecord?
    @State private var testToDiscard: VMBaseTest?
    @State private var choosingLibrary = false
    @State private var libraryToConfirm: VMLibrary.Selection?
    @State private var itemToTrash: VMLibraryTrash.Candidate?
    @State private var credentialsToRetry: [VMLibraryTrash.CredentialRetry] = []
    @State private var forceStopTarget: ForceStopTarget?
    @State private var guestUpdateTarget: (record: VMRecord, boot: VMBoot)?
    @State private var shareDrafts: [UUID: VMSharedFoldersOverview.Draft] = [:]
    @State private var expandedSetupPlans: [UUID: UUID] = [:]
    @State private var codexExportToConfirm: VMRecord?
    @State private var temporaryInfo: UUID?
    private let onLibraryChange: ((VMLibrary.Selection, URL) throws -> Void)?

    init(library: VMLibrary, onLibraryChange: ((VMLibrary.Selection, URL) throws -> Void)? = nil) {
        self.init(model: ManagerModel(library: library), onLibraryChange: onLibraryChange)
    }

    init(model: ManagerModel, onLibraryChange: ((VMLibrary.Selection, URL) throws -> Void)? = nil) {
        _model = State(initialValue: model)
        self.onLibraryChange = onLibraryChange
    }

    var body: some View {
        trashDialogs(libraryContent)
            .task(id: model.library.root) {
                if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                    VMAttentionNotifications.shared.register(in: model.library)
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(10))
                        if !Task.isCancelled { await VMAttentionNotifications.shared.removeStaleAlerts() }
                    }
                }
            }
    }

    private var libraryContent: some View {
        @Bindable var model = model
        return NavigationSplitView {
            List(selection: $model.selection) {
                if !model.bases.isEmpty {
                    Section("Bases") {
                        ForEach(model.currentBases) { base in
                            Label(base.name, systemImage: "externaldrive")
                                .tag(base.id)
                                .contextMenu { baseContextActions(base) }
                        }
                    }
                }
                Section("Virtual Machines") {
                    ForEach(model.records) { record in
                        let requests = model.boots[record.id]?.attention(for: record.id) ?? []
                        HStack {
                            Label(record.name, systemImage: "macwindow")
                                .lineLimit(2)
                                .truncationMode(.head)
                                .fixedSize(horizontal: false, vertical: true)
                                .help(record.name)
                                .accessibilityLabel(record.name)
                            if !requests.isEmpty {
                                Spacer()
                                Image(systemName: "bell.badge.fill")
                                    .foregroundStyle(.tint)
                                    .help(requests.map(\.message).joined(separator: "\n"))
                                    .accessibilityLabel("Needs attention")
                            }
                        }
                        .tag(record.id)
                        .contextMenu { vmContextActions(record) }
                    }
                    ForEach(model.attempts) { attempt in
                        Label(attemptName(attempt), systemImage: "arrow.down.circle")
                            .tag(attempt.id)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 185, ideal: 244, max: 360)
            .toolbar(removing: .sidebarToggle)
            .safeAreaInset(edge: .bottom) {
                libraryFooter
            }
        } detail: {
            if let record = model.records.first(where: { $0.id == model.selection }) {
                detail { vmDetail(record) }
            } else if let attempt = model.attempts.first(where: { $0.id == model.selection }) {
                detail { attemptDetail(attempt) }
            } else if let base = model.bases.first(where: { $0.id == model.selection }) {
                detail { baseDetail(base) }
            } else if model.records.isEmpty, model.attempts.isEmpty, model.bases.isEmpty {
                ContentUnavailableView {
                    Label("No Virtual Machines", systemImage: "macwindow")
                } description: {
                    Text("Use a local macOS restore image to create your first VM.")
                } actions: {
                    Button("Create VM…") { sheet = .create(nil) }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView("Select a Virtual Machine", systemImage: "macwindow")
            }
        }
        .background {
            ManagerToolbar(canCreateVM: model.activeAttempt == nil) { sheet = .create(nil) }
                .frame(width: 0, height: 0)
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .installerLibrary:
                VMInstallerLibrarySheet(library: model.library)
            case .installSoftware(let record, let boot):
                VMInstallerLibrarySheet(library: model.library, target: (record, boot))
            case .diskUsage:
                VMLibraryDiskUsageSheet(
                    library: model.library,
                    vmDisks: model.vmCatalogReadable ? Set(model.records.map { .vm($0.id) }) : nil,
                    baseDisks: model.baseCatalogReadable ? Set(model.bases.map { .baseRevision($0.id) }) : nil
                )
                .id(model.library.root)
            case .create(let attempt):
                CreateVMSheet(library: model.library, options: attempt?.options ?? VMCreation()) {
                    options, password, rememberAdministrator in
                    try model.library.checkNameAvailability(options.name)
                    Task {
                        await model.create(
                            options, replacing: attempt, password: password,
                            rememberAdministrator: rememberAdministrator)
                    }
                }
            case .saveBase(let vm):
                SaveVMBaseSheet(source: vm) { try await model.saveBase(from: vm, name: $0) }
            case .clone(let base):
                CloneVMSheet(base: base, library: model.library) {
                    try await model.createClone(from: base, options: $0)
                }
            case .cloneVM(let source):
                CloneVMSheet(vm: source, library: model.library, name: model.suggestedCloneName(for: source)) {
                    options, start in
                    let copy = try await model.createClone(from: source, options: options)
                    if start { Task { await model.start(copy) } }
                }
            case .upgrade(let source):
                if let upgrade = VMBaseUpgrade(source: source, revisions: model.bases) {
                    let runtime = VMRuntime(library: model.library, record: source)
                    UpgradeBaseSheet(
                        source: source, library: model.library, upgrade: upgrade,
                        name: model.suggestedUpgradeName(for: source),
                        sourceSupportsGuest: (runtime.guestVersion?.major ?? 0) >= 15
                    ) {
                        target, options in
                        try await model.prepareUpgrade(from: source, to: target, options: options)
                    }
                }
            case .refresh(let base):
                RefreshBaseSheet(base: base) { try await model.refresh(base, networkOnStart: $0) }
            case .firstStartup(let record):
                GuestPasswordSheet(
                    name: record.name, account: record.guestAccount?.username ?? "",
                    automaticSetup: record.guestAccount?.installGuestAutomatically == true
                ) { password, rememberAdministrator in
                    Task {
                        await model.start(
                            record, password: password,
                            rememberAdministrator: rememberAdministrator)
                    }
                }
            case .renameVM(let record):
                RenameSheet(title: "Rename VM", name: record.name) {
                    try VMCreation.validatedName($0, requiresName: true)
                } rename: {
                    try await model.rename(record, to: $0)
                }
            case .renameBase(let base):
                RenameSheet(
                    title: "Rename Base", name: base.name, message: "Applies to all revisions of this base.",
                    validate: VMBaseStore.validatedName
                ) { try await model.rename(base, to: $0) }
            case .additionalFiles(let record):
                VMAdditionalFilesSheet(name: record.name) { files in
                    try await model.startWithAdditionalFiles(record, installers: files)
                }
            case .retrySetup(let record, let replacement):
                VMAdditionalFilesSheet(name: record.name, replacement: replacement) { files in
                    try model.retrySavedSetup(record, replacing: files)
                }
            case .setupDetails(let record):
                if let plan = model.setupPlans[record.id] {
                    VMSetupDetailsSheet(library: model.library, record: record, plan: plan)
                }
            }
        }
        .confirmationDialog(
            "Discard this restore attempt?",
            isPresented: Binding(
                get: { discardedAttempt != nil },
                set: { if !$0 { discardedAttempt = nil } }
            ),
            presenting: discardedAttempt
        ) { attempt in
            Button("Discard Attempt", role: .destructive) { model.discard(attempt) }
        }
        .confirmationDialog(
            "Test this base?",
            isPresented: Binding(get: { baseToTest != nil }, set: { if !$0 { baseToTest = nil } }),
            presenting: baseToTest
        ) { base in
            Button("Run Test") { Task { await model.test(base) } }
        } message: { _ in
            Text("AgentVM checks the guest connection in a temporary VM with networking disconnected.")
        }
        .confirmationDialog(
            "Save as New Revision?",
            isPresented: Binding(get: { revisionToSave != nil }, set: { if !$0 { revisionToSave = nil } }),
            titleVisibility: .visible, presenting: revisionToSave
        ) { record in
            if let base = refreshPredecessor(for: record) {
                Button("Save Revision") { Task { await saveRevision(from: record, replacing: base) } }
            }
        } message: { record in
            if let base = refreshPredecessor(for: record) {
                Text(
                    """
                    Save Revision \(base.number + 1) of “\(base.name)”. Future clones will use it. \
                    Existing VMs keep the revision they were cloned from.
                    """)
            }
        }
        .confirmationDialog(
            "Discard this temporary test VM?",
            isPresented: Binding(get: { testToDiscard != nil }, set: { if !$0 { testToDiscard = nil } }),
            presenting: testToDiscard
        ) { test in
            Button("Discard Test VM", role: .destructive) { Task { await model.discardTest(test) } }
        } message: { _ in
            Text("Changes made during this test will be deleted.")
        }
        .confirmationDialog(
            "Copy Codex data and saved sign-in?",
            isPresented: Binding(get: { codexExportToConfirm != nil }, set: { if !$0 { codexExportToConfirm = nil } }),
            titleVisibility: .visible, presenting: codexExportToConfirm
        ) { record in
            Button("Copy Codex Data") { Task { await model.transferCodex(.export, for: record) } }
        } message: { _ in
            Text(
                """
                The original Codex folder, including any file-based sign-in, will be copied for the replacement VM. \
                Keychain sign-in stays with its VM.
                """)
        }
        .confirmationDialog(
            libraryToConfirm?.kind == .existing ? "Open this AgentVM library?" : "Create an AgentVM library?",
            isPresented: Binding(get: { libraryToConfirm != nil }, set: { if !$0 { libraryToConfirm = nil } }),
            titleVisibility: .visible, presenting: libraryToConfirm
        ) { selection in
            Button(selection.kind == .existing ? "Open Library" : "Create Library") { changeLibrary(to: selection) }
        } message: { selection in
            if selection.kind == .existing {
                Text(selection.root.path)
            } else if selection.kind == .installersOnly {
                Text("AgentVM will add the VM catalog and keep the installers in \(selection.root.path).")
            } else {
                Text("AgentVM will create a new library in \(selection.root.path).")
            }
        }
        .confirmationDialog(
            "Update Guest on “\(guestUpdateTarget?.record.name ?? "")”?",
            isPresented: Binding(get: { guestUpdateTarget != nil }, set: { if !$0 { guestUpdateTarget = nil } }),
            titleVisibility: .visible, presenting: guestUpdateTarget
        ) { target in
            Button("Update Guest") {
                Task {
                    do {
                        try await VMRuntime(library: model.library, record: target.record)
                            .approveGuestUpdate(target.boot)
                    } catch {
                        model.notice = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            if target.boot.guestCommandReadiness != nil, target.boot.guestCommandReadiness != .revoked {
                Text(
                    """
                    Finish active work before updating. Guest Commands will end when replacement starts. \
                    To use commands again, shut down and start with Guest Commands enabled.
                    """)
            } else {
                Text("AgentVM will replace Guest and reconnect.")
            }
        }
        .alert(
            "Force Stop “\(forceStopTarget?.record.name ?? "")”?",
            isPresented: Binding(get: { forceStopTarget != nil }, set: { if !$0 { forceStopTarget = nil } }),
            presenting: forceStopTarget
        ) { target in
            Button("Cancel", role: .cancel) {}
            Button("Force Stop", role: .destructive) { model.forceStop(target.record, bootID: target.bootID) }
        } message: { _ in
            Text("This immediately powers off the VM. Unsaved changes in macOS may be lost.")
        }
        .safeAreaInset(edge: .bottom) {
            let retries = model.trashCredentialRetries
            let reminder = retries.isEmpty ? nil : "Some saved credentials still need to be removed from Keychain."
            if let notice = model.notice ?? reminder {
                HStack {
                    Text(notice).font(.callout)
                    Spacer(minLength: 12)
                    if !retries.isEmpty {
                        Button("Retry Keychain Cleanup") { credentialsToRetry = retries }
                            .disabled(model.retryingTrashCredentials)
                    }
                    if model.notice != nil {
                        Button("Dismiss", systemImage: "xmark") { model.notice = nil }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                }
                .padding(12)
                .background(.regularMaterial)
            }
        }
        .task { await model.observeLibrary() }
    }

    private func trashDialogs(_ content: some View) -> some View {
        content
            .confirmationDialog(
                "Delete \(itemToTrash?.displayName ?? "")?",
                isPresented: Binding(get: { itemToTrash != nil }, set: { if !$0 { itemToTrash = nil } }),
                titleVisibility: .visible, presenting: itemToTrash
            ) { item in
                Button("Move to Trash", role: .destructive) { Task { await model.moveToTrash(item) } }
            } message: { item in
                let files =
                    item.revisionCount > 1
                    ? "All \(item.revisionCount) revisions move to Finder Trash."
                    : "You can recover the files from Finder Trash until it’s emptied."
                let credentials =
                    VMAdministratorKeychain.accessGroup == nil
                    ? "This build can’t remove saved credentials from the Mac Keychain."
                    : "AgentVM forgets saved administrator credentials. Save them again if you restore the files."
                Text("\(files) \(credentials)")
            }
            .confirmationDialog(
                "Forget Saved Credentials?",
                isPresented: Binding(
                    get: { !credentialsToRetry.isEmpty }, set: { if !$0 { credentialsToRetry = [] } }),
                titleVisibility: .visible, presenting: credentialsToRetry
            ) { targets in
                Button("Forget Credentials", role: .destructive) {
                    Task { await model.retryTrashCredentialCleanup(targets) }
                }
            } message: { targets in
                let names = targets.map(\.subject.name).joined(separator: ", ")
                Text(
                    "This removes whatever is currently saved for \(names) from the Mac Keychain. "
                        + "The files must still be in Finder Trash."
                )
            }
    }

    private var libraryFooter: some View {
        HStack(spacing: 8) {
            Button(action: openLibraryInFinder) {
                Label(model.library.root.path, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.borderless)
            .help("Show in Finder: \(model.library.root.path)")
            .accessibilityLabel("Show Library in Finder")
            .accessibilityValue(model.library.root.path)
            Spacer(minLength: 0)
            Menu("Library Options", systemImage: "ellipsis.circle") {
                Button("Show in Finder", action: openLibraryInFinder)
                Button("Installer Library…") { sheet = .installerLibrary }
                Button("Enable VM Notifications…") {
                    Task {
                        do {
                            model.notice = try await VMAttentionNotifications.shared.enable()
                        } catch {
                            model.notice = error.localizedDescription
                        }
                    }
                }
                .help("Receive alerts when a VM needs attention in the background.")
                Button("Disk Usage…") { sheet = .diskUsage }
                if onLibraryChange != nil {
                    Button("Choose Library…") { choosingLibrary = true }
                        .disabled(model.hasOwnedOperations)
                }
            }
            .labelStyle(.iconOnly)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .fileDropTarget(enabled: onLibraryChange != nil && !choosingLibrary && !model.hasOwnedOperations) {
                libraryPicked($0, confirmExisting: true)
            }
            .help(onLibraryChange == nil ? "Library options" : "Library options. Drop an AgentVM library folder here.")
        }
        .padding(12)
        .fileImporter(isPresented: $choosingLibrary, allowedContentTypes: [.folder]) { libraryPicked($0) }
        .fileDialogDefaultDirectory(model.library.libraryPickerDirectory)
        .fileDialogMessage("Current library: \(model.library.root.path)")
        .fileDialogConfirmationLabel("Choose Library")
    }

    private func libraryPicked(_ result: Result<URL, any Error>, confirmExisting: Bool = false) {
        do {
            let url = try result.get()
            guard url.standardizedFileURL.path != model.library.root.path else { return }
            guard !model.hasOwnedOperations else {
                throw AgentVMError("Wait for the current operation to finish before changing libraries.")
            }
            let selection = try VMLibrary.inspectSelection(url)
            if selection.kind == .existing, !confirmExisting {
                changeLibrary(to: selection)
            } else {
                libraryToConfirm = selection
            }
        } catch CocoaError.userCancelled {
            return
        } catch {
            model.notice = error.localizedDescription
        }
    }

    private func changeLibrary(to selection: VMLibrary.Selection) {
        do {
            guard !model.hasOwnedOperations else {
                throw AgentVMError("Wait for the current operation to finish before changing libraries.")
            }
            try onLibraryChange?(selection, model.library.root)
        } catch {
            model.notice = error.localizedDescription
        }
    }

    private func openLibraryInFinder() {
        do {
            try model.library.prepareForFinder()
            guard NSWorkspace.shared.open(model.library.root) else {
                throw AgentVMError("Finder could not open the AgentVM library.")
            }
        } catch {
            model.notice = error.localizedDescription
        }
    }

    private func detail(@ViewBuilder content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16, content: content)
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func vmDetail(_ record: VMRecord) -> some View {
        let state = vmActionState(for: record)
        let boot = state.boot
        let pendingRefresh = model.isRefreshPending(record)
        let refreshBase = refreshPredecessor(for: record)
        let editable = record.isCloneSource && canEditSettings(record, state: state)
        let canEditHardware = editable && shareDrafts[record.id] == nil
        let plan = model.setupPlans[record.id]
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(record.name).font(.title2.bold()).lineLimit(1).truncationMode(.middle).help(record.name)
                if !state.setupActive {
                    Text(state.starting ? "Starting…" : (boot == nil ? "Stopped" : "Running"))
                        .foregroundStyle(.secondary)
                }
                if record.temporaryClone == true {
                    Spacer()
                    Text("Temporary").font(.headline).foregroundStyle(.orange)
                    Button {
                        temporaryInfo = record.id
                    } label: {
                        Image(systemName: "info.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Temporary VM details")
                    .help("Temporary VM details")
                    .popover(
                        isPresented: Binding(
                            get: { temporaryInfo == record.id }, set: { temporaryInfo = $0 ? record.id : nil })
                    ) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(record.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                            Text("Temporary VM").foregroundStyle(.secondary)
                            Text(record.temporaryDisposalNotice)
                            Text(
                                VMAdministratorKeychain.accessGroup == nil
                                    ? "This build cannot remove saved credentials."
                                    : "AgentVM forgets this clone’s saved administrator credentials after removal.")
                            Text("Restart, Force Stop and unconfirmed shutdowns keep the VM.")
                            Text("Choose Make Permanent before shutdown to keep this VM.")
                        }
                        .padding()
                        .frame(width: 340)
                    }
                }
            }
            if let boot {
                ForEach(boot.attention(for: record.id)) { request in
                    HStack {
                        Label(request.message, systemImage: "bell.badge")
                        Spacer()
                        if request.id.workflow == boot.xcodeFirstLaunch, boot.liveGuestBuild()?.supportsQueue == true {
                            Button("Check First Launch") {
                                Task { await model.checkFirstLaunch(record, boot: boot, job: request.id.workflow) }
                            }
                            .help("Verify the installed Xcode in Guest without opening it or running setup.")
                        }
                        Button(request.action) { model.openAttention(request.id, for: record) }
                        if request.id.reason == .shutdown {
                            Button("Stop Waiting") { model.stopWaiting(record, id: request.id) }
                                .help("macOS may still shut down.")
                        }
                    }
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text("Base").foregroundStyle(.secondary)
                    if let id = record.baseRevisionID {
                        if let base = model.bases.first(where: { $0.id == id }) {
                            let title = "\(base.name) · \(base.revisionTitle)"
                            Button {
                                model.selection = base.id
                            } label: {
                                HStack(spacing: 4) {
                                    Text(base.name).lineLimit(1)
                                    Text("· \(base.revisionTitle)").fixedSize()
                                }
                            }
                            .buttonStyle(.link)
                            .accessibilityLabel(title)
                            .help(title)
                        } else {
                            Text("Base revision unavailable")
                                .lineLimit(1)
                                .help("Base revision unavailable")
                        }
                    } else {
                        Text("None").foregroundStyle(.secondary)
                    }
                }
                if pendingRefresh, let refreshBase {
                    GridRow {
                        Text("Refreshing").foregroundStyle(.secondary)
                        Button("\(refreshBase.name) · \(refreshBase.revisionTitle)") {
                            model.selection = refreshBase.id
                        }.buttonStyle(.link)
                    }
                }
                let system = VMRuntime(library: model.library, record: record).observedGuestSystem(boot: boot)
                metadata("Last Observed macOS", system?.summary ?? "Unverified")
                metadata("Restore Image", "\(record.release) (\(record.build))")
                GridRow {
                    Text("Resources").foregroundStyle(.secondary)
                    VMResourceValues(record: record, editable: canEditHardware) { record, cpu, memory in
                        try model.updateResources(record, cpuCount: cpu, memoryGiB: memory)
                    }
                    .id(record.id)
                }
                metadata("Guest Disk Capacity", "\(record.diskGiB) GiB")
                diskUsage(.vm(record.id), bootID: boot?.id)
                if let boot {
                    if state.setupActive, boot.privateSetupLeaseUntil != nil {
                        metadata("Network", "Private during setup")
                    } else {
                        metadata("Network", boot.networkConnected ? "Connected" : "Disconnected")
                    }
                    GridRow {
                        Text("AgentVM-Guest").foregroundStyle(.secondary)
                        Text(guestStatusLabel(for: boot, refreshing: pendingRefresh))
                            .help(boot.liveGuestBuild()?.installed.details ?? "Build information unavailable")
                    }
                    if let reading = boot.liveComputerName() {
                        let target = GuestComputerName(vm: record.id, name: record.name)
                        let showRequested = target.isValid && !reading.matches(target)
                        nameComparison(
                            "Guest Computer Name", current: reading.computer,
                            requested: showRequested ? target.computer : nil)
                        nameComparison(
                            "Bonjour Hostname", current: reading.local.map { $0 + ".local" },
                            requested: showRequested ? target.local + ".local" : nil)
                        if let guidance = reading.guidance(for: target) {
                            HStack {
                                Text(guidance).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                Button("Open Console") { model.request(.console, for: record, bootID: boot.id) }
                                    .help("Choose Apply Names in AgentVM-Guest.")
                            }
                        }
                    }
                    if let settings = boot.liveSessionSettings() {
                        metadata("Automatic Login", settings.automaticLogin.text)
                        metadata("Lock Screen Password", settings.idleLockPassword.text)
                        metadata("Screen Saver Starts", settings.screenSaverText)
                        metadata("Display Turns Off", settings.displayOffText)
                    } else if boot.unattendedUse == .configured {
                        metadata("Unattended Use", "Unverified · Check AgentVM-Guest")
                    }
                    if let offered = boot.liveGuestBuild()?.offered {
                        GridRow {
                            Text("Guest in AgentVM Setup").foregroundStyle(.secondary)
                            Text(offered.label).help(offered.details)
                        }
                    }
                    if boot.canUpdateGuest {
                        Button("Update Guest…") { guestUpdateTarget = (record, boot) }
                    }
                    if boot.liveGuestBuild()?.supportsInstallers == true, boot.guestUpdateControl != nil {
                        Button("Install Software…") { sheet = .installSoftware(record, boot) }
                            .disabled(
                                boot.guestUpdate?.pending == true
                                    || (boot.installer?.busy == true && boot.liveGuestBuild()?.supportsQueue != true))
                    }
                    if let progress = boot.installer, progress.phase != .attention, progress.needsFirstLaunch != true {
                        metadata("Installation", progress.title)
                    }
                    if record.supportsAgentVMGuest, !state.setupActive, let guidance = boot.guestGuidance {
                        Text(guidance).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if record.isCloneSource && record.supportsAgentVMGuest {
                        metadata("Guest Commands", boot.guestCommandReadiness?.title ?? "Disabled")
                        if boot.guestCommandReadiness == .revoked {
                            Text(VMGuestCommandReadiness.recovery)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        let mcp = boot.liveXcodeMCP()
                        if let mcp {
                            GridRow {
                                Text("Selected Xcode").foregroundStyle(.secondary)
                                Text(mcp.managerInstallation)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(mcp.installation)
                                    .accessibilityLabel(mcp.installation)
                            }
                        }
                        VMGuestXcodeMCPRow(
                            runtime: VMRuntime(library: model.library, record: record), boot: boot,
                            status: mcp
                        )
                        .id(boot.id)
                    }
                } else {
                    GridRow {
                        Text("Network on Startup").foregroundStyle(.secondary)
                        VMStartupNetworkPicker(
                            isConnected: Binding(
                                get: { record.connectsNetworkOnStart },
                                set: { model.setNetworkOnStart($0, for: record) })
                        )
                        .labelsHidden()
                        .disabled(
                            state.starting || state.setupActive || state.saving || model.trashing.contains(record.id))
                    }
                    if record.isCloneSource && record.supportsAgentVMGuest {
                        GridRow {
                            Text("Guest Updates on Startup").foregroundStyle(.secondary)
                            Toggle(
                                "Update Guest automatically",
                                isOn: Binding(
                                    get: { record.automaticGuestUpdates != false },
                                    set: { model.setAutomaticGuestUpdates($0, for: record) })
                            )
                            .disabled(
                                state.starting || state.setupActive || state.saving
                                    || model.trashing.contains(record.id)
                            )
                        }
                        GridRow {
                            Text("Guest Commands on Startup").foregroundStyle(.secondary)
                            Toggle(
                                "Allow commands from this Mac",
                                isOn: Binding(
                                    get: { record.allowsGuestCommandsOnStart },
                                    set: { model.setGuestCommandsOnStart($0, for: record) })
                            )
                            .help("Run commands as the signed-in guest user. Applies the next time this VM starts.")
                            .disabled(
                                state.starting || state.setupActive || state.saving
                                    || model.trashing.contains(record.id)
                            )
                        }
                    }
                }
            }
            if record.temporaryTest != true { administrator(for: .init(vm: record), boot: boot) }
            if state.setupActive {
                VMInlineProgress(model.guestSetupProgress[record.id]?.rawValue ?? "Starting private guest setup…")
            } else {
                if state.needsAutomaticSetup {
                    guestSetupStatus(for: record, requirement: state.requirement)
                }
                HStack {
                    vmPrimaryActions(record, state: state)
                    if state.showsMoreActions {
                        moreActionsMenu { vmMoreActions(record, state: state) }
                    }
                }
                if record.temporaryClone == true {
                    HStack {
                        Text(temporaryCloneStatus(record, state: state)).foregroundStyle(.secondary)
                        makePermanentButton(record, state: state)
                    }
                }
                if !state.needsAutomaticSetup {
                    if let boot {
                        if let hint = boot.shutdownHint, boot.shutdown == nil || boot.shutdown == .forcing {
                            Label(hint, systemImage: "power")
                                .foregroundStyle(.secondary)
                        }
                        if let hint = boot.clockHint() { Text(hint).foregroundStyle(.secondary) }
                        if let warning = boot.startupWarning { Text(warning).foregroundStyle(.secondary) }
                        if state.automatic {
                            Text("Guest setup complete. Temporary SSH is off.")
                                .foregroundStyle(.secondary)
                        } else if record.setupPlan == nil, boot.guestSetupCompleted != true, !pendingRefresh,
                            !boot.guestIsConnected(),
                            !boot.waitingForFirstGuest(at: ProcessInfo.processInfo.systemUptime)
                        {
                            Text(
                                """
                                After signing in to macOS, open AgentVM-Guest from \
                                My Shared Files → AgentVM Setup in Finder.
                                """
                            )
                            .foregroundStyle(.secondary)
                        }
                    } else if let failure = model.startupFailures[record.id] {
                        Text(failure).foregroundStyle(.secondary)
                    }
                }
            }
            upgradeVMRelationships(for: record)
            if record.supportsAgentVMGuest {
                let runtime = VMRuntime(library: model.library, record: record)
                if !state.setupActive {
                    VMSoftwareInventoryView(
                        inventory: GuestSoftwareInventory.read(from: runtime.directory),
                        target: boot.map { (runtime, $0) })
                }
                VMInstallationQueueView(runtime: runtime, boot: boot)
                    .disabled(state.setupActive || state.starting)
                if state.setupActive {
                    Text("Installation starts after Guest connects.").foregroundStyle(.secondary)
                }
                if boot == nil, record.temporaryClone != true, record.allowsInstallerMedia,
                    state.requirement == .normal, !state.needsAutomaticSetup
                {
                    Button("Install Software…") { sheet = .installSoftware(record, nil) }
                        .disabled(!canEditSettings(record, state: state) || !runtime.canUseInstallationQueue())
                }
            }
            if let migration = model.codexMigrations[record.id] {
                codexMigrationDetail(for: record, phase: migration)
            }
            if record.setupPlan != nil, plan?.isComplete != true {
                setupPlanDetail(for: record, plan: plan, state: state, canRetry: editable)
            }
            if record.isCloneSource {
                VMSharedFoldersOverview(
                    record: record, library: model.library, editable: editable, boot: boot,
                    draft: Binding(get: { shareDrafts[record.id] }, set: { shareDrafts[record.id] = $0 }),
                    apply: { draft in
                        try model.updateSharedFolders(
                            record, folders: draft.folders, replacing: draft.original,
                            rememberAccess: draft.lastAdded?.readOnly)
                    },
                    reload: model.reload
                )
                .id(record.id)
            }
            if let plan, plan.isComplete {
                setupPlanDetail(for: record, plan: plan, state: state, canRetry: editable)
            }
            if boot?.additionalInstallerFiles == true,
                model.setupPlans[record.id]?[.additionalFiles]?.status != .pending
            {
                LabeledContent("Additional Files", value: "My Shared Files → AgentVM Installers → Additional Files")
            }
            if pendingRefresh {
                VStack(alignment: .leading, spacing: 8) {
                    let ready = model.readyRefreshVMs.contains(record.id)
                    Text(ready ? "Ready to Save" : "Refresh in progress").font(.headline)
                    Text(refreshInstructions(for: refreshBase, record: record, boot: boot))
                        .foregroundStyle(.secondary)
                    HStack { refreshSaveActions(record, state: state) }
                }
            }
            if state.saving {
                VMInlineProgress("Saving base…")
            } else if boot == nil, state.canSaveBase, !state.clean, !state.starting,
                !state.setupActive, !state.needsAutomaticSetup
            {
                Text("Start this VM and shut it down normally before saving it as a base.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func codexMigrationDetail(for record: VMRecord, phase: VMCodexMigration.Phase) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Codex Migration").font(.headline)
            switch phase {
            case .pending(let role, let outcome):
                let original = model.records.first { $0.id == record.upgradeSourceVMID }
                let runner = role == .import ? record : original
                if let outcome { Text(outcome.message).foregroundStyle(.secondary) }
                if let runner {
                    let explanation =
                        role == .export
                        ? "Open AgentVM-Guest in the original VM and quit Codex before copying."
                        : "Use the same macOS account. Import replaces the replacement’s Codex data and file sign-in."
                    Text(explanation).foregroundStyle(.secondary)
                    HStack {
                        let running = model.boots[runner.id] != nil
                        let title =
                            role == .export
                            ? (running ? "Copy from Original" : "Start Original and Copy")
                            : (running ? "Import Codex Data" : "Start Replacement and Import")
                        Button(title) {
                            if role == .export {
                                codexExportToConfirm = record
                            } else {
                                Task { await model.transferCodex(.import, for: record) }
                            }
                        }
                        .disabled(model.starting.contains(runner.id))
                        Button("Continue Without Migration") { model.skipCodexMigration(for: record) }
                    }
                } else {
                    Text("The original VM is unavailable.").foregroundStyle(.secondary)
                    Button("Continue Without Migration") { model.skipCodexMigration(for: record) }
                }
            case .running(let role):
                let name = role == .export ? "original VM" : "replacement VM"
                VMInlineProgress(role == .export ? "Copying Codex data…" : "Importing Codex data…")
                Text("Sign in and open the current AgentVM-Guest in the \(name). Keep Codex closed while copying.")
                    .foregroundStyle(.secondary)
            case .waitingForGuest(let role):
                let name = role == .export ? "original VM" : "replacement VM"
                Text("Waiting for the Codex transfer")
                Text("Open the current AgentVM-Guest in the \(name) to resume this transfer. Keep Codex closed.")
                    .foregroundStyle(.secondary)
            case .complete:
                Label("Codex data copied", systemImage: "checkmark.circle.fill")
                Text("Restart this VM, then resume a conversation from its shared project. Sign in to Codex if needed.")
                    .foregroundStyle(.secondary)
            case .skipped:
                Text("Codex migration skipped.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func upgradeVMRelationships(for record: VMRecord) -> some View {
        let original = model.records.first { $0.id == record.upgradeSourceVMID }
        let replacements = model.records.filter { $0.upgradeSourceVMID == record.id }
        if original != nil || !replacements.isEmpty {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                if let original { upgradeVMLink("Original VM", vm: original) }
                ForEach(replacements) { upgradeVMLink("Replacement VM", vm: $0) }
            }
        }
    }

    private func upgradeVMLink(_ title: String, vm: VMRecord) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Button(vm.name) { model.selection = vm.id }
                .buttonStyle(.link)
                .lineLimit(1)
                .help(vm.name)
        }
    }

    @ViewBuilder
    private func setupPlanDetail(
        for record: VMRecord, plan: GuestSetupPlan?, state: VMActionState, canRetry: Bool
    ) -> some View {
        if let plan {
            let boot = state.boot
            let showsGuidance = !state.starting && !state.setupActive && !state.needsAutomaticSetup
            let guidance =
                showsGuidance
                ? VMSetupGuidance.next(
                    for: plan, boot: boot, record: record, canRetry: canRetry)
                : nil
            let isExpanded = Binding(
                get: { expandedSetupPlans[record.id] == plan.id },
                set: { expandedSetupPlans[record.id] = $0 ? plan.id : nil })
            let status = setupSectionStatus(plan: plan, active: boot != nil || state.starting || state.setupActive)
            VMStatusSection(
                title: "Setup", status: status.label, marker: status.marker,
                isExpanded: plan.isComplete ? isExpanded : nil
            ) {
                if let guidance {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(guidance.title).font(.headline).accessibilityAddTraits(.isHeader)
                        if let detail = guidance.detail { Text(detail).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
                }
                setupPlanActions(for: record, plan: plan, boot: boot, canRetry: canRetry)
                GuestSetupChecklist(plan: plan, presentation: .manager(next: guidance?.step, isRunning: boot != nil))
                Button("View Setup Details…") { sheet = .setupDetails(record) }
                    .buttonStyle(.link)
            }
            .frame(maxWidth: 420, alignment: .leading)
        } else {
            Text("Saved setup progress is unavailable. Review installations in the guest before retrying them.")
                .foregroundStyle(.secondary)
        }
    }

    private func setupSectionStatus(plan: GuestSetupPlan, active: Bool) -> (label: String, marker: SetupStatusMarker) {
        if plan.isComplete { return ("Complete", .complete) }
        if plan.steps.contains(where: { $0.status == .paused }) { return ("Needs attention", .attention) }
        return (active ? "In progress" : "Pending", .pending)
    }

    @ViewBuilder
    private func setupPlanActions(
        for record: VMRecord, plan: GuestSetupPlan, boot: VMBoot?, canRetry: Bool
    ) -> some View {
        if record.guestAccount == nil, plan[.administrator]?.status == .pending, !record.supportsAgentVMGuest {
            Button("Mark Administrator Done") { model.completeManualSetupStep(.administrator, for: record) }
        }
        if plan[.additionalFiles]?.status == .pending, let boot, plan.additionalFilesMounted {
            Button("Mark Additional Files Done") {
                model.completeManualSetupStep(.additionalFiles, for: record, bootID: boot.id)
            }
        }
        if canRetry, plan[.additionalFiles]?.status == .paused {
            Button("Retry Additional Files…") { retrySetup(for: record) }
        }
    }

    private func retrySetup(for record: VMRecord) {
        do {
            if let media = try model.pausedSetupMedia(for: record) {
                sheet = .retrySetup(record, media)
            }
        } catch {
            model.notice = error.localizedDescription
        }
    }

    private func moreActionsMenu(@ViewBuilder content: () -> some View) -> some View {
        Menu("More Actions", systemImage: "ellipsis.circle", content: content)
            .labelStyle(.iconOnly)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More Actions")
            .help("More Actions")
    }

    private func vmActionState(for record: VMRecord) -> VMActionState {
        let starting = model.starting.contains(record.id)
        let automatic = record.guestAccount?.installGuestAutomatically == true
        let requirement = model.startRequirements[record.id] ?? .normal
        let setupActive =
            model.activeGuestSetups.contains(record.id) || model.guestSetupProgress[record.id] != nil
            || (automatic && requirement != .normal && starting)
        return VMActionState(
            boot: model.boots[record.id], starting: starting, saving: model.savingBases.contains(record.id),
            clean: model.cleanVMs.contains(record.id),
            canSaveBase: record.baseRevisionID == nil && record.refreshSourceRevisionID == nil,
            automatic: automatic, requirement: requirement, setupActive: setupActive)
    }

    @ViewBuilder
    private func vmPrimaryActions(_ record: VMRecord, state: VMActionState) -> some View {
        if state.needsAutomaticSetup {
            guestSetupButtons(for: record, requirement: state.requirement)
        } else if let boot = state.boot {
            Button("Open Console") { model.request(.console, for: record, bootID: boot.id) }
                .buttonStyle(.borderedProminent)
            Button("Shut Down") { model.request(.stop, for: record, bootID: boot.id) }
                .disabled(boot.shutdown != nil)
        } else {
            let waitingForShares = shareDrafts[record.id] != nil
            Button(startButtonTitle(for: record)) {
                if state.requirement.needsPassword {
                    sheet = .firstStartup(record)
                } else {
                    Task { await model.start(record) }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(state.starting || state.saving || model.cloningVMs.contains(record.id) || waitingForShares)
            .help(waitingForShares ? "Apply or cancel the shared folder changes first." : "Start this VM.")
        }
    }

    @ViewBuilder
    private func vmMoreActions(_ record: VMRecord, state: VMActionState) -> some View {
        if let boot = state.boot, boot.shutdown == .forceAvailable {
            Button("Force Stop…", role: .destructive) {
                forceStopTarget = ForceStopTarget(record: record, bootID: boot.id)
            }
        }
        let cloning = model.cloningVMs.contains(record.id)
        if record.isCloneSource {
            Button("Clone…") { sheet = .cloneVM(record) }
                .disabled(!state.canSave || state.needsAutomaticSetup || cloning || model.trashing.contains(record.id))
                .help("Shut down this VM normally before cloning it.")
            if record.baseRevisionID != nil, record.temporaryClone != true {
                let upgrade = VMBaseUpgrade(source: record, revisions: model.bases)
                Button("Upgrade Base…") { sheet = .upgrade(record) }
                    .disabled(
                        upgrade?.targets.isEmpty != false || !canEditSettings(record, state: state)
                            || state.requirement != .normal || shareDrafts[record.id] != nil)
            }
        }
        if record.allowsInstallerMedia {
            let macOS = VMRuntime(library: model.library, record: record).guestVersion?.major ?? 0
            if macOS >= VMSharedFolder.minimumGuestMajor {
                let canInstall = canEditSettings(record, state: state) && state.requirement == .normal
                Button("Share Additional Files for Next Boot…") { sheet = .additionalFiles(record) }
                    .disabled(!canInstall || shareDrafts[record.id] != nil)
            }
        }
        if state.showsMoreActions, state.canSaveBase, !state.needsAutomaticSetup {
            Button("Save as New Base…") { sheet = .saveBase(record) }
                .disabled(!state.canSave || cloning)
                .help("Shut down this VM normally before saving it as a base.")
        }
        let busy = state.starting || state.saving || state.setupActive || cloning || model.trashing.contains(record.id)
        Button("Rename…") { sheet = .renameVM(record) }
            .disabled(state.boot != nil || busy || model.activeAttempt == record.id)
            .help(state.boot == nil ? "Change this VM’s name." : "Shut down this VM before renaming it.")
        Divider()
        deleteVMButton(record)
    }

    @ViewBuilder
    private func vmContextActions(_ record: VMRecord) -> some View {
        let state = vmActionState(for: record)
        if !state.setupActive {
            vmPrimaryActions(record, state: state)
            if record.temporaryClone == true { makePermanentButton(record, state: state) }
            refreshSaveActions(record, state: state)
            Divider()
        }
        vmMoreActions(record, state: state)
    }

    private func temporaryCloneStatus(_ record: VMRecord, state: VMActionState) -> String {
        if state.boot == nil && state.clean && !state.starting {
            return "Still in the library after shutdown"
        }
        return record.temporaryDisposalNotice
    }

    private func makePermanentButton(_ record: VMRecord, state: VMActionState) -> some View {
        Button("Make Permanent") { model.makePermanent(record) }
            .disabled(state.starting || state.boot?.shutdown != nil || model.trashing.contains(record.id))
    }

    private func canEditSettings(_ record: VMRecord, state: VMActionState) -> Bool {
        state.boot == nil && !state.starting && !state.saving && !state.setupActive && !state.needsAutomaticSetup
            && !model.cloningVMs.contains(record.id) && !model.trashing.contains(record.id)
    }

    @ViewBuilder
    private func refreshSaveActions(_ record: VMRecord, state: VMActionState) -> some View {
        if state.boot == nil, !state.setupActive, model.isRefreshPending(record),
            let base = refreshPredecessor(for: record)
        {
            let enabled =
                state.canSave && !model.trashing.contains(record.id)
                && model.readyRefreshVMs.contains(record.id)
            if model.currentBase(inFamilyOf: base) == base {
                Button("Save as New Revision…") { revisionToSave = record }
                    .disabled(!enabled)
            }
            Button("Save as New Base…") { sheet = .saveBase(record) }
                .disabled(!enabled)
        }
    }

    private func refreshPredecessor(for record: VMRecord) -> VMBaseRevision? {
        model.bases.first { $0.id == record.refreshSourceRevisionID }
    }

    private func refreshInstructions(for base: VMBaseRevision?, record: VMRecord, boot: VMBoot?) -> String {
        guard let base else { return "The source revision is unavailable." }
        let isCurrent = model.currentBase(inFamilyOf: base) == base
        if let boot {
            if boot.guestIsConnected() {
                return "Use the Refresh checklist in AgentVM-Guest or shut down normally to save your changes."
            }
            if boot.waitingForFirstGuest(at: ProcessInfo.processInfo.systemUptime) {
                return "Waiting for AgentVM-Guest to connect before continuing the refresh."
            }
            if ((boot.guestSystem?.version ?? record.guestVersion)?.major ?? 0) >= 15 {
                return "Sign in and open AgentVM-Guest to continue the refresh."
            }
            return "Make your changes in macOS, then shut down to save them."
        }
        if model.cleanVMs.contains(record.id) {
            return isCurrent
                ? "Save a new revision or create a separate base when your changes are ready."
                : "This base has a newer revision. You can save these changes as a separate base."
        }
        return "Start this VM and shut down macOS normally before saving your changes."
    }

    private func saveRevision(from record: VMRecord, replacing base: VMBaseRevision) async {
        do {
            try await model.saveRevision(from: record, replacing: base)
        } catch {
            model.notice = error.localizedDescription
        }
    }

    private func deleteVMButton(_ record: VMRecord) -> some View {
        deleteButton(.vm(record))
            .help(model.boots[record.id] == nil ? "Delete this VM" : "Shut down this VM before deleting it.")
            .disabled(
                model.boots[record.id] != nil || model.starting.contains(record.id)
                    || model.activeGuestSetups.contains(record.id) || model.savingBases.contains(record.id)
                    || model.cloningVMs.contains(record.id) || model.trashing.contains(record.id))
    }

    private func deleteBaseButton(_ base: VMBaseRevision, isCurrent: Bool) -> some View {
        deleteButton(.base(base, scope: isCurrent ? .family : .revision))
            .disabled(
                model.cloningBases.contains(base.id) || model.activeTests.contains(base.id)
                    || model.baseTestLeases.contains(base.id) || model.trashing.contains(base.id))
    }

    private func deleteButton(_ item: VMLibraryTrash.Item) -> some View {
        Button(role: .destructive) {
            confirmTrash(item)
        } label: {
            Text("Delete").foregroundStyle(.red)
        }
    }

    private func confirmTrash(_ item: VMLibraryTrash.Item) {
        do {
            itemToTrash = try VMLibraryTrash(library: model.library).candidate(for: item)
        } catch {
            model.notice = error.localizedDescription
        }
    }

    @ViewBuilder
    private func guestSetupStatus(for record: VMRecord, requirement: VMStartRequirement) -> some View {
        if requirement == .isolated {
            Text("Guest setup needs attention").font(.headline)
            Text("AgentVM could not verify that temporary SSH was turned off. This VM stays isolated.")
                .foregroundStyle(.secondary)
            if let failure = model.startupFailures[record.id] { Text(failure).foregroundStyle(.secondary) }
            Text("You can create another VM from the same restore image.")
                .foregroundStyle(.secondary)
        } else if let failure = model.startupFailures[record.id] {
            Text(failure).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func guestSetupButtons(for record: VMRecord, requirement: VMStartRequirement) -> some View {
        if requirement == .isolated {
            Button("Check Again", action: model.reload)
        } else if requirement == .automaticPassword {
            Button("Resume Guest Setup…") { sheet = .firstStartup(record) }
                .buttonStyle(.borderedProminent)
        } else if requirement == .verifyGuestSetup {
            Button("Finish Verification") { Task { await model.start(record) } }
                .buttonStyle(.borderedProminent)
        }
    }

    private func startButtonTitle(for record: VMRecord) -> String {
        if model.startRequirements[record.id] == .guestPassword {
            return model.startupFailures[record.id] == nil ? "Finish Guest Setup…" : "Retry Startup…"
        }
        return model.startupFailures[record.id] == nil ? "Start" : "Retry Startup"
    }

    private func baseDetail(_ base: VMBaseRevision) -> some View {
        let current = model.currentBase(inFamilyOf: base)
        let isCurrent = current?.id == base.id
        let previous = model.previousRevisions(of: base)
        let draft = model.refreshDraft(for: base)
        let test = model.baseTests[base.id]
        return VStack(alignment: .leading, spacing: 16) {
            Text(base.name).font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                metadata(isCurrent ? "Current Revision" : "Previous Revision", base.revisionTitle)
                metadata("Last Observed macOS", base.guestSystem?.summary ?? "Unverified")
                metadata("Restore Image", "\(base.release) (\(base.build))")
                metadata("Resources", "\(base.cpuCount) vCPUs · \(base.memoryGiB) GiB RAM")
                metadata("Guest Disk Capacity", "\(base.diskGiB) GiB")
                diskUsage(.baseRevision(base.id))
            }
            HStack {
                if isCurrent {
                    cloneBaseButton(base)
                } else if let current {
                    Button("Show Current Revision") { model.selection = current.id }
                        .buttonStyle(.link)
                }
                moreActionsMenu {
                    baseMoreActions(base, isCurrent: isCurrent, hasDraft: draft != nil)
                }
            }
            administrator(for: .init(base: base))
            VMSoftwareInventoryView(inventory: base.software, snapshot: true)
            if isCurrent, let draft {
                HStack {
                    Text(model.readyRefreshVMs.contains(draft.id) ? "Ready to Save" : "Refresh in progress")
                        .foregroundStyle(.secondary)
                    refreshVMButton(draft)
                }
            }
            if let test { baseTestDetail(test, base: base) }
            if isCurrent, let reason = base.testRunIneligibility {
                Text(reason).font(.callout).foregroundStyle(.secondary)
            }
            if isCurrent, !previous.isEmpty {
                DisclosureGroup("Previous Revisions") {
                    ForEach(previous) { revision in
                        HStack {
                            Button(revision.revisionTitle) { model.selection = revision.id }
                                .buttonStyle(.link)
                            let count = model.records.count { $0.baseRevisionID == revision.id }
                            if count > 0 {
                                Text(count == 1 ? "1 VM" : "\(count) VMs").foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func administrator(for subject: VMAdministratorKeychain.Subject, boot: VMBoot? = nil) -> some View {
        VMAdministratorSection(
            subject: subject, library: model.library, revision: model.administratorRevision, boot: boot
        )
        .id(subject.item)
        .id(model.library.root)
    }

    private func cloneBaseButton(_ base: VMBaseRevision) -> some View {
        Button("Clone…") { sheet = .clone(base) }
            .buttonStyle(.borderedProminent)
            .disabled(model.cloningBases.contains(base.id))
    }

    private func refreshVMButton(_ draft: VMRecord) -> some View {
        let starting = model.starting.contains(draft.id)
        let running = model.boots[draft.id] != nil
        let ready = model.readyRefreshVMs.contains(draft.id)
        let label: LocalizedStringKey =
            if starting { "Starting Refresh VM…" } else if running {
                "Open Refresh VM"
            } else if ready {
                "View Refresh VM"
            } else {
                "Start Refresh VM"
            }
        return Button(label) {
            model.selection = draft.id
            if running {
                model.request(.console, for: draft)
            } else if !ready {
                Task { await model.start(draft) }
            }
        }
        .disabled(starting || model.savingBases.contains(draft.id) || model.trashing.contains(draft.id))
    }

    @ViewBuilder
    private func baseMoreActions(_ base: VMBaseRevision, isCurrent: Bool, hasDraft: Bool) -> some View {
        if isCurrent {
            let test = model.baseTests[base.id]
            let canRunTest = test == nil || test?.phase == .passed
            if !hasDraft {
                Button("Refresh…") { sheet = .refresh(base) }
                    .disabled(model.cloningBases.contains(base.id))
            }
            if canRunTest {
                Button("Test Run…") { baseToTest = base }
                    .disabled(model.activeTests.contains(base.id) || base.testRunIneligibility != nil)
            }
            Button("Rename…") { sheet = .renameBase(base) }
                .disabled(
                    model.cloningBases.contains(base.id) || model.activeTests.contains(base.id)
                        || model.baseTestLeases.contains(base.id) || model.trashing.contains(base.id))
            Divider()
        }
        deleteBaseButton(base, isCurrent: isCurrent)
    }

    @ViewBuilder
    private func baseContextActions(_ base: VMBaseRevision) -> some View {
        let isCurrent = model.currentBase(inFamilyOf: base) == base
        let draft = model.refreshDraft(for: base)
        if isCurrent {
            cloneBaseButton(base)
            if let draft { refreshVMButton(draft) }
            Divider()
        }
        baseMoreActions(base, isCurrent: isCurrent, hasDraft: draft != nil)
    }

    @ViewBuilder private func baseTestDetail(_ test: VMBaseTest, base: VMBaseRevision) -> some View {
        if model.activeTests.contains(base.id) || model.baseTestLeases.contains(base.id) {
            VMInlineProgress(test.phase.title)
            if test.phase == .stopping {
                Text("macOS may ask you to confirm in the test console.")
                    .foregroundStyle(.secondary)
                if model.testBoots[base.id] != nil {
                    Button("Open Console") { model.openTestConsole(test) }
                }
            }
        } else if test.phase == .passed {
            Label("Last test passed", systemImage: "checkmark.circle")
                .font(.headline)
            if let completedAt = test.completedAt {
                Text(completedAt, format: .dateTime.year().month().day().hour().minute())
                    .foregroundStyle(.secondary)
            }
            Text("macOS started, AgentVM-Guest connected offline, and the test VM shut down cleanly and was removed.")
                .foregroundStyle(.secondary)
            guestTestDetails(test.guestDetails)
        } else {
            if model.stoppedTests.contains(test.vmID) {
                Text("Test VM shut down cleanly").font(.headline)
                Text("Choose Check Again to finish cleanup and record the test result.")
                    .foregroundStyle(.secondary)
            } else {
                let interrupted = test.message == nil && test.phase != .needsGuest
                let title = test.phase == .stopping ? "Test shutdown incomplete" : test.phase.title
                Text(interrupted ? "Test interrupted" : title).font(.headline)
                Text(test.message ?? "AgentVM kept the temporary VM from the previous test.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                if model.testBoots[base.id] != nil {
                    Button("Open Console") { model.openTestConsole(test) }
                    Button("Shut Down Test VM") { model.request(.stop, forTestOf: base) }
                }
                if [.starting, .connecting, .needsGuest, .stopping, .retiring].contains(test.phase) {
                    Button(test.phase == .retiring ? "Retry Cleanup" : "Check Again") {
                        Task { await model.test(base, checkAgain: true) }
                    }
                }
                if !model.busyTestVMs.contains(base.id), test.phase != .retiring {
                    Button("Discard Test VM…", role: .destructive) { testToDiscard = test }
                }
            }
        }
    }

    private func guestTestDetails(_ details: GuestDetails?) -> some View {
        DisclosureGroup("Guest Details") {
            if let details {
                VStack(alignment: .leading, spacing: 8) {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        metadata("macOS", details.macOSSummary)
                        metadata("Free Guest Storage", details.freeStorageSummary)
                        metadata("Xcode", details.xcode.summary)
                        metadata("Command Line Tools", details.commandLineTools.summary)
                        metadata("Homebrew", details.homebrew.summary)
                    }
                    Text("Tools are checked at standard installation paths.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Guest details unavailable.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func guestStatusLabel(for boot: VMBoot, refreshing: Bool) -> String {
        if boot.guestIsConnected() { return boot.guestStatus }
        if boot.waitingForFirstGuest(at: ProcessInfo.processInfo.systemUptime) {
            return "Connecting…"
        }
        return refreshing || boot.guestSetupCompleted == true ? "Disconnected" : "Setup in progress"
    }

    private func nameComparison(_ label: String, current: String?, requested: String?) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text((requested == nil ? "" : "Current · ") + (current ?? "Unavailable"))
                if let requested {
                    Text("Requested · \(requested)").foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func metadata(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }

    private func diskUsage(_ target: VMDiskUsage.Target, bootID: UUID? = nil) -> some View {
        GridRow {
            Text("Disk Usage on Mac").foregroundStyle(.secondary)
            VMDiskUsageValue(library: model.library, target: target, bootID: bootID)
                .id(target)
                .id(model.library.root)
        }
    }

    @ViewBuilder
    private func attemptDetail(_ attempt: VMCreationAttempt) -> some View {
        Text(attemptName(attempt)).font(.title2.bold())
        if model.activeAttempt == attempt.id || attempt.status == .restoring {
            let stage = model.cancelling ? "Cancelling Restore…" : restoreStage(for: attempt)
            if let progress = model.progress, model.activeAttempt == attempt.id {
                ProgressView(stage, value: progress)
            } else {
                VMInlineProgress(stage)
            }
            if !model.cancelling {
                Text(
                    attempt.options.guestAccount?.installGuestAutomatically == true
                        ? "Automatic guest setup follows the macOS restore."
                        : "AgentVM opens the guest console when macOS is ready."
                )
                .foregroundStyle(.secondary)
            }
            if model.activeAttempt == attempt.id {
                Button("Cancel Restore", action: model.cancel)
                    .disabled(model.cancelling)
            } else {
                Text("Another AgentVM process is restoring this VM.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(attempt.message ?? "Restore failed.")
            HStack {
                Button(attempt.options.guestAccount == nil ? "Retry Restore" : "Retry Restore…") {
                    if attempt.options.guestAccount == nil {
                        Task { await model.create(attempt.options, replacing: attempt) }
                    } else {
                        sheet = .create(attempt)
                    }
                }
                .buttonStyle(.borderedProminent)
                Button("Edit Choices…") { sheet = .create(attempt) }
                Button("Discard Attempt…", role: .destructive) { discardedAttempt = attempt }
            }
            .disabled(model.activeAttempt != nil)
        }
    }

    private func restoreStage(for attempt: VMCreationAttempt) -> String {
        model.activeAttempt == attempt.id && model.progress == nil ? "Checking restore image…" : "Restoring macOS…"
    }

    private func attemptName(_ attempt: VMCreationAttempt) -> String {
        let name = attempt.options.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "New VM" : name
    }
}
