import SwiftUI

struct VMAdditionalFilesSheet: View {
    let name: String
    let replacement: VMInstallerSelection?
    let submit: (VMInstallerSelection) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: VMInstallerDraft
    @State private var preparing = false
    @State private var problem: String?

    init(
        name: String, replacement: VMInstallerSelection? = nil,
        submit: @escaping (VMInstallerSelection) async throws -> Void
    ) {
        self.name = name
        self.replacement = replacement
        self.submit = submit
        _draft = State(initialValue: VMInstallerDraft(replacement))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(replacement != nil ? "Retry Additional Files" : "Share Additional Files")
                .font(.title2.bold())
            Text(name).foregroundStyle(.secondary)
            VMInstallerFields(draft: $draft, replacement: replacement)
            if preparing { VMInlineProgress("Preparing files…") }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(submitTitle) {
                    Task { await submitSelection() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.selection.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 510)
        .disabled(preparing)
        .interactiveDismissDisabled(preparing)
    }

    private var submitTitle: String {
        replacement != nil ? "Retry on Next Start" : "Start VM"
    }

    private func submitSelection() async {
        guard !preparing else { return }
        preparing = true
        problem = nil
        defer { preparing = false }
        do {
            try await submit(draft.selection)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
