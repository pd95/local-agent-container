import SwiftUI

extension GuestXcodeMCP {
    var managerInstallation: String {
        let directory = URL(filePath: developerDirectory)
        let app = directory.deletingLastPathComponent().deletingLastPathComponent()
        let name = app.pathExtension == "app" ? app.lastPathComponent : directory.lastPathComponent
        guard let version else { return name }
        let release = build.map { "\(version) (\($0))" } ?? version
        if developerDirectory == "/Applications/Xcode.app/Contents/Developer" { return release }
        return "\(name) · \(release)"
    }
}

struct VMGuestXcodeMCPRow: View {
    let runtime: VMRuntime
    let boot: VMBoot
    let status: GuestXcodeMCP?
    @State private var change: VMGuestXcodeMCP?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        GridRow {
            Text("Xcode MCP").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        statusText
                        actions
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 5) {
                        statusText
                        actions
                    }
                }
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
            }
        }
        .confirmationDialog(
            "Change Xcode MCP for \(runtime.record.name)?",
            isPresented: Binding(get: { change != nil }, set: { if !$0 { change = nil } }),
            titleVisibility: .visible, presenting: change
        ) { operation in
            let broad = operation.request.change.policy == .allAgents
            Button(broad ? "Allow All Agents" : "Require Approval", role: broad ? .destructive : nil) {
                apply(operation)
            }
            Button("Cancel", role: .cancel) {}
        } message: { operation in
            let details = operation.request.change
            let description =
                details.policy == .allAgents
                ? "Every agent in this guest can open projects without client or workspace approval. This includes "
                    + "writable shared folders. The setting can persist after restart. Check each clone separately."
                : "Require ordinary client and workspace approval in this guest. Existing approvals may remain."
            let account = "Use the saved administrator \(details.administrator)."
            Text("\(details.expected.installation)\n\(account)\n\(description)")
        }
    }

    private var statusText: some View {
        let label: String
        let hint: String
        switch status?.permission {
        case .ordinary:
            label = "Per-agent approval"
            hint = "Open the console and click the hammer in the guest’s menu bar to approve requests."
        case .allAgents:
            label = "All agents preapproved"
            hint = "Every agent in the guest can open projects, including those in writable shares."
        case .disabled:
            label = "Disabled"
            hint = "Enable Xcode MCP to accept requests in this guest."
        case .unsupported:
            label = "Requires Xcode 27 or later"
            hint = "Select a full Xcode installation in the guest."
        case .unavailable, nil:
            label = "Unverified"
            hint = "Check Xcode and AgentVM-Guest in the guest console."
        }
        let activity = status?.serverRunning.map { $0 ? " · Server running" : " · Server stopped" } ?? ""
        return Text(label + activity).help(hint).accessibilityHint(hint)
    }

    @ViewBuilder
    private var actions: some View {
        if busy {
            ProgressView("Checking…").controlSize(.small)
        } else if let status, status.canChange, boot.xcodeMCPControl != nil {
            if status.permission == .allAgents {
                Button("Require Approval…") { prepare(.ordinary) }
            } else {
                HStack {
                    if status.permission == .disabled {
                        Button("Enable…") { prepare(.ordinary) }
                    }
                    Button("Allow All Agents…") { prepare(.allAgents) }
                }
            }
        }
    }

    private func prepare(_ policy: GuestXcodeMCP.Policy) {
        message = nil
        do {
            change = try VMGuestXcodeMCP(runtime: runtime, boot: boot, policy: policy)
        } catch {
            message = error.localizedDescription
        }
    }

    private func apply(_ operation: VMGuestXcodeMCP) {
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await operation.apply()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
