import AppKit
import CryptoKit
import Darwin
import SwiftUI

@main
enum AgentVMEntry {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        #if DEBUG
            if let scope = ProcessInfo.processInfo.environment["AGENTVM_SSH_PROOF_ASKPASS"] {
                runBootstrapAskpass(arguments, scope: scope)
            }
        #endif
        switch arguments.first {
        case "--command":
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task { await VMCommand.run(Array(arguments.dropFirst())) }
            app.run()
        case "--run-vm":
            runVirtualMachine(arguments)
        case "--restore-vm":
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task { await VMRestoreWorker.run(arguments: arguments) }
            app.run()
        default:
            AgentVMApp.main()
        }
    }

    #if DEBUG
        private static func runBootstrapAskpass(_ arguments: [String], scope: String) -> Never {
            var stdin = stat()
            guard UUID(uuidString: scope) != nil, arguments.count == 1,
                arguments[0].hasPrefix(GuestSSHBootstrapRequest.username + "@"),
                arguments[0].trimmingCharacters(in: .whitespaces).hasSuffix("'s password:"),
                fstat(STDIN_FILENO, &stdin) == 0, stdin.st_mode & S_IFMT == S_IFIFO
            else { exit(EXIT_FAILURE) }
            let output = FileHandle.standardOutput
            do {
                try FileHandle.standardError.write(contentsOf: Data("askpass-ready-\(scope)\n".utf8))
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
    #endif

    @MainActor
    private static func runVirtualMachine(_ arguments: [String]) {
        do {
            let options = Array(arguments.dropFirst(6))
            let proofs = options.compactMap(VMPrivateSetupProof.init(rawValue:))
            let privateNetworkProof = proofs.first
            let provisionsGuest = options.contains("provision")
            guard arguments.count >= 6, proofs.count <= 1, Set(options).count == options.count,
                proofs.count + (provisionsGuest ? 1 : 0) == options.count,
                privateNetworkProof == nil || provisionsGuest == (privateNetworkProof == .install),
                let id = UUID(uuidString: arguments[2]), let boot = UUID(uuidString: arguments[3])
            else {
                throw AgentVMError("Invalid VM startup arguments.")
            }
            let library = VMLibrary(root: URL(filePath: arguments[1], directoryHint: .isDirectory))
            let record = try library.read(VMRecord.self, from: library.instance(id).appending(path: "vm.json"))
            guard record.id == id else { throw AgentVMError("The saved VM identity changed.") }
            let offline = arguments[5] == "offline"
            try checkPrivateNetworkProof(
                record, in: library, boot: boot, offline: offline, proof: privateNetworkProof)
            let provisioning: VMGuestProvisioning?
            if provisionsGuest {
                provisioning = try initialGuestAccount(
                    for: record, in: library, offline: offline, proof: privateNetworkProof)
            } else {
                provisioning = nil
            }
            let runner = VMRunner(
                runtime: VMRuntime(library: library, record: record), bootID: boot,
                showOnStart: arguments[4] == "console", connected: arguments[5] == "online",
                provisioning: provisioning, privateNetworkProof: privateNetworkProof)
            let application = NSApplication.shared
            application.setActivationPolicy(.accessory)
            application.delegate = runner
            withExtendedLifetime(runner) { application.run() }
            withExtendedLifetime(runner) { exit(runner.exitCode) }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func initialGuestAccount(
        for record: VMRecord, in library: VMLibrary, offline: Bool, proof: VMPrivateSetupProof?
    ) throws -> VMGuestProvisioning {
        let input = FileHandle.standardInput
        defer { try? input.close() }
        var stdin = stat()
        guard fstat(input.fileDescriptor, &stdin) == 0, stdin.st_mode & S_IFMT == S_IFIFO,
            let data = try input.read(upToCount: VMGuestProvisioning.maximumInputBytes + 1),
            data.count <= VMGuestProvisioning.maximumInputBytes,
            let settings = try? JSONDecoder().decode(VMGuestProvisioning.self, from: data)
        else {
            throw AgentVMError("Could not read the initial guest password from AgentVM.")
        }
        if let proofAccount = settings.proofAccount {
            try requireProofAccount(proofAccount, record: record, library: library, offline: offline, proof: proof)
        } else if proof == .install {
            throw AgentVMError("The SSH proof requires a disposable guest account.")
        }
        return settings
    }

    private static func requireProofAccount(
        _ account: VMGuestAccount, record: VMRecord, library: VMLibrary, offline: Bool, proof: VMPrivateSetupProof?
    ) throws {
        #if DEBUG
            if proof == .install {
                guard account.remoteLogin, account.username == GuestSSHBootstrapRequest.username,
                    try VMRuntime(library: library, record: record).hasBootstrapQuarantine()
                else { throw AgentVMError("The temporary SSH account is only available in a quarantined proof VM.") }
                try requireOwnedProofWorkspace(
                    record, in: library, offline: offline, allowed: [VMPrivateSetupProof.install.workspace])
            } else {
                guard !account.remoteLogin else {
                    throw AgentVMError("This proof must leave guest Remote Login off.")
                }
                try requireOwnedProofWorkspace(
                    record, in: library, offline: offline, allowed: ["base-work", "test-run-work"])
            }
        #else
            throw AgentVMError("Initial guest account settings are available in the Debug proof build.")
        #endif
    }

    private static func checkPrivateNetworkProof(
        _ record: VMRecord, in library: VMLibrary, boot: UUID, offline: Bool, proof: VMPrivateSetupProof?
    ) throws {
        #if DEBUG
            guard let proof else {
                let workspace = VMPrivateSetupProof.network.workspace
                guard let expected = try? proofRoot().directory.appending(path: workspace) else { return }
                var root = stat()
                var proof = stat()
                if stat(library.root.path, &root) == 0, lstat(expected.path, &proof) == 0,
                    root.st_dev == proof.st_dev, root.st_ino == proof.st_ino
                {
                    throw AgentVMError("Only the private network proof can boot its working copy.")
                }
                return
            }
            try requireOwnedProofWorkspace(record, in: library, offline: offline, allowed: [proof.workspace])
            let ticket = library.root.appending(path: ".private-network-boot.json")
            _ = try VMFileIdentity(of: ticket)
            let reserved = try library.read(VMPrivateSetupTicket.self, from: ticket)
            guard reserved.bootID == boot, reserved.proof == proof else {
                throw AgentVMError("This boot is not reserved for the private network proof.")
            }
        #else
            if proof != nil { throw AgentVMError("The private network proof is available in the Debug build.") }
        #endif
    }

    #if DEBUG
        private static func proofRoot() throws -> (directory: URL, owner: Data) {
            let checkout = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            let key = Data(checkout.resolvingSymlinksInPath().path.utf8)
            let suffix = SHA256.hash(data: key).prefix(8).map { String(format: "%02x", $0) }.joined()
            let caches = try FileManager.default.url(
                for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            return (
                caches.appending(path: "avm-proof-\(suffix)", directoryHint: .isDirectory),
                Data("AgentVM assisted restore proof v1\n".utf8) + key
            )
        }

        private static func requireOwnedProofWorkspace(
            _ record: VMRecord, in library: VMLibrary, offline: Bool, allowed: [String]
        ) throws {
            struct Reservation: Decodable {
                let vmID: UUID
                let machineIdentifier: Data
            }
            let proof = try proofRoot()
            let workspace = library.root
            let allowedWorkspaces = allowed.map { proof.directory.appending(path: $0).path }
            let marker = workspace.appending(path: ".proof-owner")
            let reservation = workspace.appending(path: ".prepared-vm.json")
            guard offline, allowedWorkspaces.contains(workspace.standardizedFileURL.path),
                record.baseRevisionID == nil, record.guestAccount == nil, record.supportsGuestAccount
            else {
                throw AgentVMError("This operation requires its offline macOS 27 proof workspace.")
            }
            try library.requireOwnedDirectory(proof.directory)
            try library.requireOwnedDirectory(workspace)
            _ = try VMFileIdentity(of: marker)
            _ = try VMFileIdentity(of: reservation)
            let identity = library.instance(record.id).appending(path: "identity")
            guard try Data(contentsOf: marker) == proof.owner,
                let reserved = try? library.read(Reservation.self, from: reservation), reserved.vmID == record.id,
                try Data(contentsOf: identity) == reserved.machineIdentifier
            else {
                throw AgentVMError("The prepared VM could not be verified for this proof.")
            }
        }
    #endif
}

struct AgentVMApp: App {
    var body: some Scene {
        Window("AgentVM", id: "manager") {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                ManagerView(library: .configured())
                    .frame(minWidth: 580, minHeight: 380)
            }
        }
        .defaultSize(width: 820, height: 560)
    }
}
