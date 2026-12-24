import Darwin
import Foundation
import Testing

@testable import AgentVM

#if DEBUG
    extension VMGuestCommandProofTests {
        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-route"))
        func runsSharedOfflineCodexWithNativeClients() async throws {
            let registration = UUID()
            let profile = ".codex"
            let archive = checkout.appending(
                path: "agentvm/.build/openai-proof-installers/codex-package-aarch64-apple-darwin.tar.gz")
            try #require(FileManager.default.fileExists(atPath: archive.path), "Stage the full Codex release archive.")
            try await withOpenAIRouteProofVMs(["Shared"]) { runtimes, progress in
                let runtime = runtimes[0]
                let boot = try await startOpenAIRouteProofVM(runtime)
                let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec"]
                progress.title = "Preparing the stock Codex package and isolated profile…"
                let installer = """
                    bin="$HOME/.local/bin"
                    standalone="$HOME/.codex/packages/standalone"
                    release="$standalone/releases/agentvm-shared-proof"
                    profile="$HOME/$1"
                    mkdir -p "$bin" "$standalone/releases" "$HOME/shared-alpha" "$HOME/shared-bravo" "$profile"
                    chmod 700 "$profile"
                    mkdir "$release"
                    tar -xzf - -C "$release"
                    test -f "$release/codex-package.json"
                    codesign --verify --strict \\
                      -R '=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"' "$release/bin/codex"
                    ln -s "$release" "$standalone/current"
                    ln -s "$standalone/current/bin/codex" "$bin/codex"
                    printf '%s\\n' '# keep this preference' 'model = "local-fixture-model"' \\
                      'web_search = "cached"' \\
                      '[tui]' 'fullscreen_transcript = false' 'screen_reader_detection_done = true' \\
                      > "$profile/config.toml"
                    for folder in "$HOME" "$HOME/shared-alpha" "$HOME/shared-bravo"; do
                      printf '\\n[projects."%s"]\\ntrust_level = "trusted"\\n' "$folder" >> "$profile/config.toml"
                    done
                    printf '%s\\n' '{"OPENAI_API_KEY":"synthetic-native-account"}' > "$HOME/.codex/auth.json"
                    cp "$HOME/.codex/auth.json" "$HOME/expected-native-auth.json"
                    cp "$HOME/.codex/config.toml" "$HOME/expected-native-config.toml"
                    """
                let installed = try await command(
                    exec + [installer, "proof", profile], in: runtime.library,
                    input: Data(contentsOf: archive, options: .mappedIfSafe), seconds: 130)
                try #require(installed.status == 0, "\(installed.diagnostics)")
                let ordinary = try startOrdinaryCodexServer(runtime)
                defer { ordinary.stop() }
                try await ordinary.expect("ORDINARY_CODEX_READY")
                let stock = try await command(
                    exec + ["exec \"$HOME/.local/bin/codex\" debug models --bundled"], in: runtime.library)
                try #require(stock.status == 0, "\(stock.diagnostics)")
                let modelData = try #require(
                    (JSONSerialization.jsonObject(with: stock.output) as? [String: Any])?["models"] as? [[String: Any]])
                let entries = modelData.filter { $0["visibility"] as? String == "list" }.prefix(2)
                let models = entries.compactMap { $0["slug"] as? String }
                try #require(models.count == 2)
                let catalog = try JSONSerialization.data(withJSONObject: ["models": Array(entries)])
                let fixture = try SharedCodexResponses(registration: registration, models: models, catalog: catalog)
                let shell = """
                    export CODEX_HOME="$HOME/\(profile)"
                    export PATH="$HOME/.local/bin:$PATH"
                    export RUST_LOG=codex_tui=debug,codex_app_server_client=debug
                    cd "$HOME/$1"
                    shift
                    socket="unix://$HOME/\(GuestOpenAIRoute.sharedSocket)"
                    case "${1:-}" in
                      shared) shift; exec codex --remote "$socket" --cd "$PWD" "$@" ;;
                      shared-resume) shift; exec codex --remote "$socket" resume "$@" ;;
                    esac
                    exec codex "$@"
                    """
                let (first, oldAuth) = try await withSharedCodexConnection(
                    runtime, boot: boot, fixture: fixture
                ) { owner in
                    progress.title = "Running two stock Codex clients in the disconnected guest…"
                    let auth = try await sharedBrokerArguments(runtime)
                    let thread = try await verifySharedCodexClients(
                        runtime, owner: owner, fixture: fixture, shell: shell, firstModel: models[1])
                    return (thread, auth)
                }
                let ordinarySocket = ".codex/app-server-control/app-server-control.sock"
                let ordinaryView = try await queryCodexServer(runtime, socket: ordinarySocket, thread: first)
                let visible = try JSONDecoder().decode([String: String].self, from: ordinaryView)
                #expect(visible["id"] == first && visible["cwd"] == "shared-alpha")
                progress.title = "Reopening the service and resuming the saved Codex model…"
                try await withSharedCodexConnection(runtime, boot: boot, fixture: fixture) { _ in
                    let newAuth = try await sharedBrokerArguments(runtime)
                    #expect(newAuth.instance != oldAuth.instance)
                    let helper = "$HOME/Applications/AgentVM-Guest.app/Contents/MacOS/AgentVM-Guest"
                    let stale = try await command(
                        exec + [
                            "exec \"\(helper)\" \"$@\"", "proof", GuestOpenAIRoute.authArgument, newAuth.socket,
                            registration.uuidString, oldAuth.instance,
                        ], in: runtime.library)
                    #expect(stale.status != 0 && stale.output.count == 0)
                    let resumed = try ProofGuestTerminal(
                        command: checkout.appending(path: "agentctl"), library: runtime.library.root,
                        name: runtime.record.name,
                        arguments: [
                            "/bin/sh", "-ec", shell, "proof", "shared-alpha", "shared-resume", first,
                        ],
                        expectedExit: 0)
                    defer { resumed.stop() }
                    try await resumed.expect("OpenAI Codex")
                    try await submitCodexLine("PROOF_COLD_RESUME", to: resumed)
                    try await resumed.expect("AGENTVM_SHARED_OK", seconds: 40)
                    #expect(fixture.model(for: "PROOF_COLD_RESUME") == models[1])
                    try await submitCodexLine("/exit", to: resumed)
                    try await resumed.expect("PROOF_RESTORED_0")
                    try await resumed.awaitExit()
                }
                let verify = """
                    diff -u "$HOME/expected-native-config.toml" "$HOME/.codex/config.toml"
                    if ! cmp -s "$HOME/.codex/auth.json" "$HOME/expected-native-auth.json"; then
                      printf '%s\\n' 'Ordinary Codex sign-in changed.' >&2
                      exit 1
                    fi
                    grep -Fx '# keep this preference' "$HOME/\(profile)/config.toml"
                    grep -Fx 'fullscreen_transcript = false' "$HOME/\(profile)/config.toml"
                    """
                let saved = try await command(exec + [verify], in: runtime.library)
                #expect(saved.status == 0, "\(saved.text)\n\(saved.diagnostics)")
                #expect(runtime.status()?.id == boot.id && runtime.status()?.networkAttached == false)
            }
        }

        private func withSharedCodexConnection<T>(
            _ runtime: VMRuntime, boot: VMBoot, fixture: SharedCodexResponses,
            run: (Task<Int32, any Error>) async throws -> T
        ) async throws -> T {
            var ready = false
            var startupError: (any Error)?
            let owner = Task {
                do {
                    return try await VMGuestCodexClient.serve(
                        in: runtime, boot: boot, startInvocation: { _ in fixture.invocation }
                    ) { _ in ready = true }
                } catch {
                    startupError = error
                    throw error
                }
            }
            let result: Swift.Result<T, any Error>
            do {
                let deadline = ContinuousClock.now + .seconds(35)
                while !ready, startupError == nil, .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
                if let startupError { throw startupError }
                try #require(ready, "The shared Codex service did not start.")
                result = .success(try await run(owner))
            } catch {
                result = .failure(error)
            }
            owner.cancel()
            _ = await owner.result
            return try result.get()
        }

        private func verifySharedCodexClients(
            _ runtime: VMRuntime, owner: Task<Int32, any Error>, fixture: SharedCodexResponses, shell: String,
            firstModel: String
        ) async throws -> String {
            func terminal(_ directory: String, arguments: [String]) throws -> ProofGuestTerminal {
                try ProofGuestTerminal(
                    command: checkout.appending(path: "agentctl"), library: runtime.library.root,
                    name: runtime.record.name,
                    arguments: ["/bin/sh", "-ec", shell, "proof", directory] + arguments, expectedExit: 0)
            }
            let shared = ["shared"]
            let alpha = try terminal("shared-alpha", arguments: shared + ["PROOF_ALPHA_TURN"])
            defer { alpha.stop() }
            try await alpha.expect("AGENTVM_SHARED_OK", seconds: 40)
            try await submitCodexLine("/model \(firstModel)", to: alpha)
            try await alpha.expect("Model changed to \(firstModel)")
            try await submitCodexLine("PROOF_ALPHA_SWITCH", to: alpha)
            try await fixture.waitFor("PROOF_ALPHA_SWITCH")
            try await submitCodexLine("!sleep 1; printf 'SHARED_%s\\n' SHELL_DONE", to: alpha)
            try await alpha.expect("SHARED_SHELL_DONE")
            try await alpha.expect("You ran")
            let bravo = try terminal("shared-bravo", arguments: shared + ["PROOF_BRAVO_HOLD"])
            defer { bravo.stop() }
            try await bravo.expect("PROOF_BRAVO_HOLD", seconds: 35)
            try await fixture.waitFor("PROOF_BRAVO_HOLD")
            let threads = try await loadedSharedThreads(runtime)
            if threads["shared-alpha"] == nil || threads["shared-bravo"] == nil {
                let log = "tail -n 50 \"$HOME/.codex/log/codex-tui.log\""
                let result = try await command(
                    ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", log], in: runtime.library)
                let dirs = threads.keys.sorted()
                throw AgentVMError("Expected two loaded directories; got \(dirs).\n\(result.diagnostics.suffix(3000))")
            }
            let alphaIDs = try #require(threads["shared-alpha"])
            let bravoIDs = try #require(threads["shared-bravo"])
            try #require(Set(alphaIDs).isDisjoint(with: bravoIDs))
            try await submitCodexLine("/exit", to: alpha)
            try await alpha.expect("PROOF_RESTORED_0")
            try await alpha.awaitExit()
            fixture.releaseBravo = true
            try await bravo.expect("AGENTVM_SHARED_OK", seconds: 40)
            try await submitCodexLine("/exit", to: bravo)
            try await bravo.expect("PROOF_RESTORED_0")
            try await bravo.awaitExit()
            let profile = ["--profile", GuestOpenAIRoute.profileName]
            let local = try terminal("shared-bravo", arguments: profile + ["PROOF_PROFILE_TUI"])
            defer { local.stop() }
            try await local.expect("AGENTVM_SHARED_OK", seconds: 40)
            try await submitCodexLine("/exit", to: local)
            try await local.expect("PROOF_RESTORED_0")
            try await local.awaitExit()

            let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", shell, "proof", "shared-alpha"]
            let args = profile + ["exec", "--cd", "../shared-bravo", "--skip-git-repo-check", "--json"]
            let direct = try await command(
                exec + args + ["PROOF_NATIVE_EXEC"], in: runtime.library, seconds: 40, step: "native exec")
            let (thread, _) = try completedCodexTurn(direct)
            let inspect = """
                file=$(/usr/bin/find "$HOME/.codex/sessions" \\
                  -name "*$1*.jsonl" -print)
                head -n 1 "$file"
                """
            let record = try await command(
                ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", inspect, "proof", thread],
                in: runtime.library)
            let meta = try #require(JSONSerialization.jsonObject(with: record.output) as? [String: Any])
            let directory = (meta["payload"] as? [String: Any])?["cwd"] as? String
            #expect(directory?.hasSuffix("/shared-bravo") == true)
            let first = try await savedSharedThread(runtime, activeIDs: alphaIDs)
            let interrupted = try await command(
                exec + args + ["PROOF_REVOKE_IN_FLIGHT"], in: runtime.library, seconds: 40, step: "revoking native exec"
            ) { _, _ in
                try await fixture.waitFor("PROOF_REVOKE_IN_FLIGHT")
                owner.cancel()
                _ = await owner.result
            }
            #expect(interrupted.status != 0)
            try await fixture.waitForCancellation()
            let revoked = try await command(
                exec + args + ["PROOF_REVOKED"], in: runtime.library, seconds: 30, step: "exec after revocation")
            #expect(revoked.status != 0 && fixture.model(for: "PROOF_REVOKED") == nil)
            return first
        }

        private func submitCodexLine(_ line: String, to terminal: ProofGuestTerminal) async throws {
            try terminal.write(Array(line.utf8))
            try await Task.sleep(for: .milliseconds(400))
            try terminal.write([13])
        }

        private func startOrdinaryCodexServer(_ runtime: VMRuntime) throws -> ProofGuestTerminal {
            let script = """
                export CODEX_HOME="$HOME/.codex"
                export CODEX_INTERNAL_APP_SERVER_REMOTE_CONTROL_DISABLED=1
                "$HOME/.local/bin/codex" app-server --listen unix:// &
                app_server=$!
                trap 'kill "$app_server" 2>/dev/null || true' EXIT
                while [ ! -S "$CODEX_HOME/app-server-control/app-server-control.sock" ]; do
                  kill -0 "$app_server" || exit 1
                  sleep 0.1
                done
                printf '%s\\n' ORDINARY_CODEX_READY
                wait "$app_server"
                """
            return try ProofGuestTerminal(
                command: checkout.appending(path: "agentctl"), library: runtime.library.root,
                name: runtime.record.name,
                arguments: ["/bin/sh", "-ec", script], expectedExit: 0)
        }

        private func sharedBrokerArguments(_ runtime: VMRuntime) async throws
            -> (socket: String, instance: String)
        {
            let read = "cat \"$HOME/.codex/\(GuestOpenAIRoute.profileFile)\""
            let result = try await command(
                ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", read], in: runtime.library)
            try #require(result.status == 0, "\(result.diagnostics)")
            let expression = try NSRegularExpression(
                pattern: #""--openai-route-auth"\s*,\s*"([^"]+)"\s*,\s*"[A-Fa-f0-9-]{36}"\s*,\s*"([A-Fa-f0-9-]{36})""#)
            let text = result.text as NSString
            let range = NSRange(location: 0, length: text.length)
            let match = try #require(expression.firstMatch(in: result.text, range: range))
            return (text.substring(with: match.range(at: 1)), text.substring(with: match.range(at: 2)))
        }

        private func savedSharedThread(_ runtime: VMRuntime, activeIDs: [String]) async throws
            -> String
        {
            let search = """
                root="$HOME/.codex/sessions"
                /usr/bin/find "$root" -name '*.jsonl' -exec /usr/bin/grep -lF 'PROOF_ALPHA_SWITCH' {} +
                """
            let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec"]
            let rollouts = try await command(exec + [search], in: runtime.library, step: "reading saved TUI history")
            let id = try #require(activeIDs.first { rollouts.text.contains($0) }, "Active IDs: \(activeIDs)")
            return id
        }

        private func loadedSharedThreads(_ runtime: VMRuntime) async throws -> [String: [String]] {
            let data = try await queryCodexServer(runtime, socket: GuestOpenAIRoute.sharedSocket)
            return try JSONDecoder().decode([String: [String]].self, from: data)
        }

        private func queryCodexServer(
            _ runtime: VMRuntime, socket: String, thread: String? = nil
        ) async throws -> Data {
            let source = """
                require 'json'
                require 'socket'
                require 'securerandom'
                path = File.realpath(ARGV.fetch(0))
                socket = UNIXSocket.new(path)
                socket.write("GET / HTTP/1.1\\r\\nHost: localhost\\r\\nConnection: Upgrade\\r\\n" +
                             "Upgrade: websocket\\r\\nSec-WebSocket-Version: 13\\r\\n" +
                             "Sec-WebSocket-Key: #{[SecureRandom.random_bytes(16)].pack('m0')}\\r\\n\\r\\n")
                raise 'Socket did not upgrade' unless socket.gets.include?(' 101 ')
                while (line = socket.gets) && line != "\\r\\n"; end
                def send_frame(socket, object)
                  bytes = JSON.generate(object).bytes
                  mask = SecureRandom.random_bytes(4).bytes
                  header = if bytes.length < 126
                    [129, 128 + bytes.length].pack('CC')
                  else
                    [129, 254, bytes.length].pack('CCn')
                  end
                  encoded = bytes.each_with_index.map { |byte, index| byte ^ mask[index % 4] }
                  socket.write(header + mask.pack('C*') + encoded.pack('C*'))
                end
                def call(socket, id, method, params)
                  send_frame(socket, id: id, method: method, params: params)
                  loop do
                    flag, length = socket.read(2).unpack('CC')
                    length = socket.read(2).unpack1('n') if length == 126
                    length = socket.read(8).unpack1('Q>') if length == 127
                    raise 'Unexpected websocket frame' unless flag == 129
                    result = JSON.parse(socket.read(length))
                    return result.fetch('result') if result['id'] == id
                  end
                end
                call(socket, 1, 'initialize', clientInfo: { name: 'shared-codex-proof', version: '1' })
                send_frame(socket, method: 'initialized')
                if ARGV[1]
                  specific = call(socket, 2, 'thread/read', threadId: ARGV[1]).fetch('thread')
                  puts JSON.generate('id' => specific.fetch('id'), 'cwd' => File.basename(specific.fetch('cwd')))
                  exit
                end
                threads = call(socket, 2, 'thread/loaded/list', {}).fetch('data')
                loaded = threads.each_with_index.map do |id, index|
                  thread = call(socket, index + 3, 'thread/read', threadId: id).fetch('thread')
                  [File.basename(thread.fetch('cwd')), id]
                end
                puts JSON.generate(loaded.group_by(&:first).transform_values { |threads| threads.map(&:last) })
                """
            let script = "socket=\"$HOME/$1\"; shift; exec /usr/bin/ruby - \"$socket\" \"$@\""
            let arguments = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", script, "proof", socket]
            let probe = try await command(
                arguments + (thread.map { [$0] } ?? []),
                in: runtime.library, input: Data(source.utf8), step: "reading the shared server’s loaded threads")
            try #require(probe.status == 0, "\(probe.diagnostics)")
            return probe.output
        }

        @MainActor
        private final class SharedCodexResponses {
            let registration: UUID
            let models: [String]
            let catalog: Data
            let lease: VMChatGPTLock
            let http: URLSession
            private var prompts: [String: String] = [:]
            private var cancelled = false
            var releaseBravo = false

            init(registration: UUID, models: [String], catalog: Data) throws {
                self.registration = registration
                self.models = models
                self.catalog = catalog
                lease = try VMChatGPTLock("proof-\(registration)", shared: true)
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [SharedCodexResponse.self]
                http = URLSession(configuration: configuration)
            }

            var invocation: VMChatGPTCommand.Invocation {
                .init(registration: registration, model: models[0], catalog: catalog, lease: lease) { [self] body in
                    let payload = try VMChatGPTRequest.encode(body, allowedModels: Set(models))
                    let checked = try #require(payload, "The production filter rejected a stock Codex request.")
                    let request = try #require(JSONSerialization.jsonObject(with: checked) as? [String: Any])
                    let model = try #require(request["model"] as? String)
                    try #require(models.contains(model))
                    let input = request["input"] as? [[String: Any]]
                    let user = input?.last { $0["role"] as? String == "user" }
                    let content = user?["content"] as? [[String: Any]]
                    let prompt = content?.compactMap { $0["text"] as? String }.joined() ?? ""
                    prompts[prompt] = model
                    if prompt == "PROOF_BRAVO_HOLD" {
                        while !releaseBravo { try await Task.sleep(for: .milliseconds(100)) }
                    }
                    if prompt == "PROOF_REVOKE_IN_FLIGHT" {
                        do { try await Task.sleep(for: .seconds(30)) } catch {
                            cancelled = true
                            throw error
                        }
                    }
                    let url = URL(string: "https://example.invalid/responses")!
                    let (bytes, response) = try await http.bytes(from: url)
                    return try (bytes, #require(response as? HTTPURLResponse))
                }
            }

            func model(for prompt: String) -> String? { prompts[prompt] }

            func waitFor(_ prompt: String) async throws {
                let deadline = ContinuousClock.now + .seconds(35)
                while prompts[prompt] == nil, .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
                try #require(prompts[prompt] != nil, "Codex did not send \(prompt).")
            }

            func waitForCancellation() async throws {
                let deadline = ContinuousClock.now + .seconds(5)
                while !cancelled, .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
                try #require(cancelled, "The Mac did not cancel the pending request when the route ended.")
            }
        }

        private final class SharedCodexResponse: URLProtocol, @unchecked Sendable {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                let headers = ["Content-Type": "text/event-stream"]
                guard let url = request.url,
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
                else { return }
                let message = #"{"type":"output_text","text":"AGENTVM_SHARED_OK","annotations":[]}"#
                let item = """
                    {"id":"msg_fixture","type":"message","role":"assistant","status":"completed","content":[\(message)]}
                    """
                let responseID = #""id":"resp_fixture""#
                let delta = #"{"output_index":0,"content_index":0,"item_id":"msg_fixture","delta":"AGENTVM_SHARED_OK"}"#
                let open = """
                    {"id":"msg_fixture","type":"message","role":"assistant","status":"in_progress","content":[]}
                    """
                let totals = #""input_tokens":1,"output_tokens":1,"total_tokens":2"#
                let details = """
                    "input_tokens_details":{"cached_tokens":0},"output_tokens_details":{"reasoning_tokens":0}
                    """
                let usage = "{\(totals),\(details)}"
                let created = #"{"response":{\#(responseID),"status":"in_progress","output":[]}}"#
                let completed = """
                    {"response":{\(responseID),"status":"completed","output":[\(item)],"usage":\(usage)}}
                    """
                let events: [(String, String)] = [
                    ("response.created", created),
                    ("response.output_item.added", #"{"output_index":0,"item":\#(open)}"#),
                    ("response.output_text.delta", delta),
                    ("response.output_item.done", #"{"output_index":0,"item":\#(item)}"#),
                    ("response.completed", completed),
                ]
                let frames = events.map { name, value in
                    "event: \(name)\ndata: {\"type\":\"\(name)\",\(value.dropFirst())\n\n"
                }.joined()
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(frames.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }
    }
#endif
