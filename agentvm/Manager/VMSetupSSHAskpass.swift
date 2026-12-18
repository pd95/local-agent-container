#if DEBUG
    import Darwin
    import Foundation

    enum VMSetupSSHAskpass {
        static let scopeKey = "AGENTVM_SSH_PROOF_ASKPASS"
        static let usernameKey = "AGENTVM_SSH_PROOF_USERNAME"

        static func hostAlias(for scope: UUID) -> String { "agentvm-\(scope.uuidString.lowercased())" }

        static func readyMarker(for scope: UUID) -> String { "askpass-ready-\(scope.uuidString)" }

        static func run(_ arguments: [String], scope: String, username: String?) -> Never {
            var stdin = stat()
            guard let scope = UUID(uuidString: scope), let username,
                GuestSSHBootstrapRequest.supportsUsername(username),
                arguments == ["\(username)@\(hostAlias(for: scope))'s password: "],
                fstat(STDIN_FILENO, &stdin) == 0, stdin.st_mode & S_IFMT == S_IFIFO
            else { exit(EXIT_FAILURE) }
            let output = FileHandle.standardOutput
            do {
                try FileHandle.standardError.write(contentsOf: Data("\(readyMarker(for: scope))\n".utf8))
                var password = Data()
                while password.count <= VMGuestProvisioning.maximumPasswordBytes {
                    var byte: UInt8 = 0
                    guard Darwin.read(STDIN_FILENO, &byte, 1) == 1 else { exit(EXIT_FAILURE) }
                    if byte == 0x0a {
                        guard !password.isEmpty else { exit(EXIT_FAILURE) }
                        password.append(byte)
                        try output.write(contentsOf: password)
                        exit(EXIT_SUCCESS)
                    }
                    guard byte != 0, byte != 0x0d else { exit(EXIT_FAILURE) }
                    password.append(byte)
                }
            } catch {
                exit(EXIT_FAILURE)
            }
            exit(EXIT_FAILURE)
        }
    }
#endif
