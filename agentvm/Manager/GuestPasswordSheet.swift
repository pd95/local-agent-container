import SwiftUI

struct GuestPasswordSheet: View {
    let name: String
    let account: String
    let submit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Finish Guest Setup").font(.title2.bold())
            Text("Enter the original password for “\(account)” to start “\(name)”.")
                .foregroundStyle(.secondary)
            SecureField("Guest Password", text: $password)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Start VM") {
                    submit(password)
                    password = ""
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(password.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 420)
    }
}
