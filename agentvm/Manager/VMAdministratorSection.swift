import AppKit
import SwiftUI

struct VMAdministratorSection: View {
    let subject: VMAdministratorKeychain.Subject
    let library: VMLibrary
    let revision: Int

    private enum Action: String {
        case save, show
    }

    private struct Request: Identifiable {
        let action: Action
        let target: VMAdministratorKeychain.Target

        var id: String { action.rawValue }
    }

    @State private var request: Request?
    @State private var username: String?
    @State private var status: String?
    @State private var notice: String?
    @State private var forgetTarget: VMAdministratorKeychain.Target?

    var body: some View {
        LabeledContent("Guest Administrator") {
            if let status {
                Button(status, action: refresh).buttonStyle(.link)
                    .help(notice ?? status)
            } else {
                Menu(username.map { "\($0) · Saved in Mac Keychain" } ?? "Not Saved") {
                    Button(username == nil ? "Remember…" : "Update Saved Credentials…") { open(.save) }
                    if username != nil {
                        Button("Show Password…") { open(.show) }
                        Button("Forget Saved Credentials…", role: .destructive) {
                            do {
                                forgetTarget = try subject.target(in: library)
                            } catch {
                                notice = error.localizedDescription
                            }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .task(id: revision) { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
        .sheet(item: $request, onDismiss: refresh) { request in
            switch request.action {
            case .save:
                VMAdministratorForm(name: subject.name, username: username ?? subject.suggestedUsername) { entry in
                    try subject.save(entry, in: library, expectedTarget: request.target)
                }
            case .show:
                VMAdministratorDisclosure(name: subject.name) {
                    guard try await VMAdministratorKeychain.approveDisclosure(for: subject.name) else { return nil }
                    try Task.checkCancellation()
                    guard let entry = try checkedStore(request.target).read() else {
                        throw VMAdministratorKeychain.Failure.missing
                    }
                    return entry
                }
            }
        }
        .confirmationDialog(
            "Forget saved credentials?",
            isPresented: Binding(get: { forgetTarget != nil }, set: { if !$0 { forgetTarget = nil } }),
            titleVisibility: .visible, presenting: forgetTarget
        ) { target in
            Button("Forget", role: .destructive) {
                do {
                    try checkedStore(target).forget()
                    refresh()
                } catch {
                    notice = error.localizedDescription
                }
            }
        } message: { _ in
            Text("This removes the saved entry for \(subject.name) from this Mac. The guest password stays the same.")
        }
        .alert(
            "Guest Administrator",
            isPresented: Binding(get: { notice != nil && status == nil }, set: { if !$0 { notice = nil } })
        ) {
            Button("OK", role: .cancel) { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    private func open(_ action: Action) {
        do {
            request = Request(action: action, target: try subject.target(in: library))
        } catch {
            notice = error.localizedDescription
        }
    }

    private func checkedStore(_ target: VMAdministratorKeychain.Target) throws -> VMAdministratorKeychain {
        guard try subject.target(in: library) == target else { throw VMAdministratorKeychain.Failure.changed }
        return VMAdministratorKeychain(target: target)
    }

    private func refresh() {
        do {
            username = try VMAdministratorKeychain(target: subject.target(in: library)).savedUsername()
            status = nil
            notice = nil
        } catch {
            username = nil
            status = "Keychain Unavailable"
            notice = error.localizedDescription
        }
    }
}

private struct VMAdministratorForm: View {
    let name: String
    let submit: (VMAdministratorKeychain.Credential) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var username: String
    @State private var password = ""
    @State private var notice: String?

    init(name: String, username: String, submit: @escaping (VMAdministratorKeychain.Credential) throws -> Void) {
        self.name = name
        _username = State(initialValue: username)
        self.submit = submit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Guest Administrator").font(.title2.bold())
            Text(name).foregroundStyle(.secondary)
            Form {
                TextField("Account Name", text: $username).autocorrectionDisabled()
                SecureField("Guest Password", text: $password)
            }
            .formStyle(.columns)
            Text("Save the current guest password in the Mac Keychain.").foregroundStyle(.secondary)
            if let notice { Text(notice).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(username.isEmpty || password.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 420)
        .onDisappear { password = "" }
    }

    private func save() {
        do {
            try submit(.init(username: username, password: password))
            dismiss()
        } catch {
            notice = error.localizedDescription
        }
    }
}

private struct VMAdministratorDisclosure: View {
    let name: String
    let reveal: () async throws -> VMAdministratorKeychain.Credential?
    @Environment(\.dismiss) private var dismiss
    @State private var credential: VMAdministratorKeychain.Credential?
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Saved Administrator Password").font(.title2.bold())
            Text(name).foregroundStyle(.secondary)
            if let credential {
                LabeledContent("Account", value: credential.username)
                LabeledContent("Password") {
                    Text(verbatim: credential.password).textSelection(.enabled)
                }
            } else if let notice {
                Text(notice).foregroundStyle(.red)
            } else {
                ProgressView("Authenticate on this Mac…").controlSize(.small)
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 420)
        .task {
            do {
                credential = try await reveal()
                if credential == nil, !Task.isCancelled { dismiss() }
            } catch {
                if !Task.isCancelled { notice = error.localizedDescription }
            }
        }
        .onDisappear { credential = nil }
    }
}
