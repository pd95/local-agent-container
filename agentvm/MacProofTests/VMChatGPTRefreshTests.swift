import Dispatch
import Foundation
import Security
import Synchronization
import Testing

@testable import AgentVM

@MainActor
struct VMChatGPTRefreshTests {
    @Test(.enabled(if: VMAdministratorKeychain.accessGroup != nil), .timeLimit(.minutes(1)))
    func persistsRotationAfterOwnerCancellationAndSharesItWithAnotherClient() async throws {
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
        let ownerAccounts = try VMChatGPTAccounts(service: service)
        let waiterAccounts = try VMChatGPTAccounts(service: service)
        let session = try VMChatGPTOAuth.session(
            [
                "token_type": "Bearer", "access_token": "expired-access", "refresh_token": "original-refresh",
                "expires_in": 3600, "scope": "resource.invoke chatgpt.tokens.use.direct",
            ], old: nil, now: Date(timeIntervalSince1970: 1))
        let account = VMChatGPTRegistration(
            id: UUID(), clientID: "oaiapp_refresh_proof", subject: "synthetic", session: session)
        let name = "\(account.id.uuidString).session"
        do {
            let exclusive = try VMChatGPTLock(name)
            defer { withExtendedLifetime(exclusive) {} }
            try ownerAccounts.save(account)
        }
        let firstLease = try VMChatGPTLock(name, shared: true)
        let secondLease = try VMChatGPTLock(name, shared: true)
        defer { withExtendedLifetime((firstLease, secondLease)) {} }

        let arrivals = AsyncStream<URLRequest>.makeStream()
        let allowReply = DispatchSemaphore(value: 0)
        RefreshResponse.state.withLock { $0 = .init(requests: arrivals.continuation, allowReply: allowReply) }
        defer {
            allowReply.signal()
            arrivals.continuation.finish()
            RefreshResponse.state.withLock { $0 = nil }
        }
        let first = VMChatGPTCommand(accounts: ownerAccounts, http: mockHTTP())
        let second = VMChatGPTCommand(accounts: waiterAccounts, http: mockHTTP())
        let rotating = Task { try await first.accessToken(id: account.id, generation: session.generation) }
        defer { rotating.cancel() }
        var iterator = arrivals.stream.makeAsyncIterator()
        let request = try #require(await iterator.next())
        #expect(request.url == VMChatGPTOAuth.issuer.appending(path: "api/accounts/oauth/token"))
        #expect(request.httpMethod == "POST")

        let cancelledWaiter = await waitForClientToStart(second, account: account, session: session)
        cancelledWaiter.cancel()
        await #expect(throws: CancellationError.self) { try await cancelledWaiter.value }
        let waiting = await waitForClientToStart(second, account: account, session: session)
        defer { waiting.cancel() }
        rotating.cancel()
        #expect(try waiterAccounts.load(account.id)?.session?.refreshToken == "original-refresh")
        #expect(RefreshResponse.state.withLock { $0?.count } == 1)

        allowReply.signal()
        await #expect(throws: CancellationError.self) { try await rotating.value }
        #expect(try await waiting.value == "rotated-access")
        let loaded = try #require(try VMChatGPTAccounts(service: service).load(account.id)?.session)
        #expect(loaded.generation == session.generation)
        #expect(loaded.refreshToken == "rotated-refresh")
        #expect(loaded.accessToken == "rotated-access")
        #expect(RefreshResponse.state.withLock { $0?.count } == 1)
    }

    private func mockHTTP() -> VMChatGPTHTTP {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefreshResponse.self]
        return VMChatGPTHTTP(configuration: configuration)
    }

    private func waitForClientToStart(
        _ client: VMChatGPTCommand, account: VMChatGPTRegistration, session: VMChatGPTRegistration.Session
    ) async -> Task<String, any Error> {
        let result = AsyncStream<Void>.makeStream()
        let task = Task {
            result.continuation.yield(())
            result.continuation.finish()
            return try await client.accessToken(id: account.id, generation: session.generation)
        }
        var iterator = result.stream.makeAsyncIterator()
        _ = await iterator.next()
        return task
    }

    nonisolated private final class RefreshResponse: URLProtocol, @unchecked Sendable {
        struct State {
            let requests: AsyncStream<URLRequest>.Continuation
            let allowReply: DispatchSemaphore
            var count = 0
        }

        static let state = Mutex<State?>(nil)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let first = Self.state.withLock { state -> State? in
                state?.count += 1
                return state?.count == 1 ? state : nil
            }
            guard let first else {
                complete(status: 409, body: #"{"error":"unexpected_refresh"}"#)
                return
            }
            first.requests.yield(request)
            guard first.allowReply.wait(timeout: .now() + 10) == .success else {
                complete(status: 500, body: #"{"error":"fixture_timeout"}"#)
                return
            }
            let body = """
                {"token_type":"Bearer","access_token":"rotated-access",
                 "refresh_token":"rotated-refresh","expires_in":3600}
                """
            complete(status: 200, body: body)
        }

        override func stopLoading() {}

        private func complete(status: Int, body: String) {
            guard let url = request.url,
                let response = HTTPURLResponse(
                    url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
