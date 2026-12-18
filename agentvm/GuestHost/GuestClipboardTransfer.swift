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
        let connection = try await ConnectionAttempt.connect(device, until: .now + .seconds(3))
        defer { connection.socket.close() }
        try Task.checkCancellation()
        let descriptor = connection.socket.fileDescriptor
        let delivery = await GuestSocketIO.perform {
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
