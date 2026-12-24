import Foundation

@MainActor
struct VMChatGPTCommand {
    @MainActor
    struct Invocation {
        let registration: UUID
        let model: String
        let catalog: Data
        let lease: VMChatGPTLock
        let openStream: @MainActor (Data) async throws -> (URLSession.AsyncBytes, HTTPURLResponse)

        func responses(_ data: Data) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
            defer { withExtendedLifetime(lease) {} }
            return try await openStream(data)
        }
    }

    private static let invalidRefresh = [
        "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
        "refresh_token_invalidated", "refresh_token_reused", "plan_permission_missing",
    ]

    private let accounts: VMChatGPTAccounts
    private let http: VMChatGPTHTTP
    private var oauth: VMChatGPTOAuth { VMChatGPTOAuth(http: http) }

    private init() throws { self.init(accounts: try VMChatGPTAccounts(), http: VMChatGPTHTTP()) }

    init(accounts: VMChatGPTAccounts, http: VMChatGPTHTTP) {
        self.accounts = accounts
        self.http = http
    }

    static func run(_ arguments: [String]) async throws {
        guard let action = arguments.first, (1...3).contains(arguments.count) else { throw usage }
        let option = arguments.dropFirst().first
        let id = option.flatMap(UUID.init(uuidString:))
        let consent = arguments.count == 3
        if consent, action != "sign-in" || id == nil || arguments.last != "--consent" { throw usage }
        switch action {
        case "status", "accounts", "models": guard option == nil else { throw usage }
        case "use": guard option.flatMap(UUID.init(uuidString:)) != nil else { throw usage }
        case "sign-in":
            guard option == nil || option == "--add" || option.flatMap(UUID.init(uuidString:)) != nil else {
                throw usage
            }
        case "sign-out": guard option == nil || option.flatMap(UUID.init(uuidString:)) != nil else { throw usage }
        default: throw usage
        }
        let command = try Self()
        switch action {
        case "status": try command.status()
        case "accounts": try command.list()
        case "use":
            if let id {
                try command.accounts.select(id)
                try command.status()
            }
        case "sign-in": try await command.signIn(id: id, add: option == "--add", consent: consent)
        case "sign-out": try await command.signOut(id: id)
        case "models": try await command.models()
        default: throw usage
        }
    }

    private static var usage: AgentVMError {
        AgentVMError("Use agentctl vm chatgpt sign-in [--add|ID], status, accounts, use ID, sign-out [ID], or models.")
    }

    private func status() throws {
        guard let id = try accounts.activeID(), let account = try accounts.load(id) else {
            print("No active ChatGPT account. Run ‘agentctl vm chatgpt sign-in’ or select a saved account.")
            return
        }
        print("\(account.label) [\(id.uuidString)] (\(account.status))")
    }

    private func list() throws {
        let active = try accounts.activeID()
        let saved = try accounts.registrations()
        if saved.isEmpty { print("No saved ChatGPT accounts. Run ‘agentctl vm chatgpt sign-in’.") }
        for account in saved {
            let selection = account.id == active ? ", active" : ""
            print("\(account.id.uuidString)  \(account.label)  (\(account.status)\(selection))")
        }
    }

    private func signIn(id: UUID?, add: Bool, consent: Bool) async throws {
        let selected = try add ? nil : id ?? accounts.activeID()
        if !add, selected == nil, try !accounts.registrations().isEmpty {
            throw AgentVMError(
                "Choose a saved ChatGPT account with ‘agentctl vm chatgpt accounts’, or use sign-in --add.")
        }
        let lifecycle = try selected.map { try VMChatGPTLock("\($0.uuidString).session") }
        defer { withExtendedLifetime(lifecycle) {} }
        let previous = try selected.map(requiredRegistration)
        let hostID = try accounts.hostID()
        print("Continue with ChatGPT in your Mac browser.")
        let account = try await oauth.authorize(hostID: hostID, returning: previous, requestConsent: consent)
        try accounts.publish(account, activate: account.session != nil)
        if account.session == nil {
            throw AgentVMError(
                "ChatGPT plan access was not granted. To grant it, run ‘agentctl vm chatgpt sign-in "
                    + "\(account.id.uuidString) --consent’.")
        }
        print("ChatGPT plan authorized for \(account.label) [\(account.id.uuidString)].")
    }

    private func signOut(id: UUID?) async throws {
        let id = try requiredSelection(id)
        let lifecycle = try VMChatGPTLock("\(id.uuidString).session")
        defer { withExtendedLifetime(lifecycle) {} }
        var account = try requiredRegistration(id)
        var confirmed = true
        if let session = account.session {
            do { try await oauth.revoke(account, session: session) } catch { confirmed = false }
        }
        account.idToken = nil
        account.session = nil
        account.needsConsent = nil
        try accounts.save(account)
        guard confirmed else {
            throw AgentVMError(
                "Signed out on this Mac. OpenAI revocation could not be confirmed. Disconnect AgentVM in ChatGPT settings."
            )
        }
        print("Signed out of \(account.label) on this Mac.")
    }

    private func models() async throws {
        let id = try requiredSelection(nil)
        let lifecycle = try VMChatGPTLock("\(id.uuidString).session", shared: true)
        defer { withExtendedLifetime(lifecycle) {} }
        let account = try requiredRegistration(id)
        guard let session = account.session else { throw Self.signInRequired }
        let token = try await accessToken(id: id, generation: session.generation)
        for model in try await modelCatalog(token: token) { print(model.slug) }
    }

    static func invocation(model requestedModel: String?) async throws -> Invocation {
        let command = try Self()
        return try await command.invocation(registration: command.requiredSelection(nil), model: requestedModel)
    }

    static func selectedRelayAccount() throws -> (id: UUID, identity: String) {
        let command = try Self()
        let id = try command.requiredSelection(nil)
        let account = try command.requiredRegistration(id)
        guard account.session != nil else { throw signInRequired }
        return (id, account.relayApprovalIdentity)
    }

    static func savedRelayInvocation(registration: UUID) async throws -> Invocation {
        try await Self().invocation(registration: registration, model: nil)
    }

    private func invocation(registration id: UUID, model requestedModel: String?) async throws -> Invocation {
        let lease = try VMChatGPTLock("\(id.uuidString).session", shared: true)
        let account = try requiredRegistration(id)
        guard let session = account.session else { throw Self.signInRequired }
        let token = try await accessToken(id: id, generation: session.generation)
        let models = try await modelCatalog(token: token)
        guard let selected = models.first(where: { requestedModel == nil || $0.slug == requestedModel }) else {
            throw AgentVMError(
                "The selected model is unavailable. Run ‘agentctl vm chatgpt models’ to see available models.")
        }
        let catalog = try JSONSerialization.data(withJSONObject: ["models": models.map(\.entry)])
        let allowedModels = Set(models.map(\.slug))
        return .init(registration: id, model: selected.slug, catalog: catalog, lease: lease) { data in
            guard let payload = try? VMChatGPTRequest.encode(data, allowedModels: allowedModels) else {
                throw VMChatGPTHTTP.Failure(
                    message: "The guest request does not match an available streaming Codex model.", status: 400,
                    code: "invalid_request")
            }
            let token = try await accessToken(id: id, generation: session.generation)
            var request = Self.request("responses", token: token)
            request.httpMethod = "POST"
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            return try await http.stream(request)
        }
    }

    private func modelCatalog(token: String) async throws -> [(slug: String, entry: [String: Any])] {
        let response = try await http.json(Self.request("models", token: token), label: "ChatGPT model catalog")
        return try Self.listedModels(in: response)
    }

    static func listedModels(in response: [String: Any]) throws -> [(slug: String, entry: [String: Any])] {
        guard let models = response["models"] as? [[String: Any]] else {
            throw AgentVMError("OpenAI did not return a ChatGPT model catalog.")
        }
        var seen: Set<String> = []
        return models.compactMap { entry in
            guard entry["visibility"] as? String == "list", let slug = entry["slug"] as? String,
                slug.range(
                    of: #"\A[A-Za-z0-9_.-]{1,160}\z"#,
                    options: .regularExpression) != nil,
                seen.insert(slug).inserted
            else { return nil }
            return (slug, entry)
        }
    }

    private static func request(_ path: String, token: String) -> URLRequest {
        var request = URLRequest(url: VMChatGPTOAuth.resource.appending(path: path))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("AgentVM", forHTTPHeaderField: "User-Agent")
        return request
    }

    // The caller holds the shared account lifecycle lock for its entire invocation.
    func accessToken(id: UUID, generation: UUID) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(35)
        let lock: VMChatGPTLock
        while true {
            try Task.checkCancellation()
            do {
                lock = try VMChatGPTLock("\(id.uuidString).refresh")
                break
            } catch is VMChatGPTLock.Busy where .now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { withExtendedLifetime(lock) {} }
        var account = try requiredRegistration(id)
        guard let session = account.session, session.generation == generation else { throw Self.signInRequired }
        try Task.checkCancellation()
        if .now < session.refreshAt { return session.accessToken }
        // A request already sent to OpenAI can rotate the token even if the caller cancels.
        // Hold the lock until the replacement is persisted.
        let request = Task { [oauth, account, session] in try await oauth.refresh(account, session: session) }
        let refreshed: VMChatGPTRegistration.Session
        do {
            refreshed = try await request.value
        } catch let failure as VMChatGPTHTTP.Failure where failure.code.map(Self.invalidRefresh.contains) == true {
            account.session = nil
            account.needsConsent = failure.code == "plan_permission_missing" ? true : nil
            if account.needsConsent != true { account.idToken = nil }
            try accounts.save(account)
            try Task.checkCancellation()
            throw Self.signInRequired
        } catch {
            try Task.checkCancellation()
            throw error
        }
        account.session = refreshed
        try accounts.save(account)
        try Task.checkCancellation()
        return refreshed.accessToken
    }

    private func requiredSelection(_ id: UUID?) throws -> UUID {
        guard let selected = try id ?? accounts.activeID() else { throw Self.signInRequired }
        return selected
    }

    private func requiredRegistration(_ id: UUID) throws -> VMChatGPTRegistration {
        guard let account = try accounts.load(id) else {
            throw AgentVMError("No saved ChatGPT account has that ID. Run ‘agentctl vm chatgpt accounts’.")
        }
        return account
    }

    private static var signInRequired: AgentVMError {
        AgentVMError("ChatGPT sign-in is required. Run ‘agentctl vm chatgpt sign-in’ on the Mac.")
    }
}
