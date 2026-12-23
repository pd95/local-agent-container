import Foundation
import Network

@MainActor
final class VMChatGPTCallback {
    struct Authorization: Equatable, Sendable {
        let code: String
        let clientID: String?
    }

    enum Request: Equatable, Sendable {
        case unrelated
        case declined
        case authorized(Authorization)
    }

    private enum Event: Sendable {
        case ready(String)
        case authorized(Authorization, redirect: String)
    }

    private struct Client {
        let connection: NWConnection
        let timeout: Task<Void, Never>
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "AgentVM.ChatGPT.callback")
    private let state: String
    private let events: AsyncThrowingStream<Event, Error>
    private let continuation: AsyncThrowingStream<Event, Error>.Continuation
    private var clients: [UUID: Client] = [:]
    private var accepted = false
    private var closed = false

    init(state: String) throws {
        self.state = state
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        (events, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(2))
    }

    func authorize(open: (String) throws -> Void) async throws -> (Authorization, redirect: String) {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in self?.listenerChanged(state) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        let timeout = Task { [continuation] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            continuation.finish(throwing: AgentVMError("ChatGPT sign-in timed out. Try again."))
        }
        listener.start(queue: queue)
        defer {
            closed = true
            timeout.cancel()
            listener.cancel()
            for id in Array(clients.keys) { close(id) }
            continuation.finish()
        }
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .ready(let redirect): try open(redirect)
            case .authorized(let result, let redirect): return (result, redirect)
            }
        }
        try Task.checkCancellation()
        throw AgentVMError("ChatGPT sign-in ended before authorization.")
    }

    private func listenerChanged(_ state: NWListener.State) {
        guard !closed else { return }
        switch state {
        case .ready:
            guard let port = listener.port else {
                continuation.finish(throwing: AgentVMError("Could not open the ChatGPT callback port."))
                return
            }
            continuation.yield(.ready(Self.redirect(port.rawValue)))
        case .failed:
            continuation.finish(throwing: AgentVMError("Could not start the ChatGPT callback on the Mac."))
        default: break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !closed, !accepted, clients.count < 8 else {
            connection.cancel()
            return
        }
        let id = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.close(id)
        }
        clients[id] = Client(connection: connection, timeout: timeout)
        connection.start(queue: queue)
        read(id, pending: Data())
    }

    private func close(_ id: UUID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.timeout.cancel()
        client.connection.cancel()
    }

    private func read(_ id: UUID, pending: Data) {
        clients[id]?.connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) {
            [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.clients[id] != nil else { return }
                guard error == nil, let data else {
                    self.close(id)
                    return
                }
                let request = pending + data
                guard request.count <= 8192 else {
                    self.close(id)
                    return
                }
                if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                    self.handle(String(decoding: request[..<end.lowerBound], as: UTF8.self), from: id)
                } else if complete {
                    self.close(id)
                } else {
                    self.read(id, pending: request)
                }
            }
        }
    }

    private func handle(_ header: String, from id: UUID) {
        guard !accepted, let port = listener.port else {
            close(id)
            return
        }
        let result = Self.parse(header, authority: "127.0.0.1:\(port.rawValue)", state: state)
        let status: String
        let message: String
        switch result {
        case .unrelated:
            status = "400 Bad Request"
            message = "Invalid AgentVM callback."
        case .declined:
            accepted = true
            status = "400 Bad Request"
            message = "Authorization did not complete. Return to AgentVM."
        case .authorized:
            accepted = true
            status = "200 OK"
            message = "Return to your terminal to finish AgentVM sign-in."
        }
        let response =
            "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n"
            + "Content-Length: \(message.utf8.count)\r\n\r\n\(message)"
        clients[id]?.connection.send(
            content: Data(response.utf8),
            completion: .contentProcessed { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.close(id)
                    switch result {
                    case .unrelated: break
                    case .declined:
                        let error = AgentVMError("ChatGPT authorization was declined or incomplete.")
                        self.continuation.finish(throwing: error)
                    case .authorized(let authorization):
                        self.continuation.yield(.authorized(authorization, redirect: Self.redirect(port.rawValue)))
                    }
                }
            })
    }

    static func parse(_ header: String, authority: String, state: String) -> Request {
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        let hosts = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        guard parts.count == 3, parts[0] == "GET", parts[2] == "HTTP/1.1", hosts.count == 1,
            hosts[0].dropFirst(5).trimmingCharacters(in: .whitespaces) == authority,
            parts[1].hasPrefix("/auth/callback?"), let url = URLComponents(string: String(parts[1])),
            url.path == "/auth/callback", url.fragment == nil, let parameters = url.queryItems
        else { return .unrelated }
        let states = parameters.filter { $0.name == "state" }
        guard states.count == 1, let received = states[0].value,
            received.utf8.count == state.utf8.count,
            zip(received.utf8, state.utf8).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0
        else { return .unrelated }
        let codes = parameters.filter { $0.name == "code" }
        let clientIDs = parameters.filter { $0.name == "client_id" }
        guard !parameters.contains(where: { $0.name == "error" }),
            codes.count == 1, let code = codes[0].value, !code.isEmpty, clientIDs.count <= 1,
            clientIDs.first.map({ $0.value?.isEmpty == false }) ?? true
        else { return .declined }
        return .authorized(.init(code: code, clientID: clientIDs.first?.value))
    }

    private static func redirect(_ port: UInt16) -> String { "http://127.0.0.1:\(port)/auth/callback" }
}
