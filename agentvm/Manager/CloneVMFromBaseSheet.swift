import SwiftUI

struct CloneVMFromBaseSheet: View {
    let base: VMBaseRevision
    let create: (VMCloneOptions) async throws -> Void
    private let resources: Result<VMResourceBounds, any Error>
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var cpuCount: String
    @State private var memory: String
    @State private var networkOnStart = false
    @State private var creating = false
    @State private var problem: String?

    init(base: VMBaseRevision, create: @escaping (VMCloneOptions) async throws -> Void) {
        self.base = base
        self.create = create
        resources = Result { try VMResourceBounds.host(minimum: base.resourceMinimum()) }
        _cpuCount = State(initialValue: String(base.cpuCount))
        _memory = State(initialValue: String(base.memoryGiB))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New VM from Base").font(.title2.bold())
            Form {
                Section("Base") {
                    LabeledContent("Name", value: base.name)
                    LabeledContent("macOS", value: base.release)
                    LabeledContent("Disk Capacity", value: "\(base.diskGiB) GiB")
                }
                Section("Virtual Machine") {
                    TextField("Name", text: $name, prompt: Text("Automatic"))
                    VMResourceField(title: "CPU Cores", bounds: resourceBounds?.cpuCount, text: $cpuCount)
                    VMResourceField(title: "Memory (GiB)", bounds: resourceBounds?.memoryGiB, text: $memory)
                    Picker("Network on Startup", selection: $networkOnStart) {
                        Text("Disconnected").tag(false)
                        Text("Connected").tag(true)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(creating)
            if creating {
                ProgressView("Creating VM…")
            } else if case .failure(let error) = resources {
                Text(error.localizedDescription).foregroundStyle(.red)
            } else if let problem {
                Text(problem).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create VM") { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!resourcesAreValid)
            }
            .disabled(creating)
        }
        .padding(24)
        .frame(width: 440)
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
        var options = VMCloneOptions(base: base)
        options.name = name
        options.cpuCount = Int(cpuCount) ?? 0
        options.memoryGiB = Int(memory) ?? 0
        options.networkOnStart = networkOnStart
        do {
            try resources.get().validate(cpu: options.cpuCount, memory: options.memoryGiB)
            try await create(options)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
