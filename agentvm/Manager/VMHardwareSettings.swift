import SwiftUI

struct VMResourceValues: View {
    private struct Presentation: Identifiable {
        let id = UUID()
        let record: VMRecord
        let field: VMHardwareSettings.Field
    }

    let record: VMRecord
    let editable: Bool
    let save: (VMRecord, Int, Int) throws -> Void

    @State private var presentation: Presentation?

    var body: some View {
        HStack(spacing: 4) {
            value("\(record.cpuCount) vCPUs", editing: .cpu)
            Text("·").foregroundStyle(.secondary)
            value("\(record.memoryGiB) GiB RAM", editing: .memory)
        }
        .popover(item: $presentation, arrowEdge: .bottom) { target in
            VMHardwareSettings(record: target.record, field: target.field, save: save)
        }
        .onChange(of: editable) { _, editable in
            if !editable { presentation = nil }
        }
    }

    @ViewBuilder private func value(_ label: String, editing field: VMHardwareSettings.Field) -> some View {
        if editable {
            Button(label) { presentation = Presentation(record: record, field: field) }
                .buttonStyle(.link)
                .accessibilityLabel("Edit \(field.title), \(label)")
                .help("Hardware Settings")
        } else {
            Text(label)
        }
    }
}

struct VMHardwareSettings: View {
    enum Field: String, Identifiable {
        case cpu, memory

        var id: Self { self }
        var title: String { self == .cpu ? "CPU Cores" : "Memory" }
    }

    let record: VMRecord
    let field: Field
    let save: (VMRecord, Int, Int) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var cpu: String
    @State private var memory: String
    @State private var problem: String?

    private let bounds: VMResourceBounds?

    init(record: VMRecord, field: Field, save: @escaping (VMRecord, Int, Int) throws -> Void) {
        self.record = record
        self.field = field
        self.save = save
        _cpu = State(initialValue: String(record.cpuCount))
        _memory = State(initialValue: String(record.memoryGiB))
        bounds = try? VMResourceBounds.host(minimum: record.resourceMinimum())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Hardware Settings").font(.headline)
            Form {
                VMResourceField(
                    title: "CPU Cores", bounds: bounds?.cpuCount, text: $cpu, initiallyFocused: field == .cpu)
                VMResourceField(
                    title: "Memory (GiB)", bounds: bounds?.memoryGiB, text: $memory, initiallyFocused: field == .memory)
            }
            .formStyle(.columns)
            if bounds == nil || problem != nil {
                Text(problem ?? "This Mac cannot provide the required resources for this VM.")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: saveResources)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(16)
        .frame(width: 310)
    }

    private var canSave: Bool {
        guard let bounds, let cpuCount = Int(cpu), let memoryGiB = Int(memory) else { return false }
        return bounds.cpuCount.contains(cpuCount) && bounds.memoryGiB.contains(memoryGiB)
    }

    private func saveResources() {
        guard let cpuCount = Int(cpu), let memoryGiB = Int(memory) else { return }
        do {
            try save(record, cpuCount, memoryGiB)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
