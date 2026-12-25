import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VMSoftwareInventoryView: View {
    let inventory: GuestSoftwareInventory?
    var target: (VMRuntime, VMBoot)?
    var snapshot = false
    @State private var problem: String?

    var body: some View {
        DisclosureGroup("Installed Software") {
            VStack(alignment: .leading, spacing: 8) {
                if let inventory {
                    let date = inventory.observedAt.formatted(date: .abbreviated, time: .shortened)
                    Text("\(snapshot ? "Snapshot" : "Last checked") · \(date)").foregroundStyle(.secondary)
                    if inventory.entries.isEmpty { Text("No additional software detected.") }
                    ForEach(inventory.entries) { item in
                        HStack {
                            Text(item.name).help(item.id)
                            Spacer()
                            Text(item.version ?? "Version unknown").foregroundStyle(.secondary)
                            if item.managed == true { Text("Installed by AgentVM").foregroundStyle(.secondary) }
                        }
                    }
                } else {
                    Text("Inventory unavailable").foregroundStyle(.secondary)
                }
                if let (runtime, boot) = target, boot.liveGuestBuild()?.supportsInstallers == true {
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
                }
                if let problem = problem ?? target?.1.inventoryProblem { Text(problem).foregroundStyle(.red) }
            }
            .padding(.top, 6)
        }
    }
}

struct VMInstallerLibrarySheet: View {
    let library: VMLibrary
    var target: (VMRecord, VMBoot)?
    @Environment(\.dismiss) private var dismiss
    @State private var items: [GuestInstallerItem] = []
    @State private var selected: String?
    @State private var queue: GuestInstallationQueue?
    @State private var prerequisite: UUID?
    @State private var choosing = false
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(target.map { "Install Software on \($0.0.name)" } ?? "Installer Library").font(.title2.bold())
            if let (record, _) = target, items.first(where: { $0.id == selected })?.kind == .codex {
                let inventory = GuestSoftwareInventory.read(from: library.instance(record.id))
                if let codex = inventory?.entries.first(where: { $0.id == GuestDeveloperTool.codex.rawValue }) {
                    Text("Installed Codex CLI · \(codex.version ?? "Version unknown")")
                }
            }
            Text("Every VM in this library can request these installers. Only the chosen item is shared.")
                .foregroundStyle(.secondary)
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
            if let queue { GuestInstallationPrerequisitePicker(queue: queue, selected: $prerequisite) }
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Button("Import…") { choosing = true }
                Button("Show in Finder") { reveal() }
                Button("Refresh") { Task { await refresh() } }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Close") { dismiss() }
                if let (record, boot) = target, let item = items.first(where: { $0.id == selected }) {
                    let queued = queue?.canStartNow == false || prerequisite != nil
                    let action = item.kind == .manual ? "Open in Guest" : "Install"
                    Button(queued ? "Add to Queue" : action) {
                        Task { await install(item, record: record, boot: boot) }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 600)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.item]) { result in
            do {
                let url = try result.get()
                Task { await refresh(importing: url) }
            } catch {
                problem = error.localizedDescription
            }
        }
        .task { await refresh() }
    }

    private func refresh(importing source: URL? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        problem = nil
        let store = VMInstallerLibrary(library: library)
        do {
            if let (record, boot) = target, boot.guestBuild?.supportsQueue == true {
                queue = try VMInstallationQueueStore(library: library, vm: record.id).read()
            }
            let result = try await Task.detached(priority: .utility) {
                let imported = try source.map { try store.importInstaller($0) }
                return (try store.catalog(), imported?.id)
            }.value
            items = result.0
            selected = result.1 ?? items.first?.id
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

    private func install(_ item: GuestInstallerItem, record: VMRecord, boot: VMBoot) async {
        busy = true
        defer { busy = false }
        do {
            let runtime = VMRuntime(library: library, record: record)
            if let queue {
                try await runtime.editQueue(.add(item, after: prerequisite), revision: queue.revision, boot: boot)
            } else {
                try await runtime.install(item, boot: boot)
            }
            dismiss()
        } catch {
            problem = error.localizedDescription
            if queue != nil { queue = try? VMInstallationQueueStore(library: library, vm: record.id).read() }
        }
    }
}

struct VMInstallationQueueView: View {
    let runtime: VMRuntime
    let boot: VMBoot?
    @State private var queue: GuestInstallationQueue?
    @State private var problem: String?
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading) {
            if let queue {
                GuestInstallationQueueView(queue: queue) { edit in
                    guard let boot else { return }
                    Task {
                        editing = true
                        defer { editing = false }
                        do {
                            try await runtime.editQueue(edit, revision: queue.revision, boot: boot)
                            problem = nil
                            self.queue = try runtime.installationQueue.read()
                        } catch {
                            problem = error.localizedDescription
                        }
                    }
                }
                .disabled(editing || boot?.liveGuestBuild()?.supportsQueue != true)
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
