import Darwin
import Foundation

@MainActor
enum VMGuestCodexClient {
    static func run(
        _ options: ArraySlice<String>, in runtime: VMRuntime, boot: VMBoot,
        startInvocation: (String?) async throws -> VMChatGPTCommand.Invocation = VMChatGPTCommand.invocation(model:)
    ) async throws -> Int32 {
        var options = options
        guard options.popFirst() == "--online" else { throw usage }
        if options.elementsEqual(["--serve"]) {
            return try await serve(in: runtime, boot: boot, startInvocation: startInvocation) { _ in
                print("ChatGPT on the Mac is ready for \(runtime.record.name).")
                print("Open Codex Shell from the AgentVM-Guest menu, or run this in a guest shell:")
                print("export CODEX_HOME=\"$HOME/.codex\"")
                print("export PATH=\"$HOME/.local/bin:$PATH\"")
                print("codex --profile \(GuestOpenAIRoute.profileName)")
                print("Leave this command running. Press Control-C or stop the connection in AgentVM-Guest to end it.")
                fflush(nil)
            }
        }
        var tty = false
        var model: String?
        if options.first == "--tty" {
            tty = true
            _ = options.popFirst()
        }
        if options.first == "--model" {
            _ = options.popFirst()
            guard let name = options.popFirst(), !name.isEmpty else { throw usage }
            model = name
        }
        if !options.isEmpty, options.popFirst() != "--" { throw usage }
        return try await withRoute(
            in: runtime, boot: boot, shared: false, model: model, startInvocation: startInvocation
        ) { _, activation, route in
            guard case .foregroundReady(let manifest) = activation else { throw invalidActivation }
            let command = [
                "--", "/bin/sh", "-c",
                "exec \"$HOME/Applications/AgentVM-Guest.app/Contents/MacOS/AgentVM-Guest\" \"$@\"",
                "agentvm-codex", GuestOpenAIRoute.launchArgument, manifest,
            ]
            let request = try GuestExecRequest(ArraySlice((tty ? ["--tty"] : []) + command + options))
            return try await VMGuestCommandClient.run(request, in: runtime, boot: boot, route: route)
        }
    }

    static func serve(
        in runtime: VMRuntime, boot: VMBoot,
        startInvocation: (String?) async throws -> VMChatGPTCommand.Invocation = VMChatGPTCommand.invocation(model:),
        canStart: @MainActor () -> Bool = { true },
        onReady: (UUID) -> Void
    ) async throws -> Int32 {
        try await withRoute(
            in: runtime, boot: boot, shared: true, model: nil, startInvocation: startInvocation, canStart: canStart
        ) {
            invocation, activation, route in
            guard case .ready = activation else { throw invalidActivation }
            onReady(invocation.registration)
            while !route.isClosed { try await Task.sleep(for: .milliseconds(100)) }
            return EXIT_SUCCESS
        }
    }

    static func relayFailure(_ reply: VMGuestCommandLocal.Reply) -> AgentVMError? {
        switch reply {
        case .ready: nil
        case .revoked: AgentVMError(VMGuestCommandReadiness.recovery)
        case .unsupported: AgentVMError("Update AgentVM-Guest from AgentVM Setup before using the relay.")
        case .busy: AgentVMError("The selected VM already has a relay connection. Stop it first.")
        case .waiting, .wrongVM, .relayUnavailable:
            AgentVMError("Could not grant this VM access to the Mac’s ChatGPT session.")
        }
    }

    private static func withRoute(
        in runtime: VMRuntime, boot: VMBoot, shared: Bool, model: String?,
        startInvocation: (String?) async throws -> VMChatGPTCommand.Invocation,
        canStart: @MainActor () -> Bool = { true },
        run: (VMChatGPTCommand.Invocation, GuestOpenAIRoute.SharedReply, VMGuestCommandClient.RouteLifetime)
            async throws -> Int32
    ) async throws -> Int32 {
        guard boot.shutdown == nil else {
            throw AgentVMError("Wait for the VM to finish shutting down before starting the relay.")
        }
        if boot.guestCommandReadiness == .revoked { throw AgentVMError(VMGuestCommandReadiness.recovery) }
        if boot.guestCommandReadiness == .unsupported {
            throw AgentVMError("Update AgentVM-Guest from AgentVM Setup, then shut down and start with --allow-exec.")
        }
        guard let commandSocket = boot.guestCommandSocket else {
            throw AgentVMError(
                boot.startupWarning ?? "Guest commands are disabled. Shut down and start with --allow-exec.")
        }
        guard boot.guestCommandReadiness == .ready else {
            throw AgentVMError("Wait for AgentVM-Guest to be ready before launching Codex.")
        }
        let invocation = try await startInvocation(model)
        guard canStart() else { throw CancellationError() }
        let gateway = try VMOpenAIGateway(invocation: invocation)
        let result: Result<Int32, any Error>
        do {
            try await gateway.start()
            try Task.checkCancellation()
            guard canStart() else { throw CancellationError() }
            let selection = VMGuestCommandLocal.Selection(
                version: GuestExecWire.version, vm: runtime.record.id, boot: boot.id, openAIRoute: gateway.grant,
                sharedOpenAIRegistration: invocation.registration,
                foregroundOpenAIModel: shared ? nil : invocation.model)
            let connected = await GuestSocketIO.perform {
                Result {
                    try VMGuestCommandLocal.connect(
                        path: commandSocket, selecting: selection, deadline: .now + .seconds(5))
                }
            }
            let (fd, reply) = try connected.get()
            if let failure = relayFailure(reply) {
                close(fd)
                throw failure
            }
            guard let route = VMGuestCommandClient.RouteLifetime(descriptor: fd) else {
                close(fd)
                throw AgentVMError("Could not grant this VM access to the Mac’s ChatGPT session.")
            }
            defer { route.revoke() }
            try Task.checkCancellation()
            let watchGateway = Task {
                while gateway.isRunning {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                route.revoke()
            }
            defer { watchGateway.cancel() }
            let setup = await route.sharedReply()
            try Task.checkCancellation()
            guard let setup else {
                if !gateway.isRunning { throw gatewayStopped }
                throw AgentVMError("AgentVM-Guest did not finish starting the Codex connection.")
            }
            if case .failed(let message) = setup { throw AgentVMError(message) }
            guard canStart() else { throw CancellationError() }
            do {
                let status = try await run(invocation, setup, route)
                guard gateway.isRunning else { throw gatewayStopped }
                result = .success(status)
            } catch {
                if !Task.isCancelled, !gateway.isRunning { throw gatewayStopped }
                throw error
            }
        } catch {
            result = .failure(error)
        }
        await gateway.stop()
        return try result.get()
    }

    private static var usage: AgentVMError {
        AgentVMError("Use codex --name NAME --online --serve, or add [--tty] [--model SLUG] [-- CODEX ARGUMENTS].")
    }

    private static var gatewayStopped: AgentVMError {
        AgentVMError("The Mac’s Codex gateway stopped. Start the ChatGPT connection again.")
    }

    private static var invalidActivation: AgentVMError {
        AgentVMError("AgentVM-Guest did not start the requested Codex connection.")
    }
}
