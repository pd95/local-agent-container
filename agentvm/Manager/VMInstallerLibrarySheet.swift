import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VMSoftwareInventoryView: View {
    let inventory: GuestSoftwareInventory?
    var target: (VMRuntime, VMBoot)?
    var snapshot = false
    @State private var problem: String?
    @State private var reviewing = false

    var body: some View {
        DisclosureGroup("Installed Software") {
            VStack(alignment: .leading, spacing: 8) {
                if let inventory {
                    let date = inventory.observedAt.formatted(date: .abbreviated, time: .shortened)
                    Text("\(snapshot ? "Snapshot" : "Last checked") · \(date)").foregroundStyle(.secondary)
                    if inventory.entries.isEmpty && inventory.packagesObservedAt == nil {
                        Text("No additional software detected.")
                    }
                    ForEach(inventory.entries) { item in
                        HStack {
                            Text(item.name).help(item.id)
                            Spacer()
                            Text(item.version ?? "Version unknown").foregroundStyle(.secondary)
                            if item.managed == true { Text("Installed by AgentVM").foregroundStyle(.secondary) }
                        }
                    }
                    if let packages = inventory.packages {
                        if let observed = inventory.packagesObservedAt {
                            let checked = observed.formatted(date: .abbreviated, time: .shortened)
                            Text("Packages checked · \(checked)").foregroundStyle(.secondary)
                        }
                        GuestPackageInventoryView(snapshot: packages)
                    }
                } else {
                    Text("Inventory unavailable").foregroundStyle(.secondary)
                }
                if let (runtime, boot) = target, boot.liveGuestBuild()?.supportsInstallers == true {
                    HStack {
                        Button("Refresh") {
                            Task {
                                do {
                                    try await runtime.refreshInventory(boot: boot)
                                    problem = nil
                                } catch {
                                    problem = error.localizedDescription
                                }
                            }
                        }
                        if boot.liveGuestBuild()?.supportsSoftwareUpdates == true {
                            Button("Check for Updates…") { reviewing = true }
                                .sheet(isPresented: $reviewing) {
                                    VMSoftwareUpdateSheet(runtime: runtime, boot: boot)
                                }
                        } else {
                            Text("Choose Update Guest… to check for software updates.").foregroundStyle(.secondary)
                        }
                    }
                }
                if let problem = problem ?? target?.1.inventoryProblem { Text(problem).foregroundStyle(.red) }
            }
            .padding(.top, 6)
        }
    }
}

struct VMInstallerLibrarySheet: View {
    let library: VMLibrary
    var target: (VMRecord, VMBoot?)?
    var draft: Binding<GuestInstallationQueue>?
    var recovery: GuestInstallationQueue.Job?
    private var selectingSoftware: Bool { target != nil || draft != nil }
    @Environment(\.dismiss) private var dismiss
    @State private var items: [GuestInstallerItem] = []
    @State private var offers: [GuestCodexOffer] = []
    @State private var download: Task<Void, Never>?
    @State private var downloadProgress: VMRestoreImageDownload.Progress?
    @State private var selected: String?
    @State private var product: GuestDeveloperTool? = .codex
    @State private var source = GuestInstallerPicker.Source.library
    @State private var connected = false
    @State private var guestCommands = false
    @State private var queue: GuestInstallationQueue?
    @State private var prerequisite: UUID?
    @State private var startNow = false
    @State private var shutDownWhenFinished = false
    @State private var latestCompatible = false
    @State private var replacement: UUID?
    @State private var choosing = false
    @State private var managingStorage = false
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let title = draft == nil ? "Installer Library" : "Install Software"
            Text(target.map { "Install Software on \($0.0.name)" } ?? title).font(.title2.bold())
            if let (record, _) = target, let product {
                let inventory = GuestSoftwareInventory.read(from: library.instance(record.id))
                if let observed = inventory?.entries.first(where: { $0.id == product.rawValue }) {
                    Text("Last observed \(product.title) · \(observed.version ?? "Version unknown")")
                }
            }
            Text("Every VM in this library can request these installers. Only the chosen item is shared.")
                .foregroundStyle(.secondary)
            if selectingSoftware {
                GuestInstallerPicker(
                    items: items, product: $product, selection: $selected, source: $source,
                    latestCompatible: $latestCompatible, queue: queue, replacement: $replacement, recovery: recovery)
            } else {
                if items.isEmpty && !busy {
                    Text("Import an installer or copy it into the Software folder in Finder.")
                }
                List(items, selection: $selected) { item in
                    VStack(alignment: .leading) {
                        Text(item.label)
                        Text("\(item.name) · \(item.id.prefix(6))").foregroundStyle(.secondary)
                    }
                    .tag(item.id)
                }
                .frame(height: 210)
            }
            if !selectingSoftware || (queue != nil && source == .download) {
                GuestCodexChoices(
                    offers: offers, installed: items, queue: queue, offlineGuest: selectingSoftware,
                    browse: { version in Task { await browseCodex(version) } },
                    select: { offer, latest, reapprove in
                        download = Task { await downloadCodex(offer, latest: latest, reapprove: reapprove) }
                    })
            }
            if let queue, replacement == nil, recovery == nil {
                GuestInstallationPrerequisitePicker(queue: queue, selected: $prerequisite)
                if source == .library && product == .codex && selected != nil {
                    versionOptions
                }
                if target != nil && target?.1 == nil {
                    schedulingOptions(queue)
                }
            }
            if let (_, boot) = target, let boot, product == .xcode, boot.liveGuestBuild()?.supportsXcodeSetup != true {
                Text("Update Guest before installing Xcode.").foregroundStyle(.secondary)
            }
            if let problem { Text(problem).foregroundStyle(.red) }
            if let downloadProgress, let expected = downloadProgress.expected {
                ProgressView(value: Double(downloadProgress.received), total: Double(expected))
            }
            HStack {
                if source == .library { Button("Import…") { choosing = true } }
                Button("Show in Finder") { reveal() }
                if !selectingSoftware {
                    Button("Manage Storage…") { managingStorage = true }
                }
                Button("Refresh") { Task { await refresh() } }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Close") { dismiss() }
                if selectingSoftware, source == .online, let product {
                    Button(startNow ? "Start VM and Install Now" : "Queue Online Installation") {
                        Task { await submit(.installOnline(product, after: prerequisite)) }
                    }
                    .disabled(queue == nil || (startNow && !connected))
                    .keyboardShortcut(.defaultAction)
                }
                if selectingSoftware, source == .library,
                    let item = GuestInstallerPicker.selected(in: items, product: product, id: selected)
                {
                    let retry = recovery?.id ?? replacement
                    Button(retry != nil ? "Retry with Selected Installer" : installTitle(item, boot: target?.1)) {
                        let edit: GuestInstallationQueue.Edit =
                            retry.map { .replaceInstaller($0, item) }
                            ?? (item.kind == .codex && latestCompatible
                                ? .latestCodex(after: prerequisite) : .install(item, after: prerequisite))
                        Task { await submit(edit) }
                    }
                    .disabled(
                        queue == nil || (recovery.map { queue?.canReplace($0, with: item) != true } ?? false)
                            || (item.kind == .xcode && target?.1 != nil
                                && target?.1?.liveGuestBuild()?.supportsXcodeSetup != true)
                    )
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 600)
        .disabled(busy)
        .overlay(alignment: .bottomTrailing) {
            if let download {
                Button("Cancel Download") { download.cancel() }
                    .padding(16)
            }
        }
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $managingStorage, onDismiss: { Task { await refresh() } }) {
            VMInstallerStorageSheet(catalog: VMInstallerLibrary(library: library))
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.item]) { result in
            do {
                let url = try result.get()
                Task { await refresh(importing: url) }
            } catch {
                problem = error.localizedDescription
            }
        }
        .task {
            if let recovery { product = recovery.media?.kind.tool }
            if let (record, _) = target {
                connected = record.connectsNetworkOnStart
                guestCommands = record.allowsGuestCommandsOnStart
            }
            await refresh()
        }
    }

    private func browseCodex(_ version: String?) async {
        busy = true
        defer { busy = false }
        do {
            offers = try await VMCodexReleases.fetch(exact: version)
            problem = nil
        } catch {
            offers = []
            problem = error.localizedDescription
        }
    }

    private func downloadCodex(_ offer: GuestCodexOffer, latest: Bool, reapprove: UUID?) async {
        busy = true
        defer {
            busy = false
            download = nil
            downloadProgress = nil
        }
        do {
            if selectingSoftware {
                let edit: GuestInstallationQueue.Edit =
                    reapprove.map { .approveDownload($0, offer) }
                    ?? .downloadCodex(offer, latest: latest, after: prerequisite)
                try await enqueue(edit, start: startNow && reapprove == nil)
            } else {
                let store = VMInstallerLibrary(library: library)
                let item = try await VMCodexDownload(catalog: store).fetch(offer) { progress in
                    downloadProgress = progress
                }
                items = try await Task.detached(priority: .utility) { try store.catalog() }.value
                selected = item.id
            }
            problem = nil
        } catch is CancellationError {
            problem = "Download canceled."
        } catch {
            problem = error.localizedDescription
        }
    }

    @ViewBuilder private var versionOptions: some View {
        Picker("Version", selection: $latestCompatible) {
            Text("Latest Compatible").tag(true)
            Text("Selected Version").tag(false)
        }
        if latestCompatible {
            Text("Guest will use the newest compatible Codex package in this library when the job starts.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func schedulingOptions(_ queue: GuestInstallationQueue) -> some View {
        Picker("When", selection: $startNow) {
            Text("Install on Next Startup").tag(false)
            Text("Start VM and Install Now").tag(true)
                .disabled(!queue.canStartNow || prerequisite != nil)
        }
        if startNow {
            VMStartupNetworkPicker(isConnected: $connected)
            if source == .online && !connected {
                Text("Choose Connected for this start or schedule for a later connected boot.")
                    .foregroundStyle(.secondary)
            }
            Toggle("Allow Guest Commands for this start", isOn: $guestCommands)
            Toggle("Shut Down When Finished", isOn: $shutDownWhenFinished)
                .disabled(guestCommands)
                .onChange(of: guestCommands) {
                    if guestCommands { shutDownWhenFinished = false }
                }
            if guestCommands {
                Text("Disable Guest Commands for this start to shut down automatically.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Installation waits for Guest to connect. A paused queue stays paused.")
                .foregroundStyle(.secondary)
        }
    }

    private func installTitle(_ item: GuestInstallerItem, boot: VMBoot?) -> String {
        if draft != nil { return "Add to Queue" }
        guard boot != nil else { return startNow ? "Start VM and Install Now" : "Install on Next Startup" }
        if queue?.canStartNow == false || prerequisite != nil { return "Add to Queue" }
        return item.kind == .manual ? "Open in Guest" : "Install"
    }

    private func refresh(importing source: URL? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        problem = nil
        let store = VMInstallerLibrary(library: library)
        do {
            if let draft {
                queue = draft.wrappedValue
            } else if let (record, boot) = target {
                guard boot == nil || boot?.liveGuestBuild()?.supportsQueue == true else {
                    queue = nil
                    throw AgentVMError("Reconnect or update Guest to use the installation queue.")
                }
                queue = try VMInstallationQueueStore(library: library, vm: record.id).read()
            }
            let tool = selectingSoftware ? product : nil
            let result = try await Task.detached(priority: .utility) {
                let imported = try source.map { try store.importInstaller($0, tool: tool) }
                return (try store.catalog(), imported)
            }.value
            items = result.0
            if let imported = result.1 {
                if selectingSoftware {
                    if recovery == nil { product = imported.kind.tool }
                    latestCompatible = false
                }
                selected = imported.id
            } else if !items.contains(where: { $0.id == selected }) {
                if recovery != nil {
                    selected = nil
                } else {
                    selected = selectingSoftware ? items.first(where: { $0.kind.tool == product })?.id : items.first?.id
                }
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func reveal() {
        let store = VMInstallerLibrary(library: library)
        do {
            try store.prepare()
            NSWorkspace.shared.open(store.directory)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func submit(_ edit: GuestInstallationQueue.Edit) async {
        busy = true
        defer { busy = false }
        do {
            try await enqueue(edit, start: startNow && replacement == nil)
        } catch {
            problem = error.localizedDescription
            if let (record, _) = target {
                queue = try? VMInstallationQueueStore(library: library, vm: record.id).read()
            }
        }
    }

    private func enqueue(_ edit: GuestInstallationQueue.Edit, start: Bool) async throws {
        guard let queue else { throw AgentVMError("Refresh the installation queue and try again.") }
        if let draft {
            var updated = draft.wrappedValue
            try updated.edit(edit, revision: queue.revision)
            draft.wrappedValue = updated
        } else if let (record, boot) = target {
            let runtime = VMRuntime(library: library, record: record)
            if let boot {
                try await runtime.editQueue(edit, revision: queue.revision, boot: boot)
            } else if start {
                let scheduled = VMRuntime.ScheduledInstallation(
                    edit: edit, revision: queue.revision, shutDownWhenFinished: shutDownWhenFinished)
                try await runtime.start(
                    showConsole: false, offline: !connected, guestCommands: guestCommands, scheduled: scheduled)
            } else {
                try runtime.editStoppedQueue(edit, revision: queue.revision)
            }
        }
        dismiss()
    }
}

struct VMInstallationQueueView: View {
    let runtime: VMRuntime
    let boot: VMBoot?
    @State private var queue: GuestInstallationQueue?
    @State private var problem: String?
    @State private var editing = false
    @State private var installingPackage = false
    @State private var recovery: GuestInstallationQueue.Job?

    var body: some View {
        VStack(alignment: .leading) {
            if let queue {
                if let boot, boot.liveGuestBuild()?.supportsPackages == true, boot.guestUpdateControl != nil {
                    let packages = GuestSoftwareInventory.read(from: runtime.directory)?.packages
                    Button("Install Package…") { installingPackage = true }
                        .disabled(packages == nil || editing || boot.guestUpdate?.pending == true)
                        .sheet(isPresented: $installingPackage) {
                            if let packages {
                                GuestPackageSheet(queue: queue, snapshot: packages, offline: !boot.networkConnected) {
                                    query, refresh in
                                    try await runtime.searchHomebrew(query, refresh: refresh, boot: boot)
                                } submit: { edit in
                                    try await runtime.editQueue(edit, revision: queue.revision, boot: boot)
                                    self.queue = try runtime.installationQueue.read()
                                }
                            }
                        }
                }
                GuestInstallationQueueView(queue: queue, stopped: boot == nil, replace: { recovery = $0 }) { edit in
                    Task {
                        editing = true
                        defer { editing = false }
                        do {
                            if let boot {
                                try await runtime.editQueue(edit, revision: queue.revision, boot: boot)
                            } else {
                                try runtime.editStoppedQueue(edit, revision: queue.revision)
                            }
                            problem = nil
                            self.queue = try runtime.installationQueue.read()
                        } catch {
                            problem = error.localizedDescription
                        }
                    }
                }
                .disabled(editing || (boot != nil && boot?.liveGuestBuild()?.supportsQueue != true))
                .sheet(item: $recovery) { job in
                    VMInstallerLibrarySheet(library: runtime.library, target: (runtime.record, boot), recovery: job)
                }
            }
            if let problem { Text(problem).foregroundStyle(.red) }
        }
        .task(id: runtime.record.id) {
            while !Task.isCancelled {
                do {
                    let state = try runtime.installationQueue.read()
                    if state != queue { queue = state }
                } catch {
                    problem = error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
