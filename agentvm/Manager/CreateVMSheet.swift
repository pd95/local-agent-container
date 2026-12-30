import SwiftUI
import UniformTypeIdentifiers

struct CreateVMSheet: View {
    let library: VMLibrary
    let submit: (VMCreation, String?, Bool) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var options: VMCreation
    @State private var diskSize: String
    @State private var cpuCount: String
    @State private var memory: String
    @State private var sharedFolders: [VMSharedFolder]
    @State private var pickerPresented = false
    @State private var restoreImagesPresented = false
    @State private var installerDraft: VMInstallerDraft
    @State private var software: GuestInstallationQueue
    @State private var choosingSoftware = false
    @State private var cachedImages: [VMRestoreImageCache.Entry] = []
    @State private var latestImage: VMRestoreImageOffer?
    @State private var versionCatalog = VMRestoreImageReleaseService.cached()
    @State private var imageSelection = VMRestoreImageSelection()
    @State private var catalogError: String?
    @State private var catalogRevision = UUID()
    @State private var inspectionRevision = UUID()
    @State private var pickerError: String?
    @State private var imageInfo: VMRestoreImageInfo?
    @State private var inspectedImage: URL?
    @State private var inspectionError: String?
    @State private var configuresGuest: Bool
    @State private var fullName: String
    @State private var accountName: String
    @State private var remoteLogin: Bool
    @State private var installGuestAutomatically: Bool
    @State private var password = ""
    @State private var confirmation = ""
    @State private var rememberAdministrator = false

    init(library: VMLibrary, options: VMCreation, submit: @escaping (VMCreation, String?, Bool) throws -> Void) {
        self.library = library
        _options = State(initialValue: options)
        _diskSize = State(initialValue: String(options.diskGiB))
        _cpuCount = State(initialValue: String(options.cpuCount))
        _memory = State(initialValue: String(options.memoryGiB))
        _sharedFolders = State(initialValue: options.sharedFolders ?? [])
        _installerDraft = State(initialValue: VMInstallerDraft(options.installers))
        _software = State(initialValue: options.software ?? GuestInstallationQueue(vm: UUID()))
        _configuresGuest = State(initialValue: options.guestAccount != nil)
        _fullName = State(initialValue: options.guestAccount?.fullName ?? "")
        _accountName = State(initialValue: options.guestAccount?.username ?? "")
        _remoteLogin = State(initialValue: options.guestAccount?.remoteLogin ?? false)
        _installGuestAutomatically = State(initialValue: options.guestAccount?.installGuestAutomatically == true)
        self.submit = submit
    }

    var body: some View {
        let imageDownload = imageSelection.request
        VStack(alignment: .leading, spacing: 16) {
            Text("Create VM").font(.title2.bold())
            ViewThatFits(in: .vertical) {
                configuration
                ScrollView { configuration }
            }
            .frame(maxHeight: 380)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if imageSelection.pending != nil {
                    Button("Download & Continue") { imageSelection.begin() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(imageDownload != nil)
                } else {
                    Button(createTitle, action: create)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canCreate)
                }
            }
        }
        .padding(24)
        .frame(width: 550)
        .task(id: inspectionRevision) { await inspectImage(options.image, revision: inspectionRevision) }
        .task(id: imageDownload?.id) {
            if let imageDownload { await downloadImage(imageDownload) }
        }
        .task(id: restoreImagesPresented) {
            if !restoreImagesPresented { await loadCatalog() }
        }
        .sheet(isPresented: $restoreImagesPresented) {
            VMRestoreImagesSheet(
                cache: VMRestoreImageCache(library: library), images: cachedImages, catalogError: catalogError,
                refreshCatalog: loadCatalog, latest: $latestImage, versionCatalog: $versionCatalog)
        }
        .sheet(isPresented: $choosingSoftware) {
            VMInstallerLibrarySheet(library: library, draft: $software)
        }
        .fileImporter(
            isPresented: $pickerPresented, allowedContentTypes: [UTType(filenameExtension: "ipsw") ?? .data],
            onCompletion: chooseLocalImage)
    }

    private var createTitle: String {
        software.waiting.isEmpty ? "Create VM" : "Create VM and Install"
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 16) {
            Form {
                restoreImageRow
                if let pending = imageSelection.pending {
                    pendingImageStatus(pending)
                } else if let inspectionError {
                    LabeledContent("") { Text(inspectionError).foregroundStyle(.red) }
                } else if options.image != nil, imageInfo == nil {
                    LabeledContent("") {
                        VMInlineProgress("Checking the restore image…")
                    }
                }
                TextField("Name", text: $options.name, prompt: Text("Automatic"))
                VMResourceField(title: "Disk Size (GiB)", bounds: VMResourceBounds.diskGiB, text: $diskSize)
                VMConfigurationFields(
                    bounds: resourceBounds ?? (try? VMResourceBounds.host()), cpu: $cpuCount, memory: $memory,
                    networkOnStart: networkOnStart)
            }
            .formStyle(.columns)
            Divider()
            VMSharedFoldersEditor(
                library: library, supported: supportsSharedFolders, folders: $sharedFolders, limitListHeight: false)
            if configuresGuest, installGuestAutomatically, !sharedFolders.isEmpty {
                Text("Shared folders appear the next time you start the VM after automatic Guest setup finishes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if imageSelection.pending == nil, imageInfo != nil || inspectionError != nil {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Guest Setup").font(.headline)
                    guestSetup
                }
            }
            if let guest = installerGuest,
                guest.major >= VMSharedFolder.minimumGuestMajor || !installerDraft.selection.isEmpty
                    || !software.waiting.isEmpty
            {
                Divider()
                installerOptions(guest)
            }
            if let guest = installerGuest { setupPlanSummary(guest) }
            if let pickerError {
                Text(pickerError).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func setupPlanSummary(_ guest: GuestMacOSVersion) -> some View {
        let tools = software.waiting.map { $0.target.title }
        let createsAdministrator = configuresGuest && offersGuestAccount
        let installsGuest = createsAdministrator && installGuestAutomatically
        return VStack(alignment: .leading, spacing: 6) {
            Text("Setup Plan").font(.headline)
            VStack(alignment: .leading, spacing: 5) {
                if installsGuest {
                    Text("AgentVM restores macOS, creates the administrator, and installs AgentVM-Guest.")
                } else if createsAdministrator {
                    Text("AgentVM restores macOS and creates the administrator.")
                } else {
                    Text("AgentVM restores macOS. Create the administrator in macOS Setup Assistant.")
                }
                if guest.major >= 15, !installsGuest {
                    Text(
                        "In the VM, open AgentVM-Guest from My Shared Files → AgentVM Setup "
                            + "and choose Install & Connect."
                    )
                }
                if !tools.isEmpty, installerSupportProblem == nil {
                    let toolNames = ListFormatter.localizedString(byJoining: tools)
                    Text("AgentVM installs \(toolNames) after Guest connects. Follow any prompts in the VM.")
                    if software.waiting.contains(where: { $0.media?.kind == .homebrew }) {
                        Text(GuestInstallerItem.homebrewNotice)
                    }
                    if software.waiting.contains(where: { $0.onlineTool != nil }) && options.networkOnStart == false {
                        Text("Online jobs wait for Guest networking. Local installations can continue.")
                    }
                }
                if !installerDraft.selection.additionalFiles.isEmpty, installerSupportProblem == nil {
                    Text(
                        guest.major >= 15
                            ? "Use the additional files in the VM, then mark the step done in AgentVM-Guest."
                            : "Use the additional files in the VM, then mark the step done in AgentVM Manager."
                    )
                }
                if guest.major >= 15 {
                    Text("Review automatic login and idle locking in AgentVM-Guest, then restart the VM.")
                }
            }
            .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func installerOptions(_ guest: GuestMacOSVersion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if guest.major >= 15 {
                Text("Installation Queue").font(.headline)
                ForEach(software.waiting) { job in
                    HStack {
                        Text(job.target.title)
                        if let item = job.media, item.kind == .homebrew {
                            Text(item.name).foregroundStyle(.secondary)
                        }
                        Text(job.title).foregroundStyle(.secondary)
                        Spacer()
                        Button("Remove", systemImage: "minus.circle") {
                            do {
                                try software.edit(.cancel(job.id), revision: software.revision)
                                try software.edit(.clearCompleted, revision: software.revision)
                            } catch { pickerError = error.localizedDescription }
                        }
                        .labelStyle(.iconOnly)
                        .disabled(software.waiting.contains { $0.prerequisite == job.id })
                    }
                }
                Button("Install Software…") { choosingSoftware = true }
            }
            if guest.major >= VMSharedFolder.minimumGuestMajor {
                VMInstallerFields(draft: $installerDraft, limitListHeight: false)
            }
            if let installerSupportProblem {
                Text(installerSupportProblem).foregroundStyle(.red)
                if guest.major >= VMSharedFolder.minimumGuestMajor {
                    Button("Clear Software Selections") { software = GuestInstallationQueue(vm: UUID()) }
                } else {
                    Button("Clear Installer Selections") { installerDraft = VMInstallerDraft() }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var restoreImageRow: some View {
        let rows = VMRestoreImageCatalog.rows(
            cached: cachedImages, offers: versionCatalog?.latestPerMajor ?? [], latest: latestImage)
        return LabeledContent("Restore Image") {
            HStack(spacing: 8) {
                Menu {
                    ForEach(rows) { row in
                        if let local = row.local {
                            Button {
                                selectImage(local.url)
                            } label: {
                                if local.url == options.image, imageSelection.pending == nil {
                                    Label(row.title, systemImage: "checkmark")
                                } else {
                                    Text(row.title)
                                }
                            }
                        } else if let offer = row.offer {
                            Button("\(row.title) · Download", systemImage: "icloud.and.arrow.down") {
                                pickerError = nil
                                imageSelection.select(offer)
                            }
                        }
                    }
                    if !rows.isEmpty { Divider() }
                    Button("Choose Local IPSW…") { pickerPresented = true }
                } label: {
                    Text(selectedImageTitle).lineLimit(1).truncationMode(.middle)
                }
                .accessibilityLabel("Restore Image")
                .accessibilityValue(selectedImageTitle)
                .help(imageSelection.pending?.title ?? options.image?.path ?? "Choose a restore image or a local IPSW.")
                Button("Restore Images…") { restoreImagesPresented = true }
            }
            .disabled(imageSelection.request != nil)
        }
        .fileDropTarget(enabled: imageSelection.request == nil && !pickerPresented, accept: chooseLocalImage)
        .id(inspectionRevision)
        .help("Drop a local macOS restore image (.ipsw) here.")
    }

    private func chooseLocalImage(_ result: Result<URL, any Error>) {
        do {
            let url = try result.get()
            guard url.pathExtension.lowercased() == "ipsw",
                try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                FileManager.default.isReadableFile(atPath: url.path)
            else { throw AgentVMError("Choose a readable macOS restore image (.ipsw).") }
            selectImage(url)
        } catch CocoaError.userCancelled {
            return
        } catch {
            pickerError = error.localizedDescription
        }
    }

    private var selectedImageTitle: String {
        if let pending = imageSelection.pending { return pending.title }
        if let image = options.image {
            return imageInfo?.title ?? cachedImages.first(where: { $0.url == image })?.info.title
                ?? image.lastPathComponent
        }
        return "Select a restore image"
    }

    private func pendingImageStatus(_ offer: VMRestoreImageOffer) -> some View {
        LabeledContent("") {
            if imageSelection.request != nil {
                VMRestoreImageTransferProgress(offer: offer, activity: imageSelection.activity) {
                    imageSelection.cancel()
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    if let bytes = offer.downloadSize {
                        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                        Text("\(size) download from Apple")
                    } else {
                        Text("Download from Apple. Size unavailable.")
                    }
                    if let failure = imageSelection.failure { Text(failure).foregroundStyle(.red) }
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private func loadCatalog() async {
        let revision = UUID()
        catalogRevision = revision
        do {
            let cache = VMRestoreImageCache(library: library)
            let images = try await cache.availableImages()
            guard !Task.isCancelled, catalogRevision == revision else { return }
            cachedImages = images
            catalogError = nil
            if let selected = options.image, cache.manages(selected),
                !FileManager.default.fileExists(atPath: selected.path)
            {
                options.image = nil
                inspectedImage = nil
                imageInfo = nil
                inspectionRevision = UUID()
                inspectionError = "The selected restore image is no longer available in the cache. Choose an image."
            }
        } catch {
            guard !Task.isCancelled, catalogRevision == revision else { return }
            cachedImages = []
            catalogError = error.localizedDescription
        }
    }

    private var networkOnStart: Binding<Bool> {
        Binding(get: { options.networkOnStart != false }, set: { options.networkOnStart = $0 })
    }

    private func selectImage(_ url: URL, verifiedInfo: VMRestoreImageInfo? = nil) {
        imageSelection.cancel()
        if url != options.image, verifiedInfo?.offersGuestAccount != true {
            clearPassword()
            configuresGuest = false
            remoteLogin = false
            installGuestAutomatically = false
        }
        inspectedImage = verifiedInfo == nil ? nil : url
        imageInfo = verifiedInfo
        inspectionError = nil
        options.image = url
        inspectionRevision = UUID()
        pickerError = nil
    }

    private func downloadImage(_ work: VMRestoreImageSelection.Request) async {
        guard !Task.isCancelled, imageSelection.isCurrent(work) else { return }
        do {
            let url = try await VMRestoreImageCache(library: library).acquire(work.offer) { update in
                if !Task.isCancelled { imageSelection.report(update, for: work) }
            }
            guard !Task.isCancelled, imageSelection.isCurrent(work) else { return }
            imageSelection.report(.inspecting, for: work)
            let info = try await VMRestoreImageInfo.load(url)
            guard work.offer.matches(info) else { throw AgentVMError("The downloaded restore image changed.") }
            guard !Task.isCancelled, imageSelection.isCurrent(work) else { return }
            await loadCatalog()
            guard !Task.isCancelled, imageSelection.complete(work) else { return }
            selectImage(url, verifiedInfo: info)
        } catch {
            if !Task.isCancelled { imageSelection.fail(error, for: work) }
        }
    }

    private func create() {
        do {
            let settings = try validatedOptions()
            let hasAdministrator = settings.guestAccount != nil
            let remember = hasAdministrator && rememberAdministrator && VMAdministratorKeychain.accessGroup != nil
            try submit(settings, hasAdministrator ? password : nil, remember)
            clearPassword()
            dismiss()
        } catch {
            pickerError = error.localizedDescription
        }
    }

    private var offersGuestAccount: Bool { inspectedImage == options.image && imageInfo?.offersGuestAccount == true }

    private var supportsSharedFolders: Bool? {
        guard imageSelection.pending == nil, inspectedImage == options.image, let imageInfo else { return nil }
        return imageInfo.version.majorVersion >= VMSharedFolder.minimumGuestMajor
    }

    private var installerGuest: GuestMacOSVersion? {
        guard imageSelection.pending == nil, inspectedImage == options.image, let imageInfo else { return nil }
        return GuestMacOSVersion(imageInfo.version)
    }

    private var installerSupportProblem: String? {
        guard let guest = installerGuest,
            !installerDraft.selection.isEmpty || !software.waiting.isEmpty
        else { return nil }
        do {
            try VMInstallerSelection.checkGuestSupport(guest.major, automated: !software.waiting.isEmpty)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var canCreate: Bool {
        resourcesAreValid && foldersAreValid && (!configuresGuest || offersGuestAccount)
            && installerSupportProblem == nil
    }

    private var foldersAreValid: Bool {
        sharedFolders.isEmpty || (supportsSharedFolders == true && VMSharedFolder.nameError(in: sharedFolders) == nil)
    }

    private var resourceBounds: VMResourceBounds? {
        guard imageSelection.pending == nil, inspectedImage == options.image else { return nil }
        return imageInfo?.resourceBounds
    }

    private var resourcesAreValid: Bool {
        guard let resources = resourceBounds, let disk = Int(diskSize), let cpu = Int(cpuCount),
            let memory = Int(memory)
        else { return false }
        return VMResourceBounds.diskGiB.contains(disk) && resources.cpuCount.contains(cpu)
            && resources.memoryGiB.contains(memory)
    }

    @ViewBuilder private var guestSetup: some View {
        if offersGuestAccount {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Create a guest administrator on first startup", isOn: $configuresGuest)
                    .onChange(of: configuresGuest) { _, enabled in
                        if !enabled {
                            clearPassword()
                            remoteLogin = false
                            installGuestAutomatically = false
                        }
                    }
                if configuresGuest { guestAccountFields }
            }
        } else if imageInfo != nil || inspectionError != nil {
            VStack(alignment: .leading, spacing: 8) {
                if configuresGuest {
                    Text("Choose a supported image to use your saved account settings.")
                        .foregroundStyle(.secondary)
                    Button("Use Setup Assistant") { configuresGuest = false }
                } else {
                    Text("Create the administrator in macOS Setup Assistant.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var guestAccountFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Form {
                TextField("Full Name", text: $fullName)
                TextField("Account Name", text: $accountName)
                    .autocorrectionDisabled()
                SecureField("Password", text: $password)
                SecureField("Verify Password", text: $confirmation)
            }
            .formStyle(.columns)
            if VMAdministratorKeychain.accessGroup != nil {
                Toggle("Remember guest administrator in Mac Keychain", isOn: $rememberAdministrator)
                    .help("The first save is unverified. Choose Recheck after signing in to the VM.")
            }
            Toggle("Enable Remote Login (SSH)", isOn: $remoteLogin)
                .disabled(installGuestAutomatically)
                .help("An SSH client needs network access to the VM.")
            Toggle("Install AgentVM-Guest automatically", isOn: $installGuestAutomatically)
                .disabled(remoteLogin)
            Text(
                "Turns on automatic sign-in and opens AgentVM-Guest at login. AgentVM uses temporary SSH "
                    + "on a private network and turns it off before normal networking."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            if installGuestAutomatically || remoteLogin {
                Text("You can enable one of these options at a time.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.trailing, 8)
    }

    private func validatedOptions() throws -> VMCreation {
        var settings = options
        settings.diskGiB = Int(diskSize) ?? 0
        settings.cpuCount = Int(cpuCount) ?? 0
        settings.memoryGiB = Int(memory) ?? 0
        _ = try settings.validatedImage()
        guard let resourceBounds else { throw AgentVMError("Wait for the restore image check to finish.") }
        try resourceBounds.validate(cpu: settings.cpuCount, memory: settings.memoryGiB)
        settings.sharedFolders = try VMSharedFolder.validated(
            sharedFolders, supported: supportsSharedFolders == true, library: library)
        let selection = installerDraft.selection
        settings.installers = selection.isEmpty ? nil : selection
        settings.software = software.waiting.isEmpty ? nil : software
        settings.savesSetupPlan = true
        if let installers = settings.installers, let guest = installerGuest {
            try installers.validate(guestMajor: guest.major, sharedFolders: settings.sharedFolders ?? [])
        }
        settings.guestAccount = nil
        if configuresGuest {
            guard offersGuestAccount else { throw AgentVMError("Choose a supported macOS 27 or later restore image.") }
            guard password == confirmation else { throw AgentVMError("The passwords do not match.") }
            let account = VMGuestAccount(
                fullName: fullName.trimmingCharacters(in: .whitespacesAndNewlines),
                username: accountName.trimmingCharacters(in: .whitespacesAndNewlines),
                remoteLogin: remoteLogin, installGuestAutomatically: installGuestAutomatically ? true : nil)
            _ = try account.startOptions(password: password)
            settings.guestAccount = account
        }
        return settings
    }

    private func clearPassword() {
        password = ""
        confirmation = ""
        rememberAdministrator = false
    }

    private func inspectImage(_ selection: URL?, revision: UUID) async {
        guard let selection, inspectedImage != selection || imageInfo == nil else { return }
        do {
            let info = try await VMRestoreImageInfo.load(selection)
            guard !Task.isCancelled, selection == options.image, revision == inspectionRevision else { return }
            inspectedImage = selection
            imageInfo = info
        } catch {
            guard !Task.isCancelled, selection == options.image, revision == inspectionRevision else { return }
            inspectionError = error.localizedDescription
        }
    }
}
