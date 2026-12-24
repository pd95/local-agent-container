import Darwin
import Foundation
import Testing

@testable import AgentVM

#if DEBUG
    extension VMGuestCommandProofTests {
        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-live"))
        func runsSignedOutDesktopCodexAndRestoresItsDefault() async throws {
            let installers = checkout.appending(path: "agentvm/.build/openai-proof-installers")
            let codex = installers.appending(path: "codex-package-aarch64-apple-darwin.tar.gz")
            let desktop = installers.appending(path: "chatgpt-desktop.zip")
            try #require(FileManager.default.fileExists(atPath: codex.path), "Stage the full Codex release archive.")
            try #require(FileManager.default.fileExists(atPath: desktop.path), "Stage the official ChatGPT app zip.")
            try await withOpenAIRouteProofVMs(["Desktop"]) { runtimes, progress in
                let runtime = runtimes[0]
                let boot = try await startOpenAIRouteProofVM(runtime)
                let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec"]
                progress.title = "Installing the signed Codex CLI and ChatGPT app in the disposable VM…"
                try await prepareDesktopProof(runtime, exec: exec, codex: codex, desktop: desktop)
                progress.title = "Enable Relay in the VM toolbar, then use it as the default from AgentVM-Guest."
                try runtime.request(.console, boot: boot)
                let configured = """
                    file="$HOME/.codex/config.toml"
                    /usr/bin/grep -q '^model_provider *= *"agentvm_chatgpt_' "$file"
                    /usr/bin/grep -Eq '^web_search *= *"disabled"' "$file"
                    """
                try await waitForDesktopProof(
                    runtime, exec: exec, script: configured, step: "guest menu selects the relay as the default")
                try #require(runtime.status()?.relay?.phase == .ready)
                progress.title = "Checking a plain Codex turn with the new default…"
                let plain = """
                    exec "$HOME/.local/bin/codex" --no-daemon exec --skip-git-repo-check --json \\
                        'Reply with only PLAIN_RELAY_VERIFIED.'
                    """
                let reply = try await command(exec + [plain], in: runtime.library, seconds: 100)
                let (_, items) = try completedCodexTurn(reply)
                #expect(items.contains { $0["text"] as? String == "PLAIN_RELAY_VERIFIED" })
                let open = "/usr/bin/open \"$HOME/Applications/ChatGPT.app\""
                let launched = try await command(exec + [open], in: runtime.library)
                try #require(launched.status == 0, "\(launched.diagnostics)")
                progress.title = "Ask desktop Codex for DESKTOP, RELAY, and VERIFIED joined by underscores."
                let response = """
                    test ! -s "$HOME/.codex/auth.json"
                    /usr/bin/find "$HOME/.codex/sessions" -name '*.jsonl' -exec /usr/bin/awk '
                        /"role"[[:space:]]*:[[:space:]]*"assistant"/ && /"output_text"/ \\
                            && /DESKTOP_RELAY_VERIFIED/ { print "DESKTOP_RELAY_VERIFIED" }
                    ' {} + | /usr/bin/grep -qFx DESKTOP_RELAY_VERIFIED
                    """
                try await waitForDesktopProof(
                    runtime, exec: exec, script: response, step: "signed-out Desktop Codex receives a real reply")
                let laterEdit = "printf '\\n# desktop proof later edit\\n' >> \"$HOME/.codex/config.toml\""
                let written = try await command(exec + [laterEdit], in: runtime.library)
                try #require(written.status == 0)
                progress.title = "Choose Restore Previous Codex Default in AgentVM-Guest."
                let restored = """
                    file="$HOME/.codex/config.toml"
                    /usr/bin/grep -Eq '^model_provider *= *"openai"' "$file"
                    /usr/bin/grep -Eq '^model *= *"gpt-6.2-sol"' "$file"
                    /usr/bin/grep -Eq '^web_search *= *"cached"' "$file"
                    /usr/bin/grep -Fq '# desktop proof later edit' "$file"
                    ! /usr/bin/grep -Eq '^model_catalog_json|agentvm_chatgpt_' "$file"
                    """
                try await waitForDesktopProof(
                    runtime, exec: exec, script: restored, step: "previous settings return and the later edit survives")
                let latest = try #require(runtime.status())
                #expect(latest.id == boot.id && latest.networkAttached == false)
                let disabled = try await command(
                    ["codex", "--name", runtime.record.name, "--disable-relay"], in: runtime.library)
                #expect(disabled.status == 0, "\(disabled.diagnostics)")
            }
        }

        private func prepareDesktopProof(_ runtime: VMRuntime, exec: [String], codex: URL, desktop: URL) async throws {
            let installCLI = """
                bin="$HOME/.local/bin"
                release="$HOME/.codex/packages/standalone/releases/desktop-proof"
                mkdir -p "$bin" "$release" "$HOME/Applications"
                tar -xzf - -C "$release"
                test -f "$release/codex-package.json"
                /usr/bin/codesign --verify --strict \\
                  -R '=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"' "$release/bin/codex"
                ln -s "$release" "$HOME/.codex/packages/standalone/current"
                ln -s "$HOME/.codex/packages/standalone/current/bin/codex" "$bin/codex"
                printf '%s\\n' 'model_provider = "openai"' 'model = "gpt-6.2-sol"' 'web_search = "cached"' \\
                  > "$HOME/.codex/config.toml"
                test ! -e "$HOME/.codex/auth.json"
                """
            let cli = try await command(
                exec + [installCLI], in: runtime.library, input: Data(contentsOf: codex, options: .mappedIfSafe),
                seconds: 150, step: "installing the signed CLI")
            try #require(cli.status == 0, "\(cli.diagnostics)")
            let installDesktop = """
                archive=$(/usr/bin/mktemp -t agentvm-chatgpt)
                trap '/bin/rm -f "$archive"' EXIT
                /bin/cat > "$archive"
                /usr/bin/ditto -x -k "$archive" "$HOME/Applications"
                /usr/bin/codesign --verify --deep --strict \\
                  -R '=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"' \\
                  "$HOME/Applications/ChatGPT.app"
                """
            let app = try await command(
                exec + [installDesktop], in: runtime.library, input: Data(contentsOf: desktop, options: .mappedIfSafe),
                seconds: 150, step: "installing the signed desktop app")
            try #require(app.status == 0, "\(app.diagnostics)")
        }

        private func waitForDesktopProof(_ runtime: VMRuntime, exec: [String], script: String, step: String)
            async throws
        {
            let deadline = ContinuousClock.now + .seconds(210)
            repeat {
                let probe = try await command(exec + [script], in: runtime.library)
                if probe.status == 0 { return }
                try await Task.sleep(for: .seconds(2))
            } while .now < deadline
            throw AgentVMError("The desktop proof timed out during \(step).")
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-live"))
        func runsRealCodexAndAShellCommandInADisconnectedGuest() async throws {
            let archive = checkout.appending(
                path: "agentvm/.build/openai-proof-installers/codex-package-aarch64-apple-darwin.tar.gz")
            try #require(FileManager.default.fileExists(atPath: archive.path), "Stage the full Codex release archive.")
            let profilePath = ".codex"
            try await withOpenAIRouteProofVMs(["Live"]) { runtimes, progress in
                let runtime = runtimes[0]
                let boot = try await startOpenAIRouteProofVM(runtime)
                progress.title = "Installing the official Codex package in the disposable offline guest…"
                let installer = """
                    bin="$HOME/.local/bin"
                    standalone="$HOME/.codex/packages/standalone"
                    release="$standalone/releases/agentvm-proof-aarch64-apple-darwin"
                    mkdir -p "$bin" "$standalone/releases"
                    mkdir "$release"
                    tar -xzf - -C "$release"
                    test -f "$release/codex-package.json"
                    for binary in codex codex-code-mode-host; do
                      codesign --verify --strict \\
                        -R '=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"' \\
                        "$release/bin/$binary"
                    done
                    ln -s "$release" "$standalone/current"
                    ln -s "$standalone/current/bin/codex" "$bin/codex"
                    profile="$HOME/$1"
                    mkdir -p "$profile"
                    chmod 700 "$profile"
                    printf '%s\\n' '[tui]' 'fullscreen_transcript = false' > "$profile/config.toml"
                    printf '\\n[projects."%s"]\\ntrust_level = "trusted"\\n' "$HOME" >> "$profile/config.toml"
                    printf '%s\\n' '{"OPENAI_API_KEY":"synthetic-native-fixture"}' > "$HOME/.codex/auth.json"
                    cp "$profile/config.toml" "$HOME/agentvm-expected-config.toml"
                    cp "$HOME/.codex/auth.json" "$HOME/agentvm-expected-auth.json"
                    """
                let installed = try await command(
                    ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", installer, "proof", profilePath],
                    in: runtime.library, input: Data(contentsOf: archive, options: .mappedIfSafe), seconds: 130)
                try #require(installed.status == 0, "\(installed.diagnostics)")
                let versionArguments = [
                    "exec", "--name", runtime.record.name, "--", "/bin/sh", "-c",
                    "\"$HOME/.local/bin/codex\" --version",
                ]
                let version = try await command(versionArguments, in: runtime.library)
                try #require(version.status == 0 && version.text.contains("codex-cli "), "\(version.diagnostics)")
                progress.title = "Running Codex with the Mac’s ChatGPT plan and checking its guest shell command…"
                let prompt =
                    "Call the shell tool to run `echo AGENTVM_PROOF_SHELL > \"$HOME/agentvm-codex-proof.txt\"`. "
                    + "Then reply with AGENTVM_PROOF_FINAL. The file must be created using the shell tool."
                let catalog = try await command(["chatgpt", "models"], in: runtime.library, seconds: 45)
                try #require(catalog.status == 0, "\(catalog.diagnostics)")
                let models = catalog.text.split(whereSeparator: \.isNewline).map(String.init)
                let model = try #require(models.contains("gpt-6.2-sol") ? "gpt-6.2-sol" : models.first)
                let arguments = [
                    "codex", "--name", runtime.record.name, "--online", "--model", model, "--",
                    "--config", "approval_policy=\"never\"", "exec", "--sandbox", "workspace-write",
                    "--skip-git-repo-check", "--json",
                ]
                let response = try await command(arguments + [prompt], in: runtime.library, seconds: 180)
                let (thread, items) = try completedCodexTurn(response)
                let completed = items.contains {
                    $0["type"] as? String == "agent_message"
                        && ($0["text"] as? String)?.contains("AGENTVM_PROOF_FINAL") == true
                }
                let final = items.filter { $0["type"] as? String == "agent_message" }
                    .compactMap { $0["text"] as? String }.joined(separator: "\n")
                #expect(completed, "Model \(model) returned: \(final.prefix(320))")
                let verification = """
                    profile="$HOME/\(profilePath)"
                    cmp -s "$profile/config.toml" "$HOME/agentvm-expected-config.toml" &&
                    cmp -s "$HOME/.codex/auth.json" "$HOME/agentvm-expected-auth.json" &&
                    cat "$HOME/agentvm-codex-proof.txt"
                    """
                let clean = try await command(
                    ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-c", verification],
                    in: runtime.library)
                let trace = items.compactMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
                    .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
                #expect(
                    clean.status == 0 && clean.text == "AGENTVM_PROOF_SHELL\n",
                    "\(clean.diagnostics)\nCodex proof items:\n\(trace.prefix(2500))")
                progress.title = "Resuming the same Codex thread through a fresh offline route…"
                let followup = "What marker did I originally ask you to write? Answer from the conversation."
                let resumed = try await command(
                    arguments + ["resume", thread, followup], in: runtime.library, seconds: 180)
                let (resumedThread, resumedItems) = try completedCodexTurn(resumed)
                #expect(resumedThread == thread)
                let retainedContext = resumedItems.contains {
                    $0["type"] as? String == "agent_message"
                        && ($0["text"] as? String)?.contains("AGENTVM_PROOF_SHELL") == true
                }
                #expect(retainedContext)
                let preserved = try await command(
                    ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-c", verification], in: runtime.library)
                #expect(preserved.status == 0)
                let alternate = try #require(
                    models.first(where: { $0 != model }), "The TTY proof needs two models in the signed-in catalog.")
                progress.title = "Switching models inside one interactive offline Codex session…"
                try await verifyLiveModelSwitch(runtime, from: model, to: alternate)
                progress.title = "Using the live ChatGPT connection from native guest Codex…"
                try await verifyLiveSharedCodex(runtime, profile: profilePath)
                #expect(runtime.status()?.id == boot.id && runtime.status()?.networkAttached == false)
                progress.title = "Checking the saved relay across a connected headless restart…"
                try await verifySavedRelay(runtime, offlineBoot: boot)
            }
        }

        private func verifySavedRelay(_ runtime: VMRuntime, offlineBoot: VMBoot) async throws {
            let name = runtime.record.name
            let cli = ["exec", "--name", name, "--"]
            let user = try await command(cli + ["/usr/bin/id", "-u"], in: runtime.library)
            try #require(user.status == 0)
            let uid = try #require(UInt32(user.text.trimmingCharacters(in: .whitespacesAndNewlines)))
            let account = try VMChatGPTCommand.selectedRelayAccount()
            let permission = VMRelayAuthorization(
                id: UUID(), vm: runtime.record.id, registration: account.id, guestUser: uid)
            try runtime.authorizeRelay(permission)
            try await verifySavedRelayTurn(runtime, cli: cli, boot: offlineBoot)
            try await retireUnavailableGuest(runtime)

            let connected = try await runtime.start(showConsole: false, offline: false)
            try #require(connected.id != offlineBoot.id && connected.networkConnected)
            try await VMGuestCommandClient.wait(for: runtime, boot: connected, seconds: 85)
            try await verifySavedRelayTurn(runtime, cli: cli, boot: connected)
            let internet = [
                "/usr/bin/curl", "--silent", "--fail", "--output", "/dev/null", "--max-time", "15",
                "https://www.apple.com/",
            ]
            let access = try await command(cli + internet, in: runtime.library, seconds: 20)
            #expect(access.status == 0, "\(access.diagnostics)")
            let loopbackOnly = """
                port=$(/usr/bin/sed -nE 's@.*base_url="http://127[.]0[.]0[.]1:([0-9]+)/v1".*@\\1@p' \\
                  "$HOME/.codex/\(GuestOpenAIRoute.profileFile)")
                interface=$(/sbin/route -n get default | /usr/bin/awk '$1 == "interface:" { print $2 }')
                address=$(/usr/sbin/ipconfig getifaddr "$interface")
                test -n "$port" && test -n "$address"
                /usr/bin/nc -z -G 2 127.0.0.1 "$port"
                ! /usr/bin/nc -z -G 2 "$address" "$port"
                """
            let local = try await command(cli + ["/bin/sh", "-ec", loopbackOnly], in: runtime.library)
            #expect(local.status == 0, "\(local.diagnostics)")
            try await verifyRelaySurvivesNetworkChange(runtime, cli: cli, boot: connected)
            let revoked = try await command(["codex", "--name", name, "--disable-relay"], in: runtime.library)
            try #require(revoked.status == 0, "\(revoked.diagnostics)")
            #expect(try runtime.relayAuthorization() == nil)
            #expect(runtime.status()?.relay?.runnerActive != true && runtime.status()?.networkAttached == true)
        }

        private func verifyRelaySurvivesNetworkChange(_ runtime: VMRuntime, cli: [String], boot: VMBoot) async throws {
            let digest = ["/bin/sh", "-c", "/usr/bin/shasum \"$HOME/.codex/\(GuestOpenAIRoute.profileFile)\""]
            let before = try await command(cli + digest, in: runtime.library)
            try #require(before.status == 0)
            try runtime.request(.detachRelayProofNetwork, boot: boot)
            let detached = try await waitForRelayNetwork(runtime, boot: boot, attached: false)
            try await verifySavedRelayTurn(runtime, cli: cli, boot: detached)
            try runtime.request(.attachRelayProofNetwork, boot: boot)
            let attached = try await waitForRelayNetwork(runtime, boot: boot, attached: true)
            let after = try await command(cli + digest, in: runtime.library)
            #expect(after.status == 0 && after.output == before.output)
            try await verifySavedRelayTurn(runtime, cli: cli, boot: attached)
        }

        private func waitForRelayNetwork(_ runtime: VMRuntime, boot: VMBoot, attached: Bool) async throws -> VMBoot {
            let deadline = ContinuousClock.now + .seconds(12)
            repeat {
                let current = try #require(runtime.status())
                try #require(current.id == boot.id && current.relay?.phase == .ready)
                if current.networkConnected == attached, current.networkAttached == attached { return current }
                try await Task.sleep(for: .milliseconds(150))
            } while .now < deadline
            throw AgentVMError("The proof VM did not apply the network change.")
        }

        private func verifySavedRelayTurn(_ runtime: VMRuntime, cli: [String], boot: VMBoot) async throws {
            let deadline = ContinuousClock.now + .seconds(55)
            while runtime.status()?.relay?.phase != .ready, .now < deadline {
                if runtime.status()?.relay?.phase == .unavailable { break }
                try await Task.sleep(for: .milliseconds(150))
            }
            let ready = try #require(runtime.status())
            try #require(ready.relay?.phase == .ready, "\(ready.relay?.detail ?? "Missing relay state.")")
            try #require(ready.id == boot.id && ready.networkAttached == boot.networkConnected)
            #expect(ready.consoleVisible == false)
            let script = """
                exec "$HOME/.local/bin/codex" --profile \(GuestOpenAIRoute.profileName) \\
                  exec --skip-git-repo-check --json 'Reply with AGENTVM_SAVED_OK. Use no tools.'
                """
            let result = try await command(cli + ["/bin/sh", "-ec", script], in: runtime.library, seconds: 100)
            let (_, items) = try completedCodexTurn(result)
            #expect(items.contains { ($0["text"] as? String)?.contains("AGENTVM_SAVED_OK") == true })
        }

        private func verifyLiveModelSwitch(_ runtime: VMRuntime, from initial: String, to alternate: String)
            async throws
        {
            let arguments = [
                "codex", "--name", runtime.record.name, "--online", "--tty", "--model", initial, "--",
                "Reply with the words PROOF and ALPHA joined by an underscore. No tools.",
            ]
            let terminal = try ProofGuestTerminal(
                command: checkout.appending(path: "agentctl"), library: runtime.library.root, vmArguments: arguments)
            defer { terminal.stop() }
            func submit(_ line: String) async throws {
                try terminal.write(Array(line.utf8))
                try await Task.sleep(for: .milliseconds(400))
                try terminal.write([13])
            }
            try await terminal.expect("PROOF_ALPHA", seconds: 120)
            try await submit("/model")
            try await terminal.expect("Select Model")
            try terminal.write([27])
            try await Task.sleep(for: .milliseconds(300))
            try await submit("/model \(alternate)")
            try await terminal.expect("Model changed to \(alternate)")
            try await submit("Reply with the words PROOF and BRAVO joined by an underscore. No tools.")
            try await terminal.expect("PROOF_BRAVO", seconds: 120)
            try await submit("!sleep 1; printf 'LOCAL_%s\\n' DONE")
            try await terminal.expect("LOCAL_DONE")
            try await terminal.expect("You ran")
            try await submit("/ps")
            try await terminal.expect("No background terminals running.")
            try await submit("/exit")
            try await terminal.expect("PROOF_RESTORED_0")
            try await terminal.awaitExit()
        }

        private func verifyLiveSharedCodex(_ runtime: VMRuntime, profile: String) async throws {
            let serve = ["codex", "--name", runtime.record.name, "--online", "--serve"]
            let result = try await command(serve, in: runtime.library, seconds: 25) { owner, output in
                let deadline = ContinuousClock.now + .seconds(55)
                while owner.isRunning, (try? Data(contentsOf: output).isEmpty) != false, .now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                let ready = try String(contentsOf: output, encoding: .utf8)
                try #require(ready.contains("ChatGPT on the Mac is ready"))
                let script = """
                    export CODEX_HOME="$HOME/\(profile)"
                    exec "$HOME/.local/bin/codex" --profile \(GuestOpenAIRoute.profileName) \\
                      exec --skip-git-repo-check --json "$1"
                    """
                let prompt = "Reply with AGENTVM, SHARED and LIVE joined with underscores. Use no tools."
                let request = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", script, "proof", prompt]
                let reply = try await command(request, in: runtime.library, seconds: 120, step: "live routed inference")
                let (_, items) = try completedCodexTurn(reply)
                #expect(
                    items.contains {
                        $0["type"] as? String == "agent_message"
                            && ($0["text"] as? String)?.contains("AGENTVM_SHARED_LIVE") == true
                    })
                owner.interrupt()
            }
            #expect(result.status == SIGINT || result.status == 128 + SIGINT)
        }
    }
#endif
