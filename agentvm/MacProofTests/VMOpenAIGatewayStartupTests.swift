import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMOpenAIGatewayStartupTests {
    @Test(arguments: [
        VMOpenAIGateway.StartupFailure.nodeMissing, .nodeUnsupported, .nodeCheckFailed, .gatewayFailed,
    ])
    func classifiesStartupFailuresWithoutExposingChildOutput(_ expected: VMOpenAIGateway.StartupFailure) async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        if expected != .nodeMissing {
            let check = expected == .nodeUnsupported ? 78 : expected == .nodeCheckFailed ? 2 : 0
            let fakeNode = """
                #!/bin/sh
                echo synthetic-child-diagnostic >&2
                if [ "$1" = -e ]; then exit \(check); fi
                exit 1
                """
            let node = folder.appending(path: "node")
            try Data(fakeNode.utf8).write(to: node)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
        }
        let lease = try VMChatGPTLock("proof-\(UUID().uuidString)", shared: true)
        let invocation = VMChatGPTCommand.Invocation(
            registration: UUID(), model: "proof-model", catalog: Data("{}".utf8), lease: lease
        ) { _ in
            throw AgentVMError("Unexpected inference request in the startup proof.")
        }
        let gateway = try VMOpenAIGateway(invocation: invocation)
        let issue = await #expect(throws: VMOpenAIGateway.StartupFailure.self) {
            try await gateway.start(path: folder.path)
        }
        await gateway.stop()
        #expect(issue == expected)
        #expect(issue?.localizedDescription.contains("synthetic-child-diagnostic") == false)
    }
}
