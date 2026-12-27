import SwiftUI

struct RefreshBaseSheet: View {
    let base: VMBaseRevision
    let open: (Bool) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var networkOnStart = true
    @State private var opening = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Refresh “\(base.name)”").font(.title2.bold())
            Text("Make changes in a writable VM, then shut it down to save a new revision.")
                .foregroundStyle(.secondary)
            Picker("Network on Startup", selection: $networkOnStart) {
                Text("Connected").tag(true)
                Text("Disconnected").tag(false)
            }
            .fixedSize()
            .disabled(opening)
            if opening {
                VMInlineProgress("Opening Refresh VM…")
            } else if let problem {
                Text(problem).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Start Refresh VM") { Task { await submit() } }
                    .keyboardShortcut(.defaultAction)
            }
            .disabled(opening)
        }
        .padding(24)
        .frame(width: 420)
        .interactiveDismissDisabled(opening)
    }

    private func submit() async {
        guard !opening else { return }
        opening = true
        problem = nil
        defer { opening = false }
        do {
            try await open(networkOnStart)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
