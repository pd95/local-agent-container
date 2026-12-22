import AppKit
import Darwin
import Virtualization

@MainActor
enum GuestClipboardTransfer {
    static func clipboardText(from pasteboard: NSPasteboard) throws -> String {
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            throw AgentVMError("Copy some plain text on the Mac before sending it to the VM.")
        }
        guard text.utf8.count <= GuestClipboardWire.maximumBytes else {
            throw AgentVMError("The Mac clipboard text is larger than 1 MiB.")
        }
        return text
    }

    static func send(_ text: String, to device: VZVirtioSocketDevice) async throws {
        let delivery = try await transfer(on: device) { descriptor in
            GuestClipboardWire.send(text, on: descriptor, until: .now + .seconds(2))
        }
        switch delivery {
        case .accepted:
            return
        case .rejected:
            throw AgentVMError("Sign in to the VM and open AgentVM-Guest to accept clipboard text.")
        case .unconfirmed:
            throw AgentVMError("Could not confirm delivery. Check the VM clipboard before retrying.")
        }
    }

    static func copy(from device: VZVirtioSocketDevice, to pasteboard: NSPasteboard, changeCount: Int) async throws {
        let reply = try await transfer(on: device) { descriptor in
            GuestClipboardWire.copy(on: descriptor, until: .now + .seconds(2))
        }
        switch reply {
        case .copied(let text):
            try replacePasteboard(pasteboard, with: text, changeCount: changeCount)
        case .rejected:
            throw AgentVMError("Copy plain text in the VM and allow clipboard access if macOS asks.")
        case .unconfirmed:
            throw AgentVMError("Could not read the VM clipboard. Open the current AgentVM-Guest and try again.")
        }
    }

    static func replacePasteboard(_ pasteboard: NSPasteboard, with text: String, changeCount: Int) throws {
        guard pasteboard.changeCount == changeCount else {
            throw AgentVMError("The Mac clipboard changed during the copy. The newer contents were kept.")
        }
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            throw AgentVMError("Could not write the VM text to the Mac clipboard.")
        }
    }

    #if DEBUG
        static func connectivityProof(mac: String, on device: VZVirtioSocketDevice) async throws
            -> GuestConnectivityProof
        {
            let reply = try await transfer(on: device) { descriptor in
                GuestClipboardWire.connectivityProof(mac: mac, on: descriptor, until: .now + .seconds(8))
            }
            switch reply {
            case .copied(let text):
                return try JSONDecoder().decode(GuestConnectivityProof.self, from: Data(text.utf8))
            case .rejected:
                throw AgentVMError("AgentVM-Guest could not sample the requested interface or guest boot.")
            case .unconfirmed:
                throw AgentVMError("AgentVM-Guest did not return the connectivity reply over Virtio.")
            }
        }
    #endif

    private static func transfer<Value: Sendable>(
        on device: VZVirtioSocketDevice, operation: @escaping @Sendable (Int32) -> Value
    ) async throws -> Value {
        let connection = try await ConnectionAttempt.connect(device, until: .now + .seconds(3))
        defer { connection.socket.close() }
        try Task.checkCancellation()
        let descriptor = connection.socket.fileDescriptor
        let result = await GuestSocketIO.perform { operation(descriptor) }
        try Task.checkCancellation()
        return result
    }

    @MainActor
    private struct Connection {
        let socket: VZVirtioSocketConnection
    }

    @MainActor
    private final class ConnectionAttempt {
        private var continuation: CheckedContinuation<Connection, any Error>?
        private var timeout: Task<Void, Never>?

        static func connect(_ device: VZVirtioSocketDevice, until deadline: ContinuousClock.Instant) async throws
            -> Connection
        {
            let attempt = ConnectionAttempt()
            let unavailable = AgentVMError("Sign in to the VM and open the current version of AgentVM-Guest.")
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    attempt.continuation = continuation
                    if Task.isCancelled {
                        attempt.finish(.failure(CancellationError()))
                        return
                    }
                    attempt.timeout = Task {
                        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                        attempt.finish(.failure(unavailable))
                    }
                    device.connect(toPort: GuestClipboardWire.port) { result in
                        // This VM uses Virtualization's default main queue.
                        MainActor.assumeIsolated {
                            attempt.finish(result.map { Connection(socket: $0) }.mapError { _ in unavailable })
                        }
                    }
                }
            } onCancel: {
                Task { @MainActor in attempt.finish(.failure(CancellationError())) }
            }
        }

        private func finish(_ result: Result<Connection, any Error>) {
            guard let continuation else {
                if case .success(let connection) = result { connection.socket.close() }
                return
            }
            self.continuation = nil
            timeout?.cancel()
            timeout = nil
            continuation.resume(with: result)
        }
    }
}
