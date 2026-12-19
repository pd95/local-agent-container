import SwiftUI

struct CloneVMSheet: View {
    private let sourceName: String
    private let fromVM: Bool
    private let defaults: VMCloneOptions
    private let create: (VMCloneOptions, Bool) async throws -> Void
    private let resources: Result<VMResourceBounds, any Error>
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var name: String
    @State private var nameSelection: TextSelection?
    @State private var cpuCount: String
    @State private var memory: String
    @State private var networkOnStart = false
    @State private var startAfterCloning = true
    @State private var creating = false
    @State private var problem: String?

    init(base: VMBaseRevision, create: @escaping (VMCloneOptions) async throws -> Void) {
        self.init(sourceName: base.name, fromVM: false, defaults: .init(base: base), minimum: base.resourceMinimum) {
            options, _ in try await create(options)
        }
    }

    init(vm: VMRecord, name: String, create: @escaping (VMCloneOptions, Bool) async throws -> Void) {
        var options = VMCloneOptions(vm: vm)
        options.name = name
        self.init(sourceName: vm.name, fromVM: true, defaults: options, minimum: vm.resourceMinimum, create: create)
    }

    private init(
        sourceName: String, fromVM: Bool, defaults: VMCloneOptions, minimum: () throws -> VMResourceMinimum,
        create: @escaping (VMCloneOptions, Bool) async throws -> Void
    ) {
        self.sourceName = sourceName
        self.fromVM = fromVM
        self.defaults = defaults
        self.create = create
        resources = Result { try VMResourceBounds.host(minimum: minimum()) }
        _name = State(initialValue: defaults.name)
        _nameSelection = State(initialValue: TextSelection(range: defaults.name.startIndex..<defaults.name.endIndex))
        _cpuCount = State(initialValue: String(defaults.cpuCount))
        _memory = State(initialValue: String(defaults.memoryGiB))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Clone VM").font(.title2.bold())
                Text("From \(sourceName)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(sourceName)
            }
            Form {
                TextField("Name", text: $name, selection: $nameSelection, prompt: fromVM ? nil : Text("Automatic"))
                    .focused($nameFocused)
                VMResourceField(title: "CPU Cores", bounds: resourceBounds?.cpuCount, text: $cpuCount)
                VMResourceField(title: "Memory (GiB)", bounds: resourceBounds?.memoryGiB, text: $memory)
                Picker("Network on Startup", selection: $networkOnStart) {
                    Text("Disconnected").tag(false)
                    Text("Connected").tag(true)
                }
                if fromVM { Toggle("Start after cloning", isOn: $startAfterCloning) }
            }
            .formStyle(.columns)
            .disabled(creating)
            if fromVM {
                Text("Copies the guest’s files, accounts, and settings, including Remote Login if enabled.")
                    .foregroundStyle(.secondary)
            }
            if creating {
                ProgressView("Cloning VM…")
            } else if case .failure(let error) = resources {
                Text(error.localizedDescription).foregroundStyle(.red)
            } else if let problem {
                Text(problem).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(fromVM && startAfterCloning ? "Clone and Start" : "Clone") { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!resourcesAreValid || (fromVM && name.trimmingCharacters(in: .whitespaces).isEmpty))
            }
            .disabled(creating)
        }
        .padding(24)
        .frame(width: 440)
        .defaultFocus($nameFocused, fromVM)
        .interactiveDismissDisabled(creating)
    }

    private var resourceBounds: VMResourceBounds? { try? resources.get() }

    private var resourcesAreValid: Bool {
        guard let resources = resourceBounds, let cpu = Int(cpuCount), let memory = Int(memory) else { return false }
        return resources.cpuCount.contains(cpu) && resources.memoryGiB.contains(memory)
    }

    private func submit() async {
        guard !creating else { return }
        creating = true
        problem = nil
        defer { creating = false }
        var options = defaults
        options.name = name
        options.cpuCount = Int(cpuCount) ?? 0
        options.memoryGiB = Int(memory) ?? 0
        options.networkOnStart = networkOnStart
        do {
            try resources.get().validate(cpu: options.cpuCount, memory: options.memoryGiB)
            try await create(options, fromVM && startAfterCloning)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
