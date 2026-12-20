import SwiftUI

struct VMDeveloperToolsSheet: View {
    let name: String
    let guest: GuestMacOSVersion
    let replacement: VMInstallerSelection?
    let submit: (VMInstallerSelection) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: VMInstallerDraft
    @State private var preparing = false
    @State private var problem: String?

    init(
        name: String, guest: GuestMacOSVersion, replacement: VMInstallerSelection? = nil,
        submit: @escaping (VMInstallerSelection) async throws -> Void
    ) {
        self.name = name
        self.guest = guest
        self.replacement = replacement
        self.submit = submit
        _draft = State(initialValue: VMInstallerDraft(replacement))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(replacement != nil ? "Retry Setup" : (guest.major >= 15 ? "Developer Tools" : "Installer Files"))
                .font(.title2.bold())
            Text(name).foregroundStyle(.secondary)
            VMInstallerFields(guest: guest, draft: $draft, replacement: replacement)
            if conflictingSources {
                Text("Install online tools and the local Homebrew package in separate boots.")
                    .foregroundStyle(.red)
            }
            if !draft.selection.tools.isEmpty {
                Text("Approve the macOS administrator prompt inside the VM to install the selected tools.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if preparing { ProgressView("Preparing installers…") }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(submitTitle) {
                    Task { await submitSelection() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.isComplete || draft.selection.isEmpty || conflictingSources)
            }
        }
        .padding(24)
        .frame(width: 510)
        .disabled(preparing)
        .interactiveDismissDisabled(preparing)
    }

    private var submitTitle: String {
        if replacement != nil { return "Retry on Next Start" }
        if draft.selection.needsNetwork { return "Start Connected and Install" }
        return draft.selectedTools.isEmpty ? "Start VM" : "Start VM and Install"
    }

    private var conflictingSources: Bool {
        replacement == nil && draft.selection.needsOfflineBoot && draft.selection.needsNetwork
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
