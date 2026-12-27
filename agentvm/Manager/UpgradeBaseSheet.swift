import SwiftUI

struct UpgradeBaseSheet: View {
    let source: VMRecord
    let library: VMLibrary
    let upgrade: VMBaseUpgrade
    let sourceSupportsGuest: Bool
    let create: (VMBaseRevision, VMCloneOptions) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var targetID: UUID?
    @State private var name: String
    @State private var cpu: String
    @State private var memory: String
    @State private var networkOnStart: Bool
    @State private var sharedFolders: [VMSharedFolder]
    @State private var copyCodex = false
    @State private var creating = false
    @State private var problem: String?

    init(
        source: VMRecord, library: VMLibrary, upgrade: VMBaseUpgrade, name: String, sourceSupportsGuest: Bool,
        create: @escaping (VMBaseRevision, VMCloneOptions) async throws -> Void
    ) {
        self.source = source
        self.library = library
        self.upgrade = upgrade
        self.sourceSupportsGuest = sourceSupportsGuest
        self.create = create
        let defaults = VMCloneOptions(upgrading: source)
        _targetID = State(initialValue: upgrade.targets.first?.id)
        _name = State(initialValue: name)
        _cpu = State(initialValue: String(defaults.cpuCount))
        _memory = State(initialValue: String(defaults.memoryGiB))
        _networkOnStart = State(initialValue: defaults.networkOnStart)
        _sharedFolders = State(initialValue: defaults.sharedFolders)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Upgrade Base").font(.title2.bold())
                Text(source.name).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Form {
                        LabeledContent("Current Base") {
                            baseLabel(upgrade.original).help(baseDetail(upgrade.original))
                        }
                        LabeledContent("New Base") { targetMenu }
                        TextField("Replacement Name", text: $name)
                        VMConfigurationFields(
                            bounds: bounds, cpu: $cpu, memory: $memory, networkOnStart: $networkOnStart)
                    }
                    .formStyle(.columns)
                    .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    VMSharedFoldersEditor(
                        library: library, supported: supportsSharedFolders, folders: $sharedFolders,
                        limitListHeight: false)
                }
                .padding(.horizontal, 2)
            }
            .scrollBounceBehavior(.basedOnSize)
            .disabled(creating)
            VStack(alignment: .leading, spacing: 4) {
                if canCopyCodex {
                    Toggle("Copy Codex data", isOn: $copyCodex).foregroundStyle(.primary)
                }
                if copyCodex && canCopyCodex {
                    Text("Copies the original Codex folder, including any sign-in saved to a file.")
                    Text("The replacement keeps its installed Codex CLI. Other guest data stays in the original.")
                } else {
                    Text("Guest files and settings stay in the original VM.")
                }
                if sharedFolders.contains(where: { !$0.readOnly }) {
                    Text("Changes to Mac folders shared by both VMs are visible in both.")
                }
            }
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if creating {
                VMInlineProgress("Creating replacement…")
            } else if let problem {
                Text(problem).foregroundStyle(.red)
            } else if target == nil {
                Text("Choose a current base revision.").foregroundStyle(.secondary)
            } else if bounds == nil {
                Text("The selected base has unavailable resource limits.").foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create Replacement") { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
            .disabled(creating)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(width: 550, height: 510)
        .interactiveDismissDisabled(creating)
        .onChange(of: targetID) { _, _ in problem = nil }
    }

    private var target: VMBaseRevision? { upgrade.targets.first { $0.id == targetID } }

    private var supportsSharedFolders: Bool? { target?.supportsSharedFolders }

    private var canCopyCodex: Bool {
        sourceSupportsGuest && (target?.guestVersion?.major ?? 0) >= 15
    }

    private var bounds: VMResourceBounds? {
        guard let target else { return nil }
        return try? VMResourceBounds.host(minimum: target.resourceMinimum())
    }

    private var canSubmit: Bool {
        guard !creating, let bounds, let cores = Int(cpu), let gibibytes = Int(memory),
            (try? VMCreation.validatedName(name, requiresName: true)) != nil
        else { return false }
        return bounds.cpuCount.contains(cores) && bounds.memoryGiB.contains(gibibytes)
            && (sharedFolders.isEmpty || supportsSharedFolders == true)
            && VMSharedFolder.nameError(in: sharedFolders) == nil
    }

    private var targetMenu: some View {
        Menu {
            ForEach(upgrade.targets) { base in
                Button {
                    targetID = base.id
                } label: {
                    if targetID == base.id {
                        Label(baseDetail(base), systemImage: "checkmark")
                    } else {
                        Text(baseDetail(base))
                    }
                }
            }
        } label: {
            if let target { baseLabel(target) } else { Text("Select a Base") }
        }
        .menuStyle(.borderedButton)
        .accessibilityLabel("New Base")
        .accessibilityValue(target.map(baseDetail) ?? "Select a Base")
        .help(target.map(baseDetail) ?? "Choose a current base revision.")
    }

    private func baseLabel(_ base: VMBaseRevision) -> some View {
        HStack(spacing: 4) {
            Text(base.name).lineLimit(1)
            Text("· \(base.revisionTitle)").fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(baseDetail(base))
    }

    private func baseDetail(_ base: VMBaseRevision) -> String {
        let system = base.guestSystem.map { "Last observed macOS \($0.summary)" } ?? "Restore Image \(base.release)"
        return "\(base.name) · \(base.revisionTitle) · \(system)"
    }

    private func submit() async {
        guard canSubmit, let target, let cores = Int(cpu), let gibibytes = Int(memory) else { return }
        creating = true
        problem = nil
        defer { creating = false }
        var options = VMCloneOptions(upgrading: source)
        options.name = name
        options.cpuCount = cores
        options.memoryGiB = gibibytes
        options.networkOnStart = networkOnStart
        options.sharedFolders = sharedFolders
        options.copyCodexOnUpgrade = canCopyCodex && copyCodex
        do {
            try await create(target, options)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
