import SwiftUI

struct GuestPasswordSheet: View {
    let name: String
    let account: String
    let automaticSetup: Bool
    let submit: (String, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var rememberAdministrator = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(automaticSetup ? "Resume Guest Setup" : "Finish Guest Setup").font(.title2.bold())
            Text(
                automaticSetup
                    ? "Enter the original password for “\(account)” to resume setup in “\(name)”."
                    : "Enter the original password for “\(account)” to start “\(name)”."
            )
            .foregroundStyle(.secondary)
            SecureField("Guest Password", text: $password)
            if VMAdministratorKeychain.accessGroup != nil {
                Toggle("Remember guest administrator in Mac Keychain", isOn: $rememberAdministrator)
                    .help("The first save is unverified. Choose Recheck after signing in to the VM.")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(automaticSetup ? "Resume Setup" : "Start VM") {
                    submit(password, rememberAdministrator && VMAdministratorKeychain.accessGroup != nil)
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
