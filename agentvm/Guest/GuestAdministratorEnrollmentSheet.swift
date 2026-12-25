import SwiftUI

struct GuestAdministratorEnrollmentSheet: View {
    let enrollment: GuestAdministratorEnrollment
    var plan: GuestSetupPlan?
    var status: GuestAdministratorVerification.Status?
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(status == nil ? "Save Administrator Password on Mac" : "Update Saved Administrator Password")
                .font(.headline)
            if let username = enrollment.username { LabeledContent("Guest Account", value: username) }
            if canEnterPassword {
                Text(
                    status == nil
                        ? "AgentVM checks the password in this VM, then asks you to approve on your Mac."
                        : "Approve on your Mac to check this password and update the Mac Keychain."
                )
                .foregroundStyle(.secondary)
                SecureField("Guest Password", text: $password)
            }
            if let message { Text(message).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button(canCancel ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(enrollment.phase == .saving)
                if canEnterPassword {
                    Button(status == nil ? "Validate and Request Save" : "Request Update") {
                        if let plan { enrollment.begin(password: password, plan: plan) }
                        if let status { enrollment.requestCheck(status, password: password) }
                        password = ""
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty || enrollment.username == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 355)
        .onDisappear {
            password = ""
            if enrollment.busy { enrollment.cancel() }
        }
    }

    private var canEnterPassword: Bool {
        !enrollment.busy && enrollment.phase != .saved && enrollment.phase != .alreadySaved
    }

    private var canCancel: Bool {
        canEnterPassword || enrollment.phase == .validating || enrollment.phase == .waiting
    }

    private var message: String? {
        switch enrollment.phase {
        case .idle: nil
        case .validating: "Checking the guest password…"
        case .waiting: "Approve this request in the VM console on your Mac."
        case .saving: "Saving to the Mac Keychain…"
        case .saved: "Saved in the Mac Keychain."
        case .verified: "The saved password was verified."
        case .denied: "The Mac declined the request."
        case .expired: "Mac approval expired. Request it again when you’re ready."
        case .alreadySaved: "This VM already has a saved password. Use Update Saved Credentials in Manager."
        case .incorrect: "The guest administrator password is incorrect."
        case .notAdministrator: "Sign in to the VM as an administrator to save its password."
        case .unavailable: "The Mac Keychain or the guest account could not be verified."
        }
    }
}
