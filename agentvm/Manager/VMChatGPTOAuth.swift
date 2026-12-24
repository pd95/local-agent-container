import AppKit
import CryptoKit
import Foundation
import Security

@MainActor
struct VMChatGPTOAuth {
    struct Identity: Equatable {
        let subject: String
        let email: String?
    }

    static let issuer = URL(string: "https://auth.openai.com")!
    static let resource = URL(string: "https://api.openai.com/v1")!
    static let requiredScopes: Set<String> = ["resource.invoke", "chatgpt.tokens.use.direct"]
    private static let scopes = [
        "openid", "profile", "email", "offline_access", "resource.invoke", "chatgpt.tokens.use.direct",
    ]
    private let http: VMChatGPTHTTP

    init(http: VMChatGPTHTTP) {
        self.http = http
    }

    func authorize(hostID: String, returning account: VMChatGPTRegistration?, requestConsent: Bool) async throws
        -> VMChatGPTRegistration
    {
        let verifier = try Self.random()
        let nonce = try Self.random()
        let state = try Self.random()
        let callback = try await VMChatGPTCallback(state: state).authorize { redirect in
            var url = URLComponents(
                url: Self.issuer.appending(path: "api/accounts/authorize"), resolvingAgainstBaseURL: false)!
            var fields = [
                "client_id": account?.clientID ?? "dynamic_agent_client",
                "ext_agent_host_id": hostID, "redirect_uri": redirect, "response_type": "code",
                "scope": Self.scopes.joined(separator: " "), "resource": Self.resource.absoluteString,
                "nonce": nonce, "state": state, "code_challenge_method": "S256",
                "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).base64URL,
            ]
            fields["agent_name_hint"] = account == nil ? "AgentVM" : nil
            fields["id_token_hint"] = account?.idToken
            fields["login_hint"] = account?.email
            fields["prompt"] = requestConsent ? "consent" : nil
            url.queryItems = fields.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
            guard let target = url.url, NSWorkspace.shared.open(target) else {
                throw AgentVMError("Could not open the ChatGPT sign-in page on the Mac.")
            }
        }
        let clientID = try Self.issuedClientID(callback.0.clientID, returning: account?.clientID)
        let tokens = try await tokenRequest([
            "grant_type": "authorization_code", "client_id": clientID, "code": callback.0.code,
            "code_verifier": verifier, "redirect_uri": callback.redirect,
        ])
        let jwks = try await http.json(
            URLRequest(url: Self.issuer.appending(path: ".well-known/jwks.json")), label: "OpenAI signing keys")
        guard let idToken = tokens["id_token"] as? String,
            let identity = Self.identity(idToken, keys: jwks["keys"], client: clientID, nonce: nonce)
        else { throw AgentVMError("OpenAI ID token validation failed.") }
        if let account, identity.subject != account.subject {
            throw AgentVMError("Sign-in returned a different ChatGPT account than the selected registration.")
        }
        let planAvailable = Self.grantedScopes(tokens).map(Self.requiredScopes.isSubset(of:)) == true
        let session = try planAvailable ? Self.session(tokens, old: nil) : nil
        return VMChatGPTRegistration(
            id: account?.id ?? UUID(), clientID: clientID, subject: identity.subject,
            email: identity.email ?? account?.email, idToken: idToken, session: session,
            needsConsent: planAvailable ? nil : true)
    }

    func refresh(_ account: VMChatGPTRegistration, session: VMChatGPTRegistration.Session) async throws
        -> VMChatGPTRegistration.Session
    {
        let tokens = try await tokenRequest([
            "grant_type": "refresh_token", "client_id": account.clientID, "refresh_token": session.refreshToken,
        ])
        return try Self.session(tokens, old: session)
    }

    func revoke(_ account: VMChatGPTRegistration, session: VMChatGPTRegistration.Session) async throws {
        let discovery = try await http.json(
            URLRequest(url: Self.issuer.appending(path: ".well-known/openid-configuration")),
            label: "OpenAI OAuth discovery")
        guard discovery["issuer"] as? String == Self.issuer.absoluteString,
            let endpoint = discovery["revocation_endpoint"] as? String, let target = URL(string: endpoint),
            target.scheme == "https", target.host == Self.issuer.host, target.port == nil || target.port == 443,
            target.user == nil, target.password == nil, target.fragment == nil
        else { throw AgentVMError("OpenAI revocation metadata did not match the expected issuer.") }
        let request = VMChatGPTHTTP.form(
            target,
            fields: [
                "client_id": account.clientID, "token": session.refreshToken, "token_type_hint": "refresh_token",
            ])
        for retry in 0...2 {
            do {
                _ = try await http.data(request, label: "ChatGPT session revocation")
                return
            } catch let failure as VMChatGPTHTTP.Failure where retry < 2 && (failure.status ?? 500) >= 500 {
                try await Task.sleep(for: .milliseconds(250 * (1 << retry)))
            }
        }
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> [String: Any] {
        var fields = fields
        fields["resource"] = Self.resource.absoluteString
        let request = VMChatGPTHTTP.form(Self.issuer.appending(path: "api/accounts/oauth/token"), fields: fields)
        return try await http.json(request, label: "ChatGPT token exchange")
    }

    static func issuedClientID(_ returned: String?, returning expected: String?) throws -> String {
        guard let issued = returned ?? expected, expected == nil || expected == issued,
            issued.range(of: #"\Aoaiapp_[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil
        else { throw AgentVMError("The ChatGPT callback did not return the expected issued client ID.") }
        return issued
    }

    static func session(
        _ tokens: [String: Any], old: VMChatGPTRegistration.Session?, now: Date = .now
    ) throws -> VMChatGPTRegistration.Session {
        guard let scopes = grantedScopes(tokens) ?? old?.scopes, Self.requiredScopes.isSubset(of: scopes) else {
            throw VMChatGPTHTTP.Failure(
                message: "The account did not grant ChatGPT plan usage. Run sign-in to authorize it.",
                status: nil, code: "plan_permission_missing")
        }
        guard (tokens["token_type"] as? String)?.lowercased() == "bearer",
            let lifetime = tokens["expires_in"] as? Int, lifetime > 0, lifetime <= 31_536_000,
            let access = tokens["access_token"] as? String,
            access.range(of: #"\A[A-Za-z0-9_.~+/=-]+\z"#, options: .regularExpression) != nil,
            let refresh = (tokens["refresh_token"] as? String) ?? old?.refreshToken, !refresh.isEmpty
        else { throw AgentVMError("OpenAI did not issue a renewable ChatGPT session.") }
        let seconds = TimeInterval(lifetime)
        let expiry = now.addingTimeInterval(seconds)
        let earliest =
            (tokens["earliest_refresh_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
            ?? (tokens["earliest_refresh_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            ?? now
        let refreshAt = max(expiry.addingTimeInterval(-min(120, seconds / 10)), min(earliest, expiry))
        return .init(
            generation: old?.generation ?? UUID(), accessToken: access, refreshToken: refresh,
            scopes: scopes, expiresAt: expiry, refreshAt: refreshAt)
    }

    private static func grantedScopes(_ tokens: [String: Any]) -> Set<String>? {
        (tokens["scope"] as? String).map { Set($0.split(whereSeparator: \.isWhitespace).map(String.init)) }
    }

    private static func random() throws -> String {
        var data = Data(count: 32)
        let status = data.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        guard status == errSecSuccess else { throw AgentVMError("Could not generate ChatGPT sign-in randomness.") }
        return data.base64URL
    }

    static func identity(_ token: String, keys: Any?, client: String, nonce: String) -> Identity? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let header = decode(parts[0]), let payload = decode(parts[1]),
            let signature = Data(base64URL: parts[2]), header["alg"] as? String == "RS256",
            let kid = header["kid"] as? String, let keys = keys as? [[String: Any]],
            let jwk = keys.first(where: {
                $0["kid"] as? String == kid && $0["kty"] as? String == "RSA"
                    && ($0["alg"] == nil || $0["alg"] as? String == "RS256")
                    && ($0["use"] == nil || $0["use"] as? String == "sig")
            }),
            let modulus = (jwk["n"] as? String).flatMap(Data.init(base64URL:)), !modulus.isEmpty,
            let exponent = (jwk["e"] as? String).flatMap(Data.init(base64URL:)), !exponent.isEmpty,
            let key = SecKeyCreateWithData(
                der(0x30, derInteger(modulus) + derInteger(exponent)) as CFData,
                [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
                    as CFDictionary, nil),
            SecKeyVerifySignature(
                key, .rsaSignatureMessagePKCS1v15SHA256, Data((parts[0] + "." + parts[1]).utf8) as CFData,
                signature as CFData, nil),
            payload["iss"] as? String == issuer.absoluteString, payload["nonce"] as? String == nonce,
            let expiry = payload["exp"] as? Int, Double(expiry) > Date().timeIntervalSince1970,
            let subject = payload["sub"] as? String, !subject.isEmpty
        else { return nil }
        let audience = payload["aud"] as? [String] ?? (payload["aud"] as? String).map { [$0] } ?? []
        guard audience.contains(client),
            audience.count == 1 && payload["azp"] == nil || payload["azp"] as? String == client
        else { return nil }
        return Identity(subject: subject, email: payload["email"] as? String)
    }

    private static func decode(_ part: String) -> [String: Any]? {
        guard let bytes = Data(base64URL: part) else { return nil }
        return (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
    }

    private static func derInteger(_ value: Data) -> Data {
        let bytes = value.drop(while: { $0 == 0 })
        let body = bytes.first.map { $0 >= 0x80 ? Data([0]) + bytes : Data(bytes) } ?? Data([0])
        return der(0x02, body)
    }

    private static func der(_ tag: UInt8, _ body: Data) -> Data {
        if body.count < 128 { return Data([tag, UInt8(body.count)]) + body }
        var length = UInt64(body.count).bigEndian
        let bytes = withUnsafeBytes(of: &length) { Data($0.drop(while: { $0 == 0 })) }
        return Data([tag, 0x80 | UInt8(bytes.count)]) + bytes + body
    }
}

extension Data {
    fileprivate var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    fileprivate init?(base64URL value: String) {
        guard value.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil else { return nil }
        var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}
