import SwiftUI

struct SaveVMBaseSheet: View {
    let source: VMRecord
    let save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var saving = false
    @State private var problem: String?

    init(source: VMRecord, save: @escaping (String) async throws -> Void) {
        self.source = source
        self.save = save
        _name = State(initialValue: "\(source.name) Base")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Save as New Base").font(.title2.bold())
            if source.refreshSourceRevisionID == nil {
                Text(
                    "The base captures the guest’s files, accounts, and settings. "
                        + "\(source.name) stays available as a VM."
                )
            } else {
                Text(
                    "Create a separate base at Revision 1. The original base keeps its current revision, "
                        + "and \(source.name) stays available as a VM."
                )
            }
            TextField("Base Name", text: $name)
                .disabled(saving)
            if saving {
                VMInlineProgress("Saving base…")
            } else if let problem {
                Text(problem).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Base") { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(saving)
        }
        .padding(24)
        .frame(width: 420)
        .interactiveDismissDisabled(saving)
    }

    private func submit() async {
        guard !saving else { return }
        saving = true
        problem = nil
        defer { saving = false }
        do {
            try await save(name)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
