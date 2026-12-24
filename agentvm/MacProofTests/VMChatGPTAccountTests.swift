import Foundation
import Security
import Testing

@testable import AgentVM

@MainActor
struct VMChatGPTAccountTests {
    @Test func relayApprovalIdentifiesRegistrationsWithTheSameLabel() throws {
        let first = try registration(clientID: "oaiapp_first")
        let second = try registration(clientID: "oaiapp_second")
        #expect(first.label == second.label)
        #expect(first.relayApprovalIdentity == "\(first.label)\nRegistration ID \(first.id.uuidString)")
        #expect(second.relayApprovalIdentity == "\(second.label)\nRegistration ID \(second.id.uuidString)")
        #expect(first.relayApprovalIdentity != second.relayApprovalIdentity)
    }

    @Test func refusesHostedToolsWithOrWithoutLocalTools() throws {
        let local: [String: Any] = ["type": "function", "name": "example_function"]
        for hosted in ["web_search", "web_search_preview", "file_search"] {
            let body: [String: Any] = [
                "model": "test-model", "stream": true, "input": [],
                "tools": [local, ["type": hosted]],
            ]
            let data = try JSONSerialization.data(withJSONObject: body)
            #expect(try VMChatGPTRequest.encode(data, allowedModels: ["test-model"]) == nil)
        }
    }

    @Test func listsVisibleModelsInOrderAndKeepsFirstMetadataForEachSlug() throws {
        let catalog = try VMChatGPTCommand.listedModels(in: [
            "models": [
                ["slug": "second-model", "visibility": "hide"],
                ["slug": "first-model", "visibility": "list", "display_name": "First"],
                ["slug": "first-model", "visibility": "list", "display_name": "Duplicate"],
                ["slug": "invalid model", "visibility": "list"],
                ["slug": "second-model", "visibility": "list", "display_name": "Second"],
            ]
        ])
        #expect(catalog.map(\.slug) == ["first-model", "second-model"])
        #expect(catalog.compactMap { $0.entry["display_name"] as? String } == ["First", "Second"])
    }

    @Test func acceptsListedStreamingModelsAndDisablesStorage() throws {
        let allowed: Set<String> = ["first-model", "second-model"]
        func body(_ model: String) -> Data {
            Data(
                """
                {"model":"\(model)","stream":true,"store":true,
                "input":[{"type":"message","role":"user","content":"hi"}]}
                """.utf8)
        }
        for model in allowed {
            let prepared = try #require(try VMChatGPTRequest.encode(body(model), allowedModels: allowed))
            let request = try #require(try JSONSerialization.jsonObject(with: prepared) as? [String: Any])
            #expect(request["model"] as? String == model)
            #expect(request["store"] as? Bool == false && request["stream"] as? Bool == true)
        }
        #expect(try VMChatGPTRequest.encode(body("other-model"), allowedModels: allowed) == nil)
        #expect(try VMChatGPTRequest.encode(body("FIRST-MODEL"), allowedModels: allowed) == nil)
        let confusableModel = body("fixture-\u{212A}")
        #expect(try VMChatGPTRequest.encode(confusableModel, allowedModels: ["fixture-K"]) == nil)
    }

    @Test func verifiesSignedIdentityClaims() throws {
        let modulus =
            "tv9NWKQhDeXJ3-_Y9PSKHRIXVVB_OyskJJsLBki87qmRz9YRDI_OxsJNdwqnOAT_OxsXLarqB7W-USes32gws"
            + "nyC0ZrNuZAfKe-dRrz1vohke3wdEtqrWZer56F9UxkNerb-KlP4XpbJROQYPM4jFc3aZ-vLLNgGFhl94Muav-"
            + "oQKstUeQvN5LUSk9LEPHwxVbE12Yjb5WjJ5ipL2s0BWaKxrKuvRmxE56070Mcjy1G6spwkxC702eC-nZKjnC9"
            + "ifOdcgspAcVSbDE0FXqQzc83203O37KwQgfC3wj3WWT4tRXEmv02J70llh71pRSfUCQfHBgo81sv-pkDcO0ps"
            + "MQ"
        let keys: [[String: String]] = [["kid": "fixture", "kty": "RSA", "alg": "RS256", "n": modulus, "e": "AQAB"]]
        let valid =
            "eyJhbGciOiJSUzI1NiIsImtpZCI6ImZpeHR1cmUifQ.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbS"
            + "IsInN1YiI6InN5bnRoZXRpYy11c2VyIiwiYXVkIjoib2FpYXBwX3Rlc3QiLCJub25jZSI6InN5bnRoZXRpYy1"
            + "ub25jZSIsImV4cCI6NDEwMjQ0NDgwMH0.n0AavX5fq9XvAZdIy46H0GSOkq2OePf0uvylIaGdWvWMR_Px8-2I"
            + "vtM9_1lebmVF73XhSZAZ31FNkFfVcCuqQc7bJt94Yk0EprsbhHXwhe2J6lKz2-n2byXgK3EgILOwPehZIxfZD"
            + "yNe5s3A9lxhOhPfLRuCv2uvbouHyCj57fzGLsMm2VgnOW_1Pt4YxURpV167vlx1Tb7DHFIl3IH-lvEg35gyfP"
            + "lNA7BdUja4ESNNBJlvGoPK4eeLC6BL9Nuc2LdxL06B_FN4lQ9k3UqnEkrqKG-1IAQw48_q5PuzArzGnWMsvH9"
            + "-K6jJOoFuGehPb_art6EjqhVl-SpLUdwoKQ"
        let wrongIssuer =
            "eyJhbGciOiJSUzI1NiIsImtpZCI6ImZpeHR1cmUifQ.eyJpc3MiOiJodHRwczovL2V4YW1wbGUuY29tIiwic3"
            + "ViIjoic3ludGhldGljLXVzZXIiLCJhdWQiOiJvYWlhcHBfdGVzdCIsIm5vbmNlIjoic3ludGhldGljLW5vbmN"
            + "lIiwiZXhwIjo0MTAyNDQ0ODAwfQ.WrbaABHcUj2_-bAfQPYmec2h2TDOs7733vbtVlvU6LL7qfN5gyDG1wMU8"
            + "lq_Zs932Nh_ytLvi7pLR7XDim6J6lR-431qanKQRf7FbqtlLOw1ERwSbNSjZ6m5QOYrOWjE6utG3TpCB3a9On"
            + "yjqhJKJZTtIqB3zV6x1TOOkOMhvn_NWSvysK5U8OImcb-1DCl4sUkpz-MyWAhe76tmbVylYzdW1ZRF6EOGB7s"
            + "FB3VYpFL3EsSFk43Q4-wL-tLRLmIgQthaaIxFPmdGwa3_JQE_Oq9uqmxTgczIYsgnyhxm1lpPezCbVrUKx8nr"
            + "T46e_lv35VopfeEui3RxsiB4vBf_aQ"
        let expired =
            "eyJhbGciOiJSUzI1NiIsImtpZCI6ImZpeHR1cmUifQ.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbS"
            + "IsInN1YiI6InN5bnRoZXRpYy11c2VyIiwiYXVkIjoib2FpYXBwX3Rlc3QiLCJub25jZSI6InN5bnRoZXRpYy1"
            + "ub25jZSIsImV4cCI6MTAwMDAwMDAwMH0.Hf7EmzM4UAhd_ZSjkikkMEjmRnYfp-P5U0bvNBgDbRMAqlnkTnzQ"
            + "KGia9Gjd_ht3_ougzxcFU64uxG9Mjf6vi-PlbHwTi9Ns95CjqkE_rarVazSLdbr_MuD5xwGY1Q6EChVwSvf3H"
            + "3Cn1DPdxogGULN8sLtfpYbluaCBlABbXpfAdphjJ8sNAfZg6mmMDSJ3jvkL9JcAiEGGdNT-az6_fn3wBSYee5"
            + "Qp1CsnMJtFCSBW1NejWIuRk_xt6b1l46dr0v1fq1a1Vh0Tjm1tjIwNWlmrt2TKTrqTIod7DgyI1-qCoYQuIvP"
            + "HOmzNTCfrNF8CaTa0JYUCgbLjGwC4JQYyYw"
        func identity(_ jwt: String, client: String = "oaiapp_test", nonce: String = "synthetic-nonce")
            -> VMChatGPTOAuth.Identity?
        {
            VMChatGPTOAuth.identity(jwt, keys: keys, client: client, nonce: nonce)
        }
        #expect(identity(valid)?.subject == "synthetic-user")
        #expect(identity(valid, client: "oaiapp_other") == nil)
        #expect(identity(valid, nonce: "unexpected") == nil)
        #expect(identity(wrongIssuer) == nil)
        #expect(identity(expired) == nil)
        #expect(identity(valid + "A") == nil)
    }

    @Test(.timeLimit(.minutes(1))) func acceptsASyntheticBrowserCallbackOverLoopback() async throws {
        let callback = try VMChatGPTCallback(state: "test-state")
        var reply: Task<(Data, URLResponse), any Error>?
        defer { reply?.cancel() }
        let (result, redirect) = try await callback.authorize { redirect in
            let url = try #require(URL(string: redirect + "?code=test-code&state=test-state&client_id=oaiapp_test"))
            reply = Task {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 5
                return try await URLSession(configuration: configuration).data(from: url)
            }
        }
        #expect(redirect.hasPrefix("http://127.0.0.1:"))
        #expect(result == .init(code: "test-code", clientID: "oaiapp_test"))
        let replyTask = try #require(reply)
        let (_, response) = try await replyTask.value
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test func checksCallbackOriginStateAndClientID() throws {
        let authority = "127.0.0.1:45902"
        let response =
            "GET /auth/callback?code=synthetic&state=secret&client_id=oaiapp_test HTTP/1.1\r\nHost: \(authority)"
        let accepted = VMChatGPTCallback.parse(response, authority: authority, state: "secret")
        #expect(accepted == .authorized(.init(code: "synthetic", clientID: "oaiapp_test")))
        #expect(VMChatGPTCallback.parse(response, authority: authority, state: "other") == .unrelated)
        #expect(VMChatGPTCallback.parse(response, authority: "localhost:45902", state: "secret") == .unrelated)
        let duplicate = response.replacingOccurrences(of: "state=secret", with: "state=secret&state=secret")
        #expect(VMChatGPTCallback.parse(duplicate, authority: authority, state: "secret") == .unrelated)
        let declined = "GET /auth/callback?state=secret&error=access_denied HTTP/1.1\r\nHost: \(authority)"
        #expect(VMChatGPTCallback.parse(declined, authority: authority, state: "secret") == .declined)
        #expect(try VMChatGPTOAuth.issuedClientID(nil, returning: "oaiapp_test") == "oaiapp_test")
        #expect(throws: AgentVMError.self) { try VMChatGPTOAuth.issuedClientID(nil, returning: nil) }
        #expect(throws: AgentVMError.self) {
            try VMChatGPTOAuth.issuedClientID("oaiapp_other", returning: "oaiapp_test")
        }
    }

    @Test func validatesScopesAndKeepsSessionGenerationThroughRotation() throws {
        let original = try VMChatGPTOAuth.session(token(access: "original", refresh: "old"), old: nil)
        var rotation = token(access: "replacement", refresh: "new")
        rotation.removeValue(forKey: "scope")
        let renewed = try VMChatGPTOAuth.session(rotation, old: original)
        #expect(renewed.generation == original.generation)
        #expect(renewed.refreshToken == "new" && renewed.scopes == original.scopes)
        rotation["scope"] = "openid resource.invoke"
        #expect(throws: VMChatGPTHTTP.Failure.self) { try VMChatGPTOAuth.session(rotation, old: original) }
        #expect(throws: AgentVMError.self) {
            try VMChatGPTOAuth.session(token(access: "token\r\nvalue", refresh: "old"), old: nil)
        }
    }

    @Test func signOutLockRejectsActiveInvocations() throws {
        let id = "test-\(UUID().uuidString)"
        do {
            let first = try VMChatGPTLock(id, shared: true)
            let second = try VMChatGPTLock(id, shared: true)
            defer { withExtendedLifetime((first, second)) {} }
            #expect(throws: VMChatGPTLock.Busy.self) { try VMChatGPTLock(id) }
        }
        let exclusive = try VMChatGPTLock(id)
        defer { withExtendedLifetime(exclusive) {} }
        #expect(throws: VMChatGPTLock.Busy.self) { try VMChatGPTLock(id, shared: true) }
    }

    @Test(.enabled(if: VMAdministratorKeychain.accessGroup != nil))
    func keepsSyntheticRegistrationsSeparateInTheSignedMacKeychain() throws {
        let group = try #require(VMAdministratorKeychain.accessGroup)
        let service = "local.agentctl.AgentVM.Manager.chatgpt-test.\(UUID().uuidString)"
        defer {
            SecItemDelete(
                [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccessGroup as String: group,
                    kSecUseDataProtectionKeychain as String: true,
                ] as CFDictionary)
        }
        let accounts = try VMChatGPTAccounts(service: service)
        let host = try accounts.hostID()
        let first = try registration(clientID: "oaiapp_first")
        let second = try registration(clientID: "oaiapp_second")
        try accounts.publish(first)
        try accounts.publish(second)
        #expect(try accounts.activeID() == second.id)
        var disabled = first
        disabled.session = nil
        disabled.needsConsent = true
        try accounts.publish(disabled, activate: false)
        #expect(try accounts.activeID() == second.id)
        #expect(try accounts.load(first.id) == disabled)
        try accounts.save(first)
        try accounts.select(first.id)
        #expect(try accounts.activeID() == first.id)
        #expect(try accounts.hostID() == host)
        #expect(try accounts.registrations().count == 2)
        #expect(try accounts.load(first.id) == first)
        #expect(try accounts.load(second.id) == second)
    }

    private func registration(clientID: String) throws -> VMChatGPTRegistration {
        let session = try VMChatGPTOAuth.session(token(access: "access-\(clientID)", refresh: "refresh"), old: nil)
        return .init(
            id: UUID(), clientID: clientID, subject: "synthetic-user", email: "proof@example.com",
            idToken: "test-token",
            session: session)
    }

    private func token(access: String, refresh: String) -> [String: Any] {
        [
            "token_type": "Bearer", "access_token": access, "refresh_token": refresh,
            "expires_in": 3600, "scope": "resource.invoke chatgpt.tokens.use.direct",
        ]
    }
}
