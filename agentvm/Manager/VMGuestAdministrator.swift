import Darwin
import Foundation

enum VMGuestAdministrator {
    typealias Controller = VMGuestAdministratorController

    static func verify(
        vm: UUID, boot: VMBoot, candidate: VMAdministratorKeychain.Credential? = nil
    ) async throws -> GuestAdministratorVerification.Result {
        guard let path = boot.administratorControl, let status = boot.administrator, status.boot == boot.id,
            boot.shutdown == nil, boot.guestIsConnected()
        else { throw AgentVMError("Sign in to the VM and open the current AgentVM-Guest to verify the password.") }
        let request = Controller.Request(vm: vm, status: status, candidate: candidate)
        try request.requireMatchingAccountOrReplacement()
        let peer = try await GuestSocketIO.perform {
            Result {
                try VMGuestCommandLocal.connectPeer(
                    path: path, endpoint: Controller.endpoint, deadline: .now + .seconds(3))
            }
        }.get()
        defer { close(peer) }
        let reply = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return await GuestSocketIO.perform {
                guard GuestSocketIO.writeMessage(request, on: peer, deadline: .now + .seconds(2), limit: 4096)
                else { return nil as Controller.Reply? }
                return GuestSocketIO.readMessage(Controller.Reply.self, on: peer, deadline: .now + .seconds(20))
            }
        } onCancel: {
            _ = shutdown(peer, SHUT_RDWR)
        }
        try Task.checkCancellation()
        guard let reply else {
            throw AgentVMError("Could not confirm verification. Check the saved entry before trying again.")
        }
        if let error = reply.error { throw AgentVMError(error) }
        return reply.result
    }
}
