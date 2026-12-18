#if DEBUG
    import Darwin
    import Foundation

    @MainActor
    enum GuestSSHBootstrap {
        private static let volume = URL(filePath: "/Volumes/My Shared Files", directoryHint: .isDirectory)
        private static let result =
            volume.appending(path: GuestSSHBootstrapRequest.shareName, directoryHint: .isDirectory)

        static func run(_ arguments: [String]) async -> Never {
            do {
                let source = volume.appending(path: "AgentVM Setup/AgentVM-Guest.app")
                guard Bundle.main.bundleURL.standardizedFileURL.path == source.standardizedFileURL.path,
                    arguments.count == 2, let nonce = UUID(uuidString: arguments[1])
                else { throw Failure("This command requires the signed setup mount and a proof nonce.") }
                let request = try readRequest(GuestSSHBootstrapRequest.requestFilename)
                guard request.nonce == nonce, GuestSSHBootstrapRequest.supportsUsername(request.username) else {
                    throw Failure("The SSH bootstrap request is invalid.")
                }
                switch arguments[0] {
                case "arm":
                    try arm(request)
                case "install":
                    try await install(request)
                case "retire":
                    try await retire(request)
                default:
                    throw Failure("Unknown SSH bootstrap proof action.")
                }
                exit(EXIT_SUCCESS)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(EXIT_FAILURE)
            }
        }

        private static func install(_ request: GuestSSHBootstrapRequest) async throws {
            guard geteuid() != 0, NSUserName() == request.username, consoleUserMatches(request.username) else {
                throw Failure("The temporary setup account needs a signed-in desktop to launch AgentVM-Guest.")
            }
            try await GuestInstall.installAndOpen(openAtLogin: true)
            try JSONEncoder().encode(request).write(
                to: result.appending(path: GuestSSHBootstrapRequest.installFilename), options: .atomic)
        }

        private static func arm(_ request: GuestSSHBootstrapRequest) throws {
            guard geteuid() == 0, consoleUserMatches(request.username), let executable = Bundle.main.executableURL
            else {
                throw Failure("The guest retirement job needs the approved guest administrator and desktop.")
            }
            let configuration: [String: Any] = [
                "Label": "local.agentctl.ssh-proof.\(request.nonce.uuidString.lowercased())",
                "ProgramArguments": [executable.path, "--ssh-bootstrap-proof", "retire", request.nonce.uuidString],
                "RunAtLoad": true,
            ]
            let file = plistURL(for: request)
            let data = try PropertyListSerialization.data(fromPropertyList: configuration, format: .xml, options: 0)
            try data.write(to: file, options: .withoutOverwriting)
            do {
                try requireSuccess("/bin/launchctl", ["bootstrap", "system", file.path])
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }

        private static func retire(_ request: GuestSSHBootstrapRequest) async throws {
            guard geteuid() == 0 else {
                throw Failure("The temporary retirement job needs guest administrator access.")
            }
            defer { try? FileManager.default.removeItem(at: plistURL(for: request)) }
            let deadline = ContinuousClock.now + .seconds(35)
            var installed = false
            while ContinuousClock.now < deadline {
                if (try? readRequest(GuestSSHBootstrapRequest.installFilename)) == request {
                    installed = true
                    break
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            let service = "system/com.openssh.sshd"
            try requireSuccess("/bin/launchctl", ["disable", service])
            if try command("/bin/launchctl", ["print", service]).status == 0 {
                try requireSuccess("/bin/launchctl", ["bootout", service])
            }
            let disabled = try command("/bin/launchctl", ["print-disabled", "system"])
            let pattern = #""com\.openssh\.sshd"\s+=>\s+(disabled|true)\b"#
            guard disabled.status == 0, disabled.output.range(of: pattern, options: .regularExpression) != nil,
                try command("/bin/launchctl", ["print", service]).status != 0
            else { throw Failure("Could not verify that guest Remote Login is off.") }
            let kernel = try command("/usr/sbin/sysctl", ["-n", "kern.bootsessionuuid"])
            let bootName = kernel.output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard kernel.status == 0, let bootID = UUID(uuidString: bootName) else {
                throw Failure("Could not identify the guest kernel boot.")
            }
            let receipt = GuestSSHBootstrapReceipt(
                request: request, kernelBootID: bootID, installed: installed, remoteLoginOff: true)
            try JSONEncoder().encode(receipt).write(
                to: result.appending(path: GuestSSHBootstrapRequest.receiptFilename), options: .atomic)
            try await Task.sleep(for: .seconds(8))
            try requireSuccess("/sbin/shutdown", ["-h", "now"])
        }

        private static func consoleUserMatches(_ username: String) -> Bool {
            var info = stat()
            guard stat("/dev/console", &info) == 0, let entry = getpwuid(info.st_uid) else { return false }
            return String(cString: entry.pointee.pw_name) == username
        }

        private static func plistURL(for request: GuestSSHBootstrapRequest) -> URL {
            URL(filePath: "/private/var/run/local.agentctl.ssh-proof.\(request.nonce.uuidString.lowercased()).plist")
        }

        private static func readRequest(_ filename: String) throws -> GuestSSHBootstrapRequest {
            let url = result.appending(path: filename)
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure("The private setup request is missing.") }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096,
                let data = try handle.read(upToCount: 4097), data.count <= 4096
            else { throw Failure("The private setup request is invalid.") }
            return try JSONDecoder().decode(GuestSSHBootstrapRequest.self, from: data)
        }

        private static func requireSuccess(_ path: String, _ arguments: [String]) throws {
            guard try command(path, arguments).status == 0 else {
                throw Failure("The guest could not complete a private setup operation.")
            }
        }

        private static func command(_ path: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
            let process = Process()
            process.executableURL = URL(filePath: path)
            process.arguments = arguments
            process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
            let output = Pipe()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            try output.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        private struct Failure: LocalizedError {
            let errorDescription: String?
            init(_ message: String) { errorDescription = message }
        }
    }
#endif
