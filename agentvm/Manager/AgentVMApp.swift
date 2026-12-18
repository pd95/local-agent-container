import AppKit
import CryptoKit
import Darwin
import SwiftUI

@main
enum AgentVMEntry {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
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

    @MainActor
    private static func runVirtualMachine(_ arguments: [String]) {
        do {
            let provisionsGuest = arguments.count == 7 && arguments.last == "provision"
            guard arguments.count == 6 || provisionsGuest, let id = UUID(uuidString: arguments[2]),
                let boot = UUID(uuidString: arguments[3])
            else {
                throw AgentVMError("Invalid VM startup arguments.")
            }
            let library = VMLibrary(root: URL(filePath: arguments[1], directoryHint: .isDirectory))
            let record = try library.read(VMRecord.self, from: library.instance(id).appending(path: "vm.json"))
            guard record.id == id else { throw AgentVMError("The saved VM identity changed.") }
            let offline = arguments[5] == "offline"
            let provisioning: VMGuestProvisioning?
            if provisionsGuest {
                provisioning = try initialGuestAccount(for: record, in: library, offline: offline)
            } else {
                provisioning = nil
            }
            let runner = VMRunner(
                runtime: VMRuntime(library: library, record: record), bootID: boot,
                showOnStart: arguments[4] == "console", connected: arguments[5] == "online",
                provisioning: provisioning)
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
        for record: VMRecord, in library: VMLibrary, offline: Bool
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
            try requireProofAccount(proofAccount, record: record, library: library, offline: offline)
        }
        return settings
    }

    private static func requireProofAccount(
        _ account: VMGuestAccount, record: VMRecord, library: VMLibrary, offline: Bool
    ) throws {
        #if DEBUG
            struct Reservation: Decodable {
                let vmID: UUID
                let machineIdentifier: Data
            }
            let checkout = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            let key = Data(checkout.resolvingSymlinksInPath().path.utf8)
            let suffix = SHA256.hash(data: key).prefix(8).map { String(format: "%02x", $0) }.joined()
            let caches = try FileManager.default.url(
                for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let proofRoot = caches.appending(path: "avm-proof-\(suffix)", directoryHint: .isDirectory)
            let workspace = library.root
            let allowedWorkspaces = ["base-work", "test-run-work"].map { proofRoot.appending(path: $0).path }
            let marker = workspace.appending(path: ".proof-owner")
            let reservation = workspace.appending(path: ".prepared-vm.json")
            let owner = Data("AgentVM assisted restore proof v1\n".utf8) + key
            guard offline, allowedWorkspaces.contains(workspace.path), !account.remoteLogin,
                record.baseRevisionID == nil, record.guestAccount == nil, record.supportsGuestAccount
            else {
                throw AgentVMError("Initial guest account settings require the offline macOS 27 proof workspace.")
            }
            try library.requireOwnedDirectory(workspace)
            _ = try VMFileIdentity(of: marker)
            _ = try VMFileIdentity(of: reservation)
            let identity = library.instance(record.id).appending(path: "identity")
            guard try Data(contentsOf: marker) == owner,
                let reserved = try? library.read(Reservation.self, from: reservation), reserved.vmID == record.id,
                try Data(contentsOf: identity) == reserved.machineIdentifier
            else {
                throw AgentVMError("Initial guest account settings could not be verified for this proof VM.")
            }
        #else
            throw AgentVMError("Initial guest account settings are available in the Debug proof build.")
        #endif
    }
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
