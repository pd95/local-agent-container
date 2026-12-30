import SwiftUI

struct GuestDeveloperToolsSection: View {
    let installers: GuestInstallerController
    let session: GuestShutdown.Session?
    let openSoftwareUpdate: () -> Void
    @State private var installingPackage = false
    @State private var recovery: GuestInstallationQueue.Job?

    var body: some View {
        VMStatusSection(title: "Developer Tools") {
            let message = installers.problem ?? installers.pollProblem
            if let problem = message, !installers.showingPicker, !installingPackage {
                Text(problem).foregroundStyle(.red)
            }
            ForEach(GuestDeveloperTool.installationOrder) { tool in
                let status = installers.observations.status(for: tool, session: session)
                let running = installers.queue?.running
                let activeXcode = tool == .xcode && running?.target.tool == .xcode ? running : nil
                let pendingXcode = tool == .xcode && installers.queue?.firstLaunchJob != nil
                VStack(alignment: .leading, spacing: 4) {
                    SetupStatusRow(
                        marker: activeXcode != nil ? .working : (pendingXcode ? .attention : marker(for: status)),
                        title: tool.title,
                        value: activeXcode?.xcodeSetupSummary
                            ?? (pendingXcode ? "First launch pending" : status?.summary ?? "Checking…"))
                }
                .task(id: session) {
                    await installers.check(tool, session: session)
                }
            }
            Button("Install Software…") { installers.showingPicker = true }
                .disabled(session == nil || installers.queue == nil)
            if session == nil { Text("Reconnect Guest to install software.").foregroundStyle(.secondary) }
            if let session, let queue = installers.queue {
                Button("Install Package…") { installingPackage = true }
                    .disabled(installers.packages == nil || installers.editingQueue)
                    .sheet(isPresented: $installingPackage) {
                        if let packages = installers.packages {
                            GuestPackageSheet(queue: queue, snapshot: packages) { query, refresh in
                                let operation = GuestInstallerWire.Operation.homebrewSearch(
                                    query: query, refresh: refresh)
                                let reply = try await GuestInstallerWire.send(operation, session: session)
                                guard case .homebrewSearch(let result, let connected) = reply
                                else { throw GuestDeveloperToolsError("The Homebrew catalog is unavailable.") }
                                return (result, connected)
                            } submit: { edit in
                                try await installers.submitPackage(edit, revision: queue.revision, session: session)
                            }
                        }
                    }
                if let packages = installers.packages {
                    GuestPackageInventoryView(snapshot: packages)
                    Button("Refresh Packages") { installers.refreshInventory() }
                }
                if let active = queue.running, active.package != nil || active.target.tool == .xcode {
                    Text("\(active.target.title) · \(active.title)").foregroundStyle(.secondary)
                }
                GuestInstallationQueueView(
                    queue: queue, openSoftwareUpdate: openSoftwareUpdate,
                    replace: { job in
                        recovery = job
                        installers.showingPicker = true
                    },
                    edit: { edit in
                        Task { await installers.editQueue(edit, session: session) }
                    }
                )
                .disabled(installers.editingQueue)
            }
        }
        .sheet(
            isPresented: Binding(get: { installers.showingPicker }, set: { installers.showingPicker = $0 })
        ) {
            if let session { GuestInstallerSheet(controller: installers, session: session, recovery: recovery) }
        }
        .onChange(of: installers.showingPicker) { _, visible in
            if !visible { recovery = nil }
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
}

struct GuestInstallerSheet: View {
    let controller: GuestInstallerController
    let session: GuestShutdown.Session
    let recovery: GuestInstallationQueue.Job?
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
                latestCompatible: $latestCompatible, queue: controller.queue, replacement: $replacement,
                recovery: recovery, showRecoveryFeedback: controller.showingPicker && !controller.editingQueue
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
                } else if recovery == nil, source == .library, product == .codex, selection != nil, replacement == nil {
                    Picker("Version", selection: $latestCompatible) {
                        Text("Selected Version").tag(false)
                        Text("Latest Compatible in Library").tag(true)
                    }
                }
                if replacement == nil, recovery == nil {
                    GuestInstallationPrerequisitePicker(queue: queue, selected: $prerequisite)
                }
                if recovery == nil {
                    ScrollView {
                        GuestInstallationQueueView(queue: queue) { edit in
                            Task { await controller.editQueue(edit, session: session) }
                        }
                    }
                    .frame(maxHeight: 240)
                }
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
                    let retry = recovery?.id ?? replacement
                    Button(retry != nil ? "Retry with Selected Installer" : (queued ? "Add to Queue" : action)) {
                        Task {
                            let edit: GuestInstallationQueue.Edit =
                                retry.map { .replaceInstaller($0, item) }
                                ?? (item.kind == .codex && latestCompatible
                                    ? .latestCodex(after: prerequisite) : .install(item, after: prerequisite))
                            await controller.editQueue(edit, session: session, revision: queue.revision)
                        }
                    }
                    .disabled(recovery.map { !queue.canReplace($0, with: item) } ?? false)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .disabled(controller.editingQueue)
        }
        .padding(24)
        .frame(width: 540)
        .interactiveDismissDisabled(controller.editingQueue)
        .task {
            if let recovery { product = recovery.media?.kind.tool }
            await refresh()
        }
    }

    private func refresh() async {
        await controller.refresh(session: session)
        if !controller.items.contains(where: { $0.id == selection }) {
            selection = recovery == nil ? controller.items.first(where: { $0.kind.tool == product })?.id : nil
        }
    }
}
