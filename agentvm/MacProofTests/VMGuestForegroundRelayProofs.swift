import Darwin
import Foundation
import Testing

@testable import AgentVM

extension VMGuestCommandProofTests {
    @Test func relayAuthorizationIsBoundToOneVMAndCanBeDisabledWhileStopped() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = VMLibrary(root: root)
        let record = VMRecord(
            id: UUID(), name: "Relay Proof", release: "27.3", build: "proof", diskGiB: 80, cpuCount: 4, memoryGiB: 8)
        let runtime = VMRuntime(library: library, record: record)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let permission = VMRelayAuthorization(id: UUID(), vm: record.id, registration: UUID(), guestUser: 501)
        try runtime.authorizeRelay(permission)
        #expect(try runtime.relayAuthorization() == permission)

        let other = VMRecord(
            id: UUID(), name: "Other VM", release: "27.3", build: "proof", diskGiB: 80, cpuCount: 4, memoryGiB: 8)
        let clone = VMRuntime(library: library, record: other)
        try FileManager.default.copyItem(at: runtime.directory, to: clone.directory)
        #expect(try clone.relayAuthorization() == nil)
        try runtime.disableRelay()
        try runtime.disableRelay()
        #expect(try runtime.relayAuthorization() == nil)
    }
}

#if DEBUG
    extension VMGuestCommandProofTests {
        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-route"))
        func runsForegroundCodexThroughTheOfflineGatewayWithSyntheticInference() async throws {
            try await withOpenAIRouteProofVMs(["Selected"]) { runtimes, progress in
                let runtime = runtimes[0]
                let boot = try await startOpenAIRouteProofVM(runtime)
                progress.title = "Checking the foreground Codex route with synthetic inference…"
                let registration = UUID()
                let profilePath = ".codex"
                let codex = """
                    #!/bin/sh
                    set -eu
                    test "$CODEX_HOME" = "$HOME/\(profilePath)"
                    test -z "${AGENTVM_CODEX_CAPABILITY+x}"
                    settings=
                    while [ "$1" = -c ]; do
                      settings=$(printf '%s\\n%s' "$settings" "$2")
                      shift 2
                    done
                    printf '%s\\n' "$settings" | /usr/bin/grep -Fxq 'features.daemon_auto_start=false'
                    modelURL=$(printf '%s\\n' "$settings" | /usr/bin/awk -F '"' \\
                      '{for(i=1;i<NF;i++) if ($i ~ /base_url=$/) print $(i+1)}')
                    auth=$(printf '%s\\n' "$settings" | /usr/bin/awk -F '"' \\
                      '{for(i=3;i<NF;i++) if ($i == "--openai-route-auth") print $(i-2),$i,$(i+2),$(i+4),$(i+6)}')
                    test -n "$auth"
                    token=$($auth)
                    test -n "$token"
                    processes=$(/bin/ps eww -p "$$" -p "$PPID")
                    case "$processes" in
                      *"$token"*|*AGENTVM_CODEX_CAPABILITY=*|*--legacy-environment*) exit 1 ;;
                    esac
                    daemon_flags=0
                    for argument in "$@"; do
                      case "$argument" in
                        --no-daemon) daemon_flags=$((daemon_flags + 1)) ;;
                      esac
                    done
                    test "$daemon_flags" = 1
                    test -n "$modelURL"
                    /usr/bin/grep -Fxq 'fullscreen_transcript = false' "$CODEX_HOME/config.toml"
                    if [ -t 0 ]; then
                      printf 'PROOF_CODEX_TTY_READY\\n'
                      IFS= read -r line
                      test "$line" = 'agentvm-pty-probe'
                    fi
                    for model in proof-model second-proof-model; do
                      body=$(printf '{"model":"%s","stream":true,"input":[]}' "$model")
                      response=$(printf 'Authorization: Bearer %s\\n' "$token" | \\
                        /usr/bin/curl --fail --silent --show-error --max-time 20 \\
                        -H @- -H 'Content-Type: application/json' \\
                        --data "$body" "$modelURL/responses")
                      printf '%s\\n' "$response" | /usr/bin/grep -q 'response.completed'
                    done
                    status=$(printf 'Authorization: Bearer %s\\n' "$token" | \\
                      /usr/bin/curl --silent --show-error --max-time 20 -o /dev/null -w '%{http_code}' \\
                      -H @- -H 'Content-Type: application/json' \\
                      --data '{"model":"unlisted-proof-model","stream":true,"input":[]}' "$modelURL/responses")
                    test "$status" = 400
                    printf '%s\\n' 'Offline Codex route complete' > "$HOME/agentvm-route-proof.txt"
                    """
                let install = """
                    profile="$HOME/\(profilePath)"
                    mkdir -p "$HOME/.local/bin" "$profile"
                    cat > "$HOME/.local/bin/codex"
                    chmod 700 "$HOME/.local/bin/codex"
                    printf '%s\\n' '[tui]' 'fullscreen_transcript = false' > "$profile/config.toml"
                    echo preserved > "$profile/\(GuestOpenAIRoute.profileFile)"
                    """
                let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec"]
                let staged = try await command(exec + [install], in: runtime.library, input: Data(codex.utf8))
                try #require(staged.status == 0, "\(staged.diagnostics)")
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [SyntheticOpenAIResponse.self]
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }
                let lease = try VMChatGPTLock("proof-\(UUID().uuidString)", shared: true)
                let catalog = Data(#"{"models":[{"slug":"proof-model"},{"slug":"second-proof-model"}]}"#.utf8)
                let invocation = VMChatGPTCommand.Invocation(
                    registration: registration, model: "proof-model", catalog: catalog, lease: lease
                ) { body in
                    let allowed: Set<String> = ["proof-model", "second-proof-model"]
                    guard (try? VMChatGPTRequest.encode(body, allowedModels: allowed)) != nil else {
                        throw VMChatGPTHTTP.Failure(message: "Unlisted synthetic model.", status: 400, code: nil)
                    }
                    let url = URL(string: "https://example.invalid/responses")!
                    let (bytes, response) = try await session.bytes(for: URLRequest(url: url))
                    return (bytes, try #require(response as? HTTPURLResponse))
                }
                let status = try await VMGuestCodexClient.run(["--online"], in: runtime, boot: boot) { _ in invocation }
                #expect(status == 0)
                let sentinel = try await command(
                    exec + [
                        """
                        test ! -e "$HOME/.codex/auth.json"
                        test "$(cat "$HOME/.codex/\(GuestOpenAIRoute.profileFile)")" = preserved
                        cat "$HOME/agentvm-route-proof.txt"
                        """
                    ],
                    in: runtime.library)
                #expect(sentinel.status == 0 && sentinel.text == "Offline Codex route complete\n")
                try await verifyOpenAIRouteTTY(runtime, boot: boot, invocation: invocation)
                #expect(runtime.status()?.id == boot.id && runtime.status()?.networkAttached == false)
            }
        }

        private func verifyOpenAIRouteTTY(
            _ runtime: VMRuntime, boot: VMBoot, invocation: VMChatGPTCommand.Invocation
        ) async throws {
            let gateway = try VMOpenAIGateway(invocation: invocation)
            do {
                try await gateway.start()
                let (route, manifest) = try await connectForegroundProofRoute(
                    runtime, boot: boot, grant: gateway.grant, invocation: invocation)
                defer { route.revoke() }
                let arguments = foregroundProofArguments(manifest) + ["--no-daemon"]
                let terminal = try ProofGuestTerminal(
                    command: checkout.appending(path: "agentctl"), library: runtime.library.root,
                    name: runtime.record.name, arguments: arguments, expectedExit: 0)
                defer { terminal.stop() }
                try await terminal.expect("PROOF_CODEX_TTY_READY")
                try terminal.write(Array("agentvm-pty-probe\n".utf8))
                try await terminal.expect("PROOF_RESTORED_0")
                try await terminal.awaitExit()
                route.revoke()
                try await waitForRemovedForegroundManifest(manifest, in: runtime)
                let exec = ["exec", "--name", runtime.record.name, "--"]
                let expired = try await command(exec + arguments, in: runtime.library)
                #expect(expired.status == 1 && expired.output.isEmpty, "\(expired.diagnostics)")
            } catch {
                await gateway.stop()
                throw error
            }
            await gateway.stop()
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-route"))
        func streamsSyntheticResponsesOnlyToTheSelectedOfflineBoot() async throws {
            try await withOpenAIRouteProofVMs(["Selected"]) { runtimes, progress in
                progress.title = "Verifying the route on the disconnected VM…"
                try await verifyOpenAIRoute(runtimes[0])
            }
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-route"))
        func revokesTheProductionRouteAndDeniesOtherOfflineVMs() async throws {
            try await withOpenAIRouteProofVMs(["Selected", "Other"]) { runtimes, progress in
                progress.title = "Checking the production route across two disconnected VMs…"
                let selected = runtimes[0]
                let other = runtimes[1]
                let first = try await startOpenAIRouteProofVM(selected)
                let second = try await startOpenAIRouteProofVM(other)
                #expect(first.id != second.id)
                let install =
                    "mkdir -p \"$HOME/.local/bin\" && cat > \"$HOME/.local/bin/codex\" "
                    + "&& chmod 700 \"$HOME/.local/bin/codex\""
                let codex = Data("#!/bin/sh\nprintf 'CATALOG_READY\\n'\n".utf8)
                for vm in runtimes {
                    let setup = ["exec", "--name", vm.record.name, "--", "/bin/sh", "-ec", install]
                    let result = try await command(setup, in: vm.library, input: codex)
                    try #require(result.status == 0, "\(result.diagnostics)")
                }
                let lease = try VMChatGPTLock("proof-\(UUID().uuidString)", shared: true)
                let catalog = Data("{\"models\":[{\"slug\":\"proof-model\"}]}".utf8)
                let invocation = VMChatGPTCommand.Invocation(
                    registration: UUID(), model: "proof-model", catalog: catalog, lease: lease
                ) { _ in
                    throw AgentVMError("Unexpected inference request in the isolation proof.")
                }
                let gateway = try VMOpenAIGateway(invocation: invocation)
                do {
                    try await gateway.start()
                    let (route, manifest) = try await connectForegroundProofRoute(
                        selected, boot: first, grant: gateway.grant, invocation: invocation)
                    defer { route.revoke() }
                    let args = ["--"] + foregroundProofArguments(manifest)
                    let wrong = try await command(["exec", "--name", other.record.name] + args, in: other.library)
                    #expect(wrong.status == 1 && wrong.output.isEmpty, "\(wrong.diagnostics)")
                    let selectedExec = ["exec", "--name", selected.record.name] + args
                    let right = try await command(selectedExec, in: selected.library)
                    #expect(right.status == 0 && right.text == "CATALOG_READY\n", "\(right.diagnostics)")
                    route.revoke()
                    try await waitForRemovedForegroundManifest(manifest, in: selected)
                    let expired = try await command(selectedExec, in: selected.library)
                    #expect(expired.status == 1 && expired.output.isEmpty, "\(expired.diagnostics)")
                    #expect(selected.status()?.id == first.id && selected.status()?.networkAttached == false)
                    #expect(other.status()?.id == second.id && other.status()?.networkAttached == false)
                } catch {
                    await gateway.stop()
                    throw error
                }
                await gateway.stop()
            }
        }

        private func connectForegroundProofRoute(
            _ runtime: VMRuntime, boot: VMBoot, grant: GuestOpenAIRoute.Grant, invocation: VMChatGPTCommand.Invocation
        ) async throws -> (VMGuestCommandClient.RouteLifetime, String) {
            let selection = VMGuestCommandLocal.Selection(
                version: GuestExecWire.version, vm: runtime.record.id, boot: boot.id, openAIRoute: grant,
                sharedOpenAIRegistration: invocation.registration, foregroundOpenAIModel: invocation.model)
            let (descriptor, reply) = try await connectProofRoute(runtime, selecting: selection)
            guard reply == .ready, let route = VMGuestCommandClient.RouteLifetime(descriptor: descriptor) else {
                close(descriptor)
                throw AgentVMError("The proof runner declined foreground route access.")
            }
            guard case .foregroundReady(let manifest) = await route.sharedReply() else {
                throw AgentVMError("The proof guest did not start the foreground route.")
            }
            return (route, manifest)
        }

        private func foregroundProofArguments(_ manifest: String) -> [String] {
            let helper = "exec \"$HOME/Applications/AgentVM-Guest.app/Contents/MacOS/AgentVM-Guest\" \"$@\""
            return ["/bin/sh", "-c", helper, "proof", GuestOpenAIRoute.launchArgument, manifest]
        }

        private func waitForRemovedForegroundManifest(_ manifest: String, in runtime: VMRuntime) async throws {
            let wait = """
                for attempt in 1 2 3 4 5 6 7 8 9 10; do
                  test -e "$1" || exit 0
                  sleep 0.1
                done
                exit 1
                """
            let arguments = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-c", wait, "proof", manifest]
            let result = try await command(arguments, in: runtime.library)
            try #require(result.status == 0, "\(result.diagnostics)")
        }

        private func verifyOpenAIRoute(_ selected: VMRuntime) async throws {
            let first = try await startOpenAIRouteProofVM(selected)
            let grant = UUID()
            let denied = try await requestProofRoute(selected, grant: grant)
            #expect(denied.status != 0 && denied.output.isEmpty)
            let wrongSelection = VMGuestCommandLocal.Selection(
                version: GuestExecWire.version, vm: UUID(), boot: first.id, openAIRouteProof: grant)
            let (wrongPeer, wrongReply) = try await connectProofRoute(selected, selecting: wrongSelection)
            close(wrongPeer)
            #expect(wrongReply == .wrongVM)
            let descriptor = try await openProofRoute(selected, boot: first, grant: grant)
            defer { close(descriptor) }
            let wrongToken = try await requestProofRoute(selected, grant: UUID())
            #expect(wrongToken.status == 3 && wrongToken.diagnostics == "HTTP 403\n")
            let wrongMethod = try await requestProofRoute(selected, grant: grant, method: "GET")
            #expect(wrongMethod.status == 3 && wrongMethod.diagnostics == "HTTP 405\n")
            let wrongPath = try await requestProofRoute(selected, grant: grant, path: "/v1/other")
            #expect(wrongPath.status == 3 && wrongPath.diagnostics == "HTTP 404\n")
            let complete = try await requestProofRoute(selected, grant: grant)
            #expect(complete.status == 0)
            #expect(complete.output == GuestOpenAIRouteProofWire.begin + GuestOpenAIRouteProofWire.completed)

            let cancelled = try await requestProofRoute(selected, grant: grant, hold: true) { _, output in
                try await waitForOutput(at: output)
                GuestExecWire.stop(descriptor)
            }
            #expect(cancelled.status == 4 && cancelled.output == GuestOpenAIRouteProofWire.begin)
            let expired = try await requestProofRoute(selected, grant: grant)
            #expect(expired.status != 0 && expired.output.isEmpty)
            try #require(selected.status()?.id == first.id && selected.status()?.networkAttached == false)

            let fresh = UUID()
            let replacement = try await openProofRoute(selected, boot: first, grant: fresh)
            defer { close(replacement) }
            let stale = try await requestProofRoute(selected, grant: grant)
            #expect(stale.status == 3 && stale.diagnostics == "HTTP 403\n")
            let restored = try await requestProofRoute(selected, grant: fresh)
            #expect(restored.status == 0 && restored.output == complete.output)
            let clean = try await command(
                ["exec", "--name", selected.record.name, "--", "/bin/sh", "-c", "test ! -e \"$HOME/.codex\""],
                in: selected.library)
            #expect(clean.status == 0)
            let stopped = try await requestProofRoute(selected, grant: fresh, hold: true) { _, output in
                try await waitForOutput(at: output)
                try selected.request(.stop, boot: first)
            }
            // VM shutdown also closes the exec transport, so the guest may have no chance to return its exit code.
            #expect(stopped.status != 0)
            #expect(stopped.output == GuestOpenAIRouteProofWire.begin)
        }

        private func openProofRoute(_ runtime: VMRuntime, boot: VMBoot, grant: UUID) async throws -> Int32 {
            let selected = VMGuestCommandLocal.Selection(
                version: GuestExecWire.version, vm: runtime.record.id, boot: boot.id, openAIRouteProof: grant)
            let (descriptor, reply) = try await connectProofRoute(runtime, selecting: selected)
            guard reply == .ready else {
                close(descriptor)
                throw AgentVMError("The offline proof runner declined route access.")
            }
            return descriptor
        }

        private func connectProofRoute(
            _ runtime: VMRuntime, selecting selection: VMGuestCommandLocal.Selection
        ) async throws -> (Int32, VMGuestCommandLocal.Reply) {
            let path = try #require(runtime.status()?.guestCommandSocket)
            let response = await GuestSocketIO.perform {
                Swift.Result {
                    try VMGuestCommandLocal.connect(path: path, selecting: selection, deadline: .now + .seconds(4))
                }
            }
            return try response.get()
        }

        private func requestProofRoute(
            _ runtime: VMRuntime, grant: UUID, method: String = "POST", path: String = "/v1/responses",
            hold: Bool = false, during: ((Process, URL) async throws -> Void)? = nil
        ) async throws -> Result {
            let helper = "exec \"$HOME/Applications/AgentVM-Guest.app/Contents/MacOS/AgentVM-Guest\" \"$@\""
            let args = [
                "exec", "--name", runtime.record.name, "--", "/bin/sh", "-c", helper, "proof", "--openai-route-proof",
                grant.uuidString, method, path,
            ]
            return try await command(args + (hold ? ["hold"] : []), in: runtime.library, during: during)
        }
    }

    private final class SyntheticOpenAIResponse: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let headers = ["Content-Type": "text/event-stream"]
            let response = request.url.flatMap { url in
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
            }
            guard let response else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: GuestOpenAIRouteProofWire.begin + GuestOpenAIRouteProofWire.completed)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
#endif
