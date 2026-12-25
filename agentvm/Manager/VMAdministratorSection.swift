import AppKit
import SwiftUI

struct VMAdministratorSection: View {
    let subject: VMAdministratorKeychain.Subject
    let library: VMLibrary
    let revision: Int
    let boot: VMBoot?

    private enum Action: String {
        case save, show, recheck
    }

    private struct Request: Identifiable {
        let action: Action
        let target: VMAdministratorKeychain.Target
        let boot: VMBoot?

        var id: String { action.rawValue }
    }

    @State private var request: Request?
    @State private var username: String?
    @State private var needsRecheck = false
    @State private var status: String?
    @State private var notice: String?
    private struct Removal {
        let target: VMAdministratorKeychain.Target
        let summary: VMAdministratorKeychain.Summary
    }

    @State private var removal: Removal?

    private var live: GuestAdministratorVerification.Status? {
        guard let boot, boot.guestIsConnected(), boot.shutdown == nil, boot.administrator?.canVerify == true
        else { return nil }
        return boot.administrator
    }

    private var title: String {
        guard let username else { return "Not Saved" }
        let check: String
        if needsRecheck && !isBase && (boot == nil || live?.saved == true && live?.result == nil) {
            check = "Recheck needed"
        } else if boot == nil {
            check = "Unverified"
        } else if let live, live.saved, live.account.username == username {
            check = live.result?.title ?? "Not checked this session"
        } else {
            check = "Unable to check"
        }
        return "\(username) · Saved · \(check)"
    }

    var body: some View {
        LabeledContent("Guest Administrator") {
            if let status {
                Button(status, action: refresh).buttonStyle(.link)
                    .help(notice ?? status)
            } else {
                Menu(title) {
                    if username == nil {
                        Button("Remember…") { open(.save) }.disabled(boot != nil && live == nil)
                    }
                    if username != nil {
                        if case .vm = subject.item {
                            Button("Update Saved Credentials…") { open(.save) }
                                .disabled(live == nil)
                                .help("Start the VM and sign in with AgentVM-Guest running.")
                            Button("Recheck") { open(.recheck) }
                                .disabled(live?.saved != true)
                        }
                        Button("Show Password…") { open(.show) }
                        Button("Forget Saved Credentials…", role: .destructive) {
                            do {
                                let target = try subject.target(in: library)
                                guard let summary = try checkedStore(target).summary() else {
                                    throw VMAdministratorKeychain.Failure.missing
                                }
                                removal = Removal(target: target, summary: summary)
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
        .onChange(of: boot?.administrator) { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
        .sheet(item: $request, onDismiss: refresh) { request in
            switch request.action {
            case .save:
                VMAdministratorForm(
                    name: subject.name,
                    username: request.boot?.administrator?.account.username ?? username ?? subject.suggestedUsername,
                    verify: request.boot != nil, base: isBase
                ) { entry in
                    _ = try checkedStore(request.target)
                    if let boot = request.boot, case .vm(let id) = subject.item {
                        let result = try await VMGuestAdministrator.verify(vm: id, boot: boot, candidate: entry)
                        guard result == .verified else { throw AgentVMError(result.title) }
                    } else {
                        if case .vm(let id) = subject.item {
                            let lock = library.instance(id).appending(path: "runner.lock")
                            guard !VMFileLock.isHeld(at: lock) else { throw VMAdministratorKeychain.Failure.changed }
                        }
                        try subject.save(entry, in: library, expectedTarget: request.target)
                    }
                }
            case .recheck:
                VMAdministratorRecheck {
                    _ = try checkedStore(request.target)
                    guard let boot = request.boot, case .vm(let id) = subject.item else {
                        throw VMAdministratorKeychain.Failure.unavailable
                    }
                    return try await VMGuestAdministrator.verify(vm: id, boot: boot)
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
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            titleVisibility: .visible, presenting: removal
        ) { removal in
            Button("Forget", role: .destructive) {
                do {
                    try subject.forget(in: library, expectedTarget: removal.target, expected: removal.summary)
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
            request = Request(action: action, target: try subject.target(in: library), boot: boot)
        } catch {
            notice = error.localizedDescription
        }
    }

    private var isBase: Bool {
        if case .baseRevision = subject.item { return true }
        return false
    }

    private func checkedStore(_ target: VMAdministratorKeychain.Target) throws -> VMAdministratorKeychain {
        guard try subject.target(in: library) == target else { throw VMAdministratorKeychain.Failure.changed }
        return VMAdministratorKeychain(target: target)
    }

    private func refresh() {
        do {
            let summary = try VMAdministratorKeychain(target: subject.target(in: library)).summary()
            username = summary?.username
            needsRecheck = summary?.inherited == true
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
    let verify: Bool
    let base: Bool
    let submit: (VMAdministratorKeychain.Credential) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var username: String
    @State private var password = ""
    @State private var notice: String?
    @State private var work: Task<Void, Never>?

    init(
        name: String, username: String, verify: Bool, base: Bool,
        submit: @escaping (VMAdministratorKeychain.Credential) async throws -> Void
    ) {
        self.name = name
        self.verify = verify
        self.base = base
        _username = State(initialValue: username)
        self.submit = submit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Guest Administrator").font(.title2.bold())
            Text(name).foregroundStyle(.secondary)
            Form {
                if verify {
                    LabeledContent("Signed-in Account", value: username)
                } else {
                    TextField("Account Name", text: $username).autocorrectionDisabled()
                }
                SecureField("Guest Password", text: $password)
            }
            .formStyle(.columns)
            .disabled(work != nil)
            Text(explanation).foregroundStyle(.secondary)
            if let notice { Text(notice).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(verify ? "Verify and Save" : "Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(username.isEmpty || password.isEmpty || work != nil)
            }
        }
        .padding(24)
        .frame(width: 420)
        .onDisappear {
            work?.cancel()
            password = ""
        }
    }

    private var explanation: String {
        if verify { return "Check the password in this VM before saving it in the Mac Keychain." }
        if base { return "Save an unverified password for this revision. Verification requires a running VM." }
        return "Save an unverified password. Start the VM and choose Recheck to verify it."
    }

    private func save() {
        work = Task {
            defer { work = nil }
            do {
                try await submit(.init(username: username, password: password))
                dismiss()
            } catch {
                if !Task.isCancelled { notice = error.localizedDescription }
            }
        }
    }
}

private struct VMAdministratorRecheck: View {
    let check: () async throws -> GuestAdministratorVerification.Result
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?

    var body: some View {
        VStack(spacing: 16) {
            if let message { Text(message) } else { ProgressView("Checking the saved password…") }
            Button(message == nil ? "Cancel" : "Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(width: 360)
        .task {
            do { message = try await check().title } catch { message = error.localizedDescription }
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
