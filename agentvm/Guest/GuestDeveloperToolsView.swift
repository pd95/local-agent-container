import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GuestDeveloperToolsSection: View {
    private struct Refresh: Equatable {
        var session: GuestShutdown.Session?
        var result: GuestDeveloperToolsReport.Result?
        var finishedJob: UUID?
    }

    let report: GuestDeveloperToolsReport?
    let offersManualInstall: Bool
    let installers: GuestInstallerController
    let session: GuestShutdown.Session?
    @State private var selectedTool: GuestDeveloperTool?
    @State private var installingPackage = false

    var body: some View {
        VMStatusSection(title: "Developer Tools") {
            if let problem = installers.problem, !installers.showingPicker, !installingPackage {
                Text(problem).foregroundStyle(.red)
            }
            ForEach(GuestDeveloperTool.installationOrder) { tool in
                let status = installers.observations.status(for: tool, session: session)
                VStack(alignment: .leading, spacing: 4) {
                    SetupStatusRow(
                        marker: marker(for: status), title: tool.title, value: status?.summary ?? "Checking…")
                    if tool == .codex, session != nil, installers.queue != nil {
                        Button("Install Software…") {
                            installers.showingPicker = true
                        }
                        .accessibilityLabel("Install Software")
                        .padding(.leading, 24)
                    }
                    if tool == .xcode || tool == .commandLineTools,
                        offersManualInstall, let status, !status.isInstalled
                    {
                        Button("Install…") { selectedTool = tool }
                            .accessibilityLabel("Install \(tool.title)")
                            .padding(.leading, 24)
                    }
                }
                .task(id: refresh(for: tool)) {
                    await installers.check(tool, session: session)
                }
            }
            if let session, let queue = installers.queue {
                Button("Install Package…") { installingPackage = true }
                    .disabled(installers.packages == nil || installers.editingQueue)
                    .sheet(isPresented: $installingPackage) {
                        if let packages = installers.packages {
                            GuestPackageSheet(queue: queue, snapshot: packages) { edit in
                                await installers.editQueue(edit, session: session)
                                if let problem = installers.problem { throw GuestDeveloperToolsError(problem) }
                            }
                        }
                    }
                if let packages = installers.packages {
                    GuestPackageInventoryView(snapshot: packages)
                    Button("Refresh Packages") { installers.refreshInventory() }
                }
                if let active = queue.running, active.package != nil {
                    Text("\(active.target.title) · \(active.title)").foregroundStyle(.secondary)
                }
                GuestInstallationQueueView(queue: queue) { edit in
                    Task { await installers.editQueue(edit, session: session) }
                }
                .disabled(installers.editingQueue)
            }
        }
        .sheet(item: $selectedTool) { tool in
            GuestDeveloperToolSheet(
                tool: tool, status: installers.observations.status(for: tool, session: session)
            ) {
                await installers.check(tool, session: session)
            }
        }
        .sheet(
            isPresented: Binding(get: { installers.showingPicker }, set: { installers.showingPicker = $0 })
        ) {
            if let session { GuestInstallerSheet(controller: installers, session: session) }
        }
        .onChange(of: offersManualInstall) { _, allowed in
            if !allowed { selectedTool = nil }
        }
    }

    private func marker(for status: GuestToolInstallation?) -> SetupStatusMarker {
        switch status {
        case .installed(_, _, true): .complete
        case .installed(_, _, false), .unavailable: .attention
        case .notDetected: .pending
        case nil: .working
        }
    }

    private func refresh(for tool: GuestDeveloperTool) -> Refresh {
        let result = report?.results.first { $0.tool == tool && $0.version != nil && $0.failure == nil }
        let finishedJob = report?.phase.isFinished == true ? report?.jobID : nil
        return Refresh(session: session, result: result, finishedJob: finishedJob)
    }
}

struct GuestInstallerSheet: View {
    let controller: GuestInstallerController
    let session: GuestShutdown.Session
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String?
    @State private var product: GuestDeveloperTool? = .codex
    @State private var source = GuestInstallerPicker.Source.library
    @State private var latestCompatible = false
    @State private var replacement: UUID?
    @State private var prerequisite: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Install Software").font(.title2.bold())
            if let product, let installed = controller.observations.status(for: product, session: session) {
                Text("\(product.title) · \(installed.summary)")
            }
            GuestInstallerPicker(
                items: controller.items, product: $product, selection: $selection, source: $source,
                latestCompatible: $latestCompatible, queue: controller.queue, replacement: $replacement
            )
            .disabled(controller.editingQueue)
            if let queue = controller.queue {
                if source == .download {
                    GuestCodexChoices(
                        offers: controller.offers, installed: controller.items, queue: queue, offlineGuest: true,
                        browse: { version in
                            Task { await controller.browseCodex(version: version, session: session) }
                        },
                        select: { offer, latest, reapprove in
                            Task {
                                let edit: GuestInstallationQueue.Edit =
                                    reapprove.map { .approveDownload($0, offer) }
                                    ?? .downloadCodex(offer, latest: latest, after: prerequisite)
                                await controller.editQueue(edit, session: session)
                            }
                        })
                } else if source == .library, product == .codex, selection != nil, replacement == nil {
                    Picker("Version", selection: $latestCompatible) {
                        Text("Selected Version").tag(false)
                        Text("Latest Compatible in Library").tag(true)
                    }
                }
                if replacement == nil {
                    GuestInstallationPrerequisitePicker(queue: queue, selected: $prerequisite)
                }
                ScrollView {
                    GuestInstallationQueueView(queue: queue) { edit in
                        Task { await controller.editQueue(edit, session: session) }
                    }
                }
                .frame(maxHeight: 240)
            }
            if let message = controller.message { Text(message) }
            if let problem = controller.problem { Text(problem).foregroundStyle(.red) }
            if controller.queue == nil {
                Text("Reconnect or update Manager to use the installation queue.").foregroundStyle(.secondary)
            }
            HStack {
                Button("Refresh") { Task { await refresh() } }
                    .disabled(controller.busy)
                Spacer()
                Button("Close") { dismiss() }
                if controller.queue != nil, source == .online, let product {
                    Button("Queue Online Installation") {
                        let edit = GuestInstallationQueue.Edit.installOnline(product, after: prerequisite)
                        Task { await controller.editQueue(edit, session: session) }
                    }
                    .keyboardShortcut(.defaultAction)
                }
                if let queue = controller.queue, source == .library,
                    let item = GuestInstallerPicker.selected(in: controller.items, product: product, id: selection)
                {
                    let queued = !queue.canStartNow || prerequisite != nil || controller.busy
                    let action = item.kind == .manual ? "Open in Finder" : "Install"
                    Button(replacement != nil ? "Retry with Selected Installer" : (queued ? "Add to Queue" : action)) {
                        Task {
                            let edit: GuestInstallationQueue.Edit =
                                replacement.map { .replaceInstaller($0, item) }
                                ?? (item.kind == .codex && latestCompatible
                                    ? .latestCodex(after: prerequisite) : .install(item, after: prerequisite))
                            await controller.editQueue(edit, session: session)
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .disabled(controller.editingQueue)
        }
        .padding(24)
        .frame(width: 540)
        .interactiveDismissDisabled(controller.editingQueue)
        .task { await refresh() }
    }

    private func refresh() async {
        await controller.refresh(session: session)
        if !controller.items.contains(where: { $0.id == selection }) {
            selection = controller.items.first(where: { $0.kind.tool == product })?.id
        }
    }
}

struct GuestDeveloperToolSheet: View {
    let tool: GuestDeveloperTool
    let status: GuestToolInstallation?
    let updateStatus: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var installer: GuestDeveloperTool.Installer?
    @State private var choosingInstaller = false
    @State private var openingInstaller = false
    @State private var checkingInstallation = false
    @State private var browsing = false
    @State private var opened = false
    @State private var problem: String?

    var body: some View {
        Group {
            if browsing {
                GuestDeveloperDownloadsView(tool: tool) { browsing = false }
            } else {
                localSetup
            }
        }
        .padding(24)
        .frame(width: 450)
        .disabled(openingInstaller || checkingInstallation)
        .interactiveDismissDisabled(openingInstaller || checkingInstallation)
        .fileImporter(
            isPresented: $choosingInstaller,
            allowedContentTypes: tool.extensions.compactMap { UTType(filenameExtension: $0) }, onCompletion: select)
    }

    private var localSetup: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tool.title).font(.title2.bold())
            Text("Use an Apple installer already in this VM or available on a shared folder.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Choose Installer…") { choosingInstaller = true }
                Button("Browse Apple Downloads…") { browsing = true }
            }
            .fileDropTarget(enabled: !choosingInstaller && !openingInstaller && !checkingInstallation, accept: select)
            .help("Drop a local \(tool.title) installer here.")
            if let installer {
                HStack {
                    Text(installer.url.lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(installer.url.lastPathComponent)
                    Spacer()
                    Button(installer.action) { Task { await open(installer) } }
                }
                if opened {
                    Text(installer.nextStep)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let problem {
                Text(problem)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Text(checkingInstallation ? "Checking…" : (status?.summary ?? "Checking…"))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Check Installation") { Task { await checkInstallation() } }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func select(_ result: Result<URL, any Error>) {
        do {
            installer = try tool.installer(at: result.get())
            opened = false
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func open(_ selected: GuestDeveloperTool.Installer) async {
        guard !openingInstaller else { return }
        openingInstaller = true
        opened = false
        problem = nil
        defer { openingInstaller = false }
        do {
            let file = try tool.installer(at: selected.url)
            if tool == .xcode, try file.url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly == true {
                throw GuestDeveloperToolsError("Copy the archive to Downloads in the guest, then choose that copy.")
            }
            if file.format == "aea", !NSWorkspace.shared.urlsForApplications(toOpen: file.url).contains(file.systemApp)
            {
                throw GuestDeveloperToolsError("Archive Utility on this macOS version cannot open this AEA archive.")
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.allowsRunningApplicationSubstitution = false
            _ = try await NSWorkspace.shared.open(
                [file.url], withApplicationAt: file.systemApp, configuration: configuration)
            opened = true
        } catch {
            problem = error.localizedDescription
        }
    }

    private func checkInstallation() async {
        guard !checkingInstallation else { return }
        checkingInstallation = true
        defer { checkingInstallation = false }
        await updateStatus()
    }
}
