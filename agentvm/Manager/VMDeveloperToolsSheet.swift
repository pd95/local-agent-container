import SwiftUI

struct VMDeveloperToolsSheet: View {
    let name: String
    let guest: GuestMacOSVersion
    let replacement: VMInstallerSelection?
    let savedAdministrator: String?
    let needsAdministratorRecheck: Bool
    let submit: (VMInstallerSelection, Bool) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: VMInstallerDraft
    @State private var preparing = false
    @State private var problem: String?
    @State private var useSavedAdministrator = false

    init(
        name: String, guest: GuestMacOSVersion, replacement: VMInstallerSelection? = nil,
        savedAdministrator: String? = nil, needsAdministratorRecheck: Bool = false,
        submit: @escaping (VMInstallerSelection, Bool) async throws -> Void
    ) {
        self.name = name
        self.guest = guest
        self.replacement = replacement
        self.savedAdministrator = savedAdministrator
        self.needsAdministratorRecheck = needsAdministratorRecheck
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
                if let savedAdministrator, draft.selection.isLocalCLTOnly {
                    Toggle("Use saved administrator for Command Line Tools", isOn: $useSavedAdministrator)
                        .help("Use the saved guest password for \(savedAdministrator) for this installation.")
                } else if needsAdministratorRecheck, draft.selection.isLocalCLTOnly {
                    Text(
                        "To use the saved password, start this VM, sign in and choose Guest Administrator → Recheck. "
                            + "Shut down the VM and reopen Developer Tools after verification."
                    )
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if draft.selection.tools[.xcode] != nil {
                    Text("Approve Xcode installation in the VM’s macOS administrator prompt.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !useSavedAdministrator || !draft.selection.isLocalCLTOnly {
                    Text("If macOS asks, approve the administrator prompt inside the VM.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
        .onChange(of: draft.selection) { useSavedAdministrator = false }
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
            try await submit(draft.selection, useSavedAdministrator && draft.selection.isLocalCLTOnly)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
