import SwiftUI

struct GuestPasswordRequestView: View {
    let controller: GuestPasswordRequestController
    let connected: Bool

    var body: some View {
        switch controller.phase {
        case .waiting:
            HStack {
                ProgressView("On your Mac, click Approve Password Request in this VM’s toolbar.")
                    .controlSize(.small)
                Spacer()
                Button("Cancel", action: controller.cancel)
            }
        case .approved:
            HStack {
                Button("Copy Password", systemImage: "doc.on.doc", action: controller.copy)
                    .disabled(!connected)
                Button("Cancel", action: controller.cancel)
            }
            Text("Copy within 30 seconds.").foregroundStyle(.secondary)
        case .copying:
            ProgressView("Copying password…").controlSize(.small)
        default:
            Button("Request Saved Administrator Password…", systemImage: "key", action: controller.begin)
                .disabled(!connected)
            if let status { Text(status).foregroundStyle(.secondary) }
        }
    }

    private var status: String? {
        switch controller.phase {
        case .complete: "Password copied to this VM’s clipboard. Paste it now."
        case .denied: "The Mac didn’t approve the request."
        case .expired: "The request expired."
        case .unavailable: "No saved password is available for this guest account."
        case .clipboardChanged: "The clipboard changed during the request. Request the password again."
        default: nil
        }
    }
}
