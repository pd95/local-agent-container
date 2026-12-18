#if DEBUG
    import Darwin
    import Foundation

    @MainActor
    struct VMSetupSSHClient {
        let runtime: VMRuntime
        let bootID: UUID
        let endpoint: VMPrivateSetupEndpoint
        let username: String
        let pinDirectory: URL
        private let scope = UUID()

        private var knownHosts: URL { pinDirectory.appending(path: "known_hosts") }

        private var options: [String] {
            [
                "-F", "/dev/null", "-4", "-T", "-o", "ProxyCommand=" + netcat.joined(separator: " "),
                "-o", "ConnectTimeout=3", "-o", "ClearAllForwardings=yes",
                "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes",
                "-o", "GlobalKnownHostsFile=/dev/null", "-o", "UserKnownHostsFile=./known_hosts",
                "-o", "HostKeyAlias=\(VMSetupSSHAskpass.hostAlias(for: scope))", "-o", "HostKeyAlgorithms=ssh-ed25519",
                "-o", "UpdateHostKeys=no", "-o", "VerifyHostKeyDNS=no",
            ]
        }

        private var netcat: [String] {
            [
                "/usr/bin/nc", "-4", "-n", "-v", "-O", "-b", endpoint.interfaceName, "-s", endpoint.hostAddress,
                "-G", "3", endpoint.guestAddress, "22",
            ]
        }

        private var destination: [String] { ["-l", username, endpoint.guestAddress] }

        func enrollHostKey() async throws {
            guard !FileManager.default.fileExists(atPath: knownHosts.path) else {
                throw AgentVMError("The SSH proof pin already exists.")
            }
            let command =
                options + [
                    "-o", "StrictHostKeyChecking=accept-new", "-o", "BatchMode=yes",
                    "-o", "PreferredAuthentications=none",
                ] + destination + ["/usr/bin/false"]
            let deadline = ContinuousClock.now + .seconds(24)
            var diagnostic = ""
            repeat {
                let reply = try await run(command, timeout: .seconds(5))
                let printable = reply.diagnostic.unicodeScalars.filter { (32...126).contains($0.value) }
                diagnostic = String(printable.prefix(400))
                if FileManager.default.fileExists(atPath: knownHosts.path) { break }
                try await Task.sleep(for: .milliseconds(400))
            } while ContinuousClock.now < deadline
            guard FileManager.default.fileExists(atPath: knownHosts.path) else {
                let message = "The guest’s temporary SSH service did not supply a host key."
                throw AgentVMError(diagnostic.isEmpty ? message : "\(message) \(diagnostic)")
            }
            _ = try VMFileIdentity(of: knownHosts)
            let pin = try String(contentsOf: knownHosts, encoding: .utf8).split(separator: "\n")
            guard pin.count == 1, pin[0].contains(" ssh-ed25519 ") else {
                throw AgentVMError("The private guest did not supply a single Ed25519 SSH identity.")
            }
        }

        func installAndArm(_ request: GuestSSHBootstrapRequest, password: String) async throws {
            guard request.vmID == runtime.record.id, request.bootID == bootID, request.username == username else {
                throw AgentVMError("The guest installation request does not match the current setup session.")
            }
            let mount = "/Volumes/My Shared Files/AgentVM Setup/AgentVM-Guest.app/Contents/MacOS/AgentVM-Guest"
            let nonce = request.nonce.uuidString
            let ready = "guest-ready-\(nonce)"
            let command = """
                i=0
                until [ "$(/usr/bin/stat -f %Su /dev/console)" = '\(username)' ]; do
                    [ "$i" -lt 20 ] || exit 1
                    /bin/sleep 1
                    i=$((i + 1))
                done
                printf '%s\n' '\(ready)' &&
                /usr/bin/sudo -k -S -p '' -- /bin/sh -c \
                "exec '\(mount)' --ssh-bootstrap-proof arm '\(nonce)' </dev/null" &&
                '\(mount)' --ssh-bootstrap-proof install '\(nonce)' </dev/null
                """
            let arguments =
                options + [
                    "-o", "StrictHostKeyChecking=yes", "-o", "PubkeyAuthentication=no",
                    "-o", "KbdInteractiveAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
                    "-o", "PreferredAuthentications=password",
                ] + destination + [command]
            guard let executable = Bundle.main.executableURL else {
                throw AgentVMError("Could not locate the proof password helper.")
            }
            let exchange = PasswordExchange(executable: executable, password: password, ready: ready)
            let reply = try await run(arguments, timeout: .seconds(32), exchange: exchange)
            guard reply.sentAdministratorPassword else {
                throw AgentVMError("The private SSH install did not complete (exit \(reply.status)).")
            }
        }

        func refusedConnection() async throws -> Bool {
            let arguments = ["-z"] + Array(netcat.dropFirst())
            let reply = try await run(arguments, timeout: .seconds(6), executablePath: "/usr/bin/nc")
            return reply.status != 0 && reply.diagnostic.contains("Connection refused")
        }

        private struct PasswordExchange {
            let executable: URL
            let password: String
            let ready: String
        }

        private struct Reply {
            let status: Int32
            let diagnostic: String
            let sentAdministratorPassword: Bool
        }

        private func run(
            _ arguments: [String], timeout: Duration, executablePath: String = "/usr/bin/ssh",
            exchange: PasswordExchange? = nil
        ) async throws -> Reply {
            try validateCurrentEndpoint()
            var directory = stat()
            guard lstat(pinDirectory.path, &directory) == 0, directory.st_uid == geteuid(),
                directory.st_mode & S_IFMT == S_IFDIR, directory.st_mode & 0o077 == 0
            else { throw AgentVMError("Could not verify the private SSH setup directory.") }
            let process = Process()
            process.executableURL = URL(filePath: executablePath)
            process.currentDirectoryURL = pinDirectory
            process.arguments = arguments
            let input = Pipe()
            let output = Pipe()
            let diagnostic = Pipe()
            process.standardInput = exchange == nil ? FileHandle.nullDevice : input.fileHandleForReading
            process.standardOutput = output
            process.standardError = diagnostic
            var environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            if let exchange {
                environment["SSH_ASKPASS"] = exchange.executable.path
                environment["SSH_ASKPASS_REQUIRE"] = "force"
                environment[VMSetupSSHAskpass.scopeKey] = scope.uuidString
                environment[VMSetupSSHAskpass.usernameKey] = username
                guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                    throw AgentVMError("Could not protect the proof password pipe.")
                }
            }
            process.environment = environment
            for pipe in [output, diagnostic] {
                let descriptor = pipe.fileHandleForReading.fileDescriptor
                guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
                    throw AgentVMError("Could not configure bounded SSH proof output.")
                }
            }
            try process.run()
            defer { try? input.fileHandleForWriting.close() }
            do {
                return try await readReply(
                    process, input: input, output: output, errorOutput: diagnostic, timeout: timeout,
                    exchange: exchange)
            } catch {
                try? input.fileHandleForWriting.close()
                if process.isRunning {
                    process.terminate()
                    await Task { @MainActor in
                        let deadline = ContinuousClock.now + .seconds(2)
                        while process.isRunning, ContinuousClock.now < deadline {
                            try? await Task.sleep(for: .milliseconds(50))
                        }
                    }.value
                }
                if process.isRunning { throw AgentVMError("The owned SSH process did not exit after cancellation.") }
                throw error
            }
        }

        private func readReply(
            _ process: Process, input: Pipe, output: Pipe, errorOutput: Pipe, timeout: Duration,
            exchange: PasswordExchange?
        ) async throws -> Reply {
            var stderr = Data()
            var stdout = Data()
            var sentLogin = false
            var sentAdministrator = false
            let limit = ContinuousClock.now + timeout
            let askpassMarker = VMSetupSSHAskpass.readyMarker(for: scope)
            repeat {
                let running = process.isRunning
                try readAvailable(output.fileHandleForReading, into: &stdout)
                try readAvailable(errorOutput.fileHandleForReading, into: &stderr)
                let diagnosticLines = String(decoding: stderr, as: UTF8.self).split(separator: "\n")
                let authReady = diagnosticLines.contains(Substring(askpassMarker))
                if let exchange, !sentLogin, authReady {
                    try validateCurrentEndpoint()
                    try input.fileHandleForWriting.write(contentsOf: Data("\(exchange.password)\n".utf8))
                    sentLogin = true
                }
                if let exchange, sentLogin, !sentAdministrator,
                    String(decoding: stdout, as: UTF8.self).split(separator: "\n").contains(Substring(exchange.ready))
                {
                    try validateCurrentEndpoint()
                    try input.fileHandleForWriting.write(contentsOf: Data("\(exchange.password)\n".utf8))
                    try input.fileHandleForWriting.close()
                    sentAdministrator = true
                }
                if !running {
                    return Reply(
                        status: process.terminationStatus, diagnostic: String(decoding: stderr, as: UTF8.self),
                        sentAdministratorPassword: sentAdministrator)
                }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < limit
            throw AgentVMError("The private SSH command reached its deadline.")
        }

        private func validateCurrentEndpoint() throws {
            var address = in_addr()
            guard GuestSSHBootstrapRequest.supportsUsername(username),
                let boot = runtime.status(), boot.id == bootID, boot.privateSetupEndpoint == endpoint,
                !boot.networkConnected, let expiry = boot.privateSetupLeaseUntil,
                expiry > ProcessInfo.processInfo.systemUptime + 3,
                inet_pton(AF_INET, endpoint.guestAddress, &address) == 1,
                inet_pton(AF_INET, endpoint.hostAddress, &address) == 1,
                endpoint.interfaceName.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) }),
                endpoint.interfaceIndex != 0, if_nametoindex(endpoint.interfaceName) == endpoint.interfaceIndex
            else { throw AgentVMError("The verified private setup link changed or expired.") }
        }

        private func readAvailable(_ handle: FileHandle, into data: inout Data) throws {
            var buffer = [UInt8](repeating: 0, count: 1024)
            while data.count < 16_384 {
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count)
                }
                if count == 0 || (count < 0 && errno == EAGAIN) { return }
                guard count > 0 else { throw AgentVMError("Could not read the private SSH proof response.") }
                data.append(contentsOf: buffer.prefix(count))
            }
            throw AgentVMError("The private SSH proof response exceeded its limit.")
        }
    }
#endif
