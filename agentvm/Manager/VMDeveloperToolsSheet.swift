import SwiftUI

struct VMDeveloperToolsSheet: View {
    let name: String
    let guest: GuestMacOSVersion
    let submit: (VMInstallerSelection) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft = VMInstallerDraft()
    @State private var preparing = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(guest.major >= 15 ? "Developer Tools" : "Installer Files").font(.title2.bold())
            Text(name).foregroundStyle(.secondary)
            VMInstallerFields(guest: guest, draft: $draft)
            if !draft.selectedTools.isEmpty {
                Text("Approve the macOS administrator prompt inside the VM to install the selected tools.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if preparing { ProgressView("Preparing installers…") }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.selectedTools.isEmpty ? "Start VM" : "Start VM and Install") {
                    Task { await submitSelection() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.isComplete || draft.selection.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 510)
        .disabled(preparing)
        .interactiveDismissDisabled(preparing)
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
