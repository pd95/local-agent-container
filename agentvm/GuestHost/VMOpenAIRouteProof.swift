#if DEBUG
    import Darwin
    import Foundation
    import Virtualization

    @MainActor
    final class VMOpenAIRouteProof: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
        private let device: VZVirtioSocketDevice
        private let listener = VZVirtioSocketListener()
        private let grant: UUID
        private let owner: Int32
        private let canServe: () -> Bool
        private var active = Set<Int32>()
        private var revoked = false

        init(device: VZVirtioSocketDevice, grant: UUID, owner: Int32, canServe: @escaping () -> Bool) {
            self.device = device
            self.grant = grant
            self.owner = owner
            self.canServe = canServe
            super.init()
            listener.delegate = self
            device.setSocketListener(listener, forPort: GuestOpenAIRouteProofWire.port)
        }

        func revoke() {
            guard !revoked else { return }
            revoked = true
            device.removeSocketListener(forPort: GuestOpenAIRouteProofWire.port)
            GuestExecWire.stop(owner)
            for descriptor in active { GuestExecWire.stop(descriptor) }
        }

        func listener(
            _ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
            from socketDevice: VZVirtioSocketDevice
        ) -> Bool {
            guard !revoked, canServe(), socketDevice === device, active.count < 2 else { return false }
            let descriptor = fcntl(connection.fileDescriptor, F_DUPFD_CLOEXEC, 3)
            guard descriptor >= 0 else { return false }
            active.insert(descriptor)
            let grant = self.grant
            Task {
                defer {
                    active.remove(descriptor)
                    close(descriptor)
                    connection.close()
                }
                await GuestSocketIO.perform {
                    Self.serve(grant: grant, on: descriptor)
                }
            }
            return true
        }

        nonisolated private static func serve(grant: UUID, on descriptor: Int32) {
            let deadline = ContinuousClock.now + .seconds(2)
            guard GuestSocketIO.prepare(descriptor),
                let request = GuestSocketIO.readMessage(
                    GuestOpenAIRouteProofWire.Request.self, on: descriptor, deadline: deadline)
            else { return }
            let status: Int
            if request.grant != grant {
                status = 403
            } else if request.path != "/v1/responses" {
                status = 404
            } else if request.method != "POST" {
                status = 405
            } else {
                status = 200
            }
            let reply = GuestOpenAIRouteProofWire.Reply(status: status)
            guard GuestSocketIO.writeMessage(reply, on: descriptor, deadline: deadline), status == 200 else { return }
            guard GuestSocketIO.write(Array(GuestOpenAIRouteProofWire.begin), on: descriptor, deadline: deadline)
            else { return }
            if request.holdStream {
                _ = GuestSocketIO.read(count: 1, on: descriptor, deadline: .now + .seconds(20))
                return
            }
            _ = GuestSocketIO.write(Array(GuestOpenAIRouteProofWire.completed), on: descriptor, deadline: deadline)
        }
    }
#endif
