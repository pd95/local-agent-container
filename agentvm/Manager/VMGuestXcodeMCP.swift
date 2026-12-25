import Darwin
import Foundation

struct VMGuestXcodeMCP {
    typealias Policy = GuestXcodeMCP.Policy

    static func parse(_ options: ArraySlice<String>) throws -> Policy {
        switch Array(options) {
        case ["--approval", "ordinary"]: return .ordinary
        case ["--approval", "all-agents", "--confirm-all-agents"]: return .allAgents
        default:
            throw AgentVMError("Use --approval ordinary or --approval all-agents --confirm-all-agents.")
        }
    }

    let name: String
    let path: String
    let request: VMGuestXcodeMCPController.Request

    init(runtime: VMRuntime, boot: VMBoot, policy: Policy) throws {
        guard let expected = boot.liveXcodeMCP(), let path = boot.xcodeMCPControl else {
            throw AgentVMError("Check Xcode and update AgentVM-Guest in the console before changing access.")
        }
        guard expected.canChange else {
            throw AgentVMError("Select a supported Xcode installation in the guest and check its MCP status.")
        }
        var username = ""
        if expected.permission != policy.permission {
            let target = try VMAdministratorKeychain.Subject(vm: runtime.record).target(in: runtime.library)
            guard let saved = try VMAdministratorKeychain(target: target).summary() else {
                throw AgentVMError("Remember the signed-in guest administrator in Manager first.")
            }
            guard !saved.inherited else {
                throw AgentVMError("Choose Recheck under Guest Administrator in Manager before changing access.")
            }
            username = saved.username
        }
        self.name = runtime.record.name
        self.path = path
        self.request = .init(
            vm: runtime.record.id, boot: boot.id,
            change: .init(id: UUID(), expected: expected, policy: policy, administrator: username))
    }

    func apply() async throws -> GuestXcodeMCP {
        let request = self.request
        let path = self.path
        let result = await GuestSocketIO.perform {
            Result {
                let deadline = ContinuousClock.now + .seconds(5)
                let peer = try VMGuestCommandLocal.connectPeer(
                    path: path, endpoint: VMGuestXcodeMCPController.endpoint, deadline: deadline)
                defer { close(peer) }
                guard GuestSocketIO.writeMessage(request, on: peer, deadline: deadline),
                    let reply = GuestSocketIO.readMessage(
                        GuestXcodeMCP.Result.self, on: peer, deadline: .now + .seconds(80)),
                    reply.id == request.change.id
                else { throw AgentVMError("Could not confirm the change. Check the guest’s Xcode MCP status.") }
                if let error = reply.error { throw AgentVMError(error) }
                guard let status = reply.status, status.matchesInstallation(request.change.expected),
                    status.permission == request.change.policy.permission
                else { throw AgentVMError("The guest did not confirm the requested Xcode MCP permission.") }
                return status
            }
        }
        return try result.get()
    }
}
