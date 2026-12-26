import AppKit
import CryptoKit
import Darwin
import Dispatch
import SwiftUI

@main
enum AgentVMEntry {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let environment = ProcessInfo.processInfo.environment
        if let scope = environment[VMSetupSSHAskpass.scopeKey] {
            VMSetupSSHAskpass.run(arguments, scope: scope, username: environment[VMSetupSSHAskpass.usernameKey])
        }
        switch arguments.first {
        case "--command":
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let command = Array(arguments.dropFirst())
            let work = Task { await VMCommand.run(command) }
            let signals = ["chatgpt", "codex"].contains(command.first ?? "") ? interruptible(work) : []
            withExtendedLifetime(signals) { app.run() }
        case "--run-vm":
            runVirtualMachine(arguments)
        case "--restore-vm":
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task { await VMRestoreWorker.run(arguments: arguments) }
            app.run()
        default:
            if environment["XCTestConfigurationFilePath"] == nil, !VMManagerActivation.shared.claim() { return }
            if environment["XCTestConfigurationFilePath"] == nil {
                VMAttentionNotifications.shared.register(in: .configured())
            }
            AgentVMApp.main()
        }
    }

    private static func interruptible(_ task: Task<Void, Never>) -> [any DispatchSourceSignal] {
        [SIGINT, SIGTERM, SIGHUP, SIGQUIT].map { number in
            _ = signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { task.cancel() }
            source.resume()
            return source
        }
    }

    @MainActor
    private static func runVirtualMachine(_ arguments: [String]) {
        do {
            let options = Array(arguments.dropFirst(6))
            let proofs = options.compactMap(VMPrivateSetupProof.init(rawValue:))
            let privateNetworkProof = proofs.first
            let provisionsGuest = options.contains("provision")
            let developerTools = options.contains("developer-tools")
            let authorizesCLT = options.contains("authorize-clt")
            let guestCommands = options.contains("guest-commands")
            let skipGuestUpdate = options.contains("no-guest-update")
            guard arguments.count >= 6, proofs.count <= 1, Set(options).count == options.count,
                proofs.count + (provisionsGuest ? 1 : 0) + (developerTools ? 1 : 0) + (authorizesCLT ? 1 : 0)
                    + (guestCommands ? 1 : 0) + (skipGuestUpdate ? 1 : 0)
                    == options.count,
                !guestCommands || (!provisionsGuest && !developerTools && privateNetworkProof == nil),
                !developerTools || privateNetworkProof == nil || privateNetworkProof == .verify,
                !authorizesCLT || (developerTools && !provisionsGuest && privateNetworkProof == nil),
                privateNetworkProof == nil || provisionsGuest == (privateNetworkProof == .install),
                let id = UUID(uuidString: arguments[2]), let boot = UUID(uuidString: arguments[3])
            else {
                throw AgentVMError("Invalid VM startup arguments.")
            }
            let library = VMLibrary(root: URL(filePath: arguments[1], directoryHint: .isDirectory))
            let record = try library.read(VMRecord.self, from: library.instance(id).appending(path: "vm.json"))
            guard record.id == id else { throw AgentVMError("The saved VM identity changed.") }
            let offline = arguments[5] == "offline"
            try checkPrivateNetworkProof(record, in: library, offline: offline, proof: privateNetworkProof)
            let provisioning: VMGuestProvisioning?
            if provisionsGuest {
                provisioning = try initialGuestAccount(
                    for: record, in: library, offline: offline, proof: privateNetworkProof)
            } else {
                provisioning = nil
            }
            let cltGrant =
                authorizesCLT ? readCLTGrant(vm: id, boot: boot, temporary: record.temporaryTest == true) : nil
            let runner = VMRunner(
                runtime: VMRuntime(library: library, record: record), bootID: boot,
                showOnStart: arguments[4] == "console", connected: arguments[5] == "online",
                provisioning: provisioning, privateNetworkProof: privateNetworkProof, developerTools: developerTools,
                cltGrant: cltGrant, startsGuestCommands: guestCommands, skipGuestUpdate: skipGuestUpdate)
            let application = NSApplication.shared
            application.setActivationPolicy(.accessory)
            VMAttentionNotifications.shared.register(in: library)
            application.delegate = runner
            withExtendedLifetime(runner) { application.run() }
            withExtendedLifetime(runner) { exit(runner.exitCode) }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func readCLTGrant(vm: UUID, boot: UUID, temporary: Bool) -> GuestCLTAuthorization.Grant? {
        let input = FileHandle.standardInput
        defer { try? input.close() }
        var stdin = stat()
        guard !temporary, fstat(input.fileDescriptor, &stdin) == 0, stdin.st_mode & S_IFMT == S_IFIFO,
            let bytes = try? input.read(upToCount: GuestCLTAuthorization.maximumBytes + 1),
            bytes.count <= GuestCLTAuthorization.maximumBytes,
            let grant = try? JSONDecoder().decode(GuestCLTAuthorization.Grant.self, from: bytes),
            grant.vm == vm, grant.request.job == boot, grant.isValid
        else { return nil }
        return grant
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
        } else if proof == .install, record.guestAccount?.installGuestAutomatically != true {
            throw AgentVMError("The SSH proof requires a disposable guest account.")
        }
        return settings
    }

    private static func requireProofAccount(
        _ account: VMGuestAccount, record: VMRecord, library: VMLibrary, offline: Bool, proof: VMPrivateSetupProof?
    ) throws {
        #if DEBUG
            if proof == .install {
                guard account.remoteLogin, GuestSSHBootstrapRequest.supportsUsername(account.username),
                    try VMRuntime(library: library, record: record).hasBootstrapQuarantine()
                else { throw AgentVMError("The temporary SSH account is only available in a quarantined proof VM.") }
                try requireOwnedProofWorkspace(
                    record, in: library, offline: offline, allowed: [VMPrivateSetupProof.install.workspace])
            } else {
                guard !account.remoteLogin else {
                    throw AgentVMError("This proof must leave guest Remote Login off.")
                }
                try requireOwnedProofWorkspace(
                    record, in: library, offline: offline,
                    allowed: ["base-work", "base-refresh-work", "base-fork-work", "test-run-work"])
            }
        #else
            throw AgentVMError("Initial guest account settings are available in the Debug proof build.")
        #endif
    }

    private static func checkPrivateNetworkProof(
        _ record: VMRecord, in library: VMLibrary, offline: Bool, proof: VMPrivateSetupProof?
    ) throws {
        if record.guestAccount?.installGuestAutomatically == true, let proof, proof != .network {
            guard offline, record.supportsGuestAccount, record.baseRevisionID == nil, record.temporaryTest != true
            else {
                throw AgentVMError("Automatic setup requires an isolated, standalone macOS 27 or later VM.")
            }
            return
        }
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
        #else
            if proof != nil { throw AgentVMError("The private network proof is available in the Debug build.") }
        #endif
    }

    #if DEBUG
        static func permitsClipboardProof(in library: VMLibrary) -> Bool {
            permitsProof("automatic-guest", in: library)
        }

        static func permitsInstallerDownloadProof(in library: VMLibrary) -> Bool {
            permitsProof("installer-library", in: library, assistedProof: "console-free")
        }

        static func permitsOpenAIRouteProof(in library: VMLibrary) -> Bool {
            permitsProof("openai-route", in: library)
        }

        static func permitsRelayConnectivityProof(in library: VMLibrary) -> Bool {
            permitsProof("openai-route", in: library, assistedProof: "openai-live")
        }

        private static func permitsProof(_ name: String, in library: VMLibrary, assistedProof: String? = nil) -> Bool {
            guard ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == (assistedProof ?? name),
                let proof = try? proofRoot(),
                library.root.standardizedFileURL.path == proof.directory.appending(path: "\(name)-work").path,
                (try? library.requireOwnedDirectory(library.root)) != nil
            else { return false }
            return (try? Data(contentsOf: library.root.appending(path: ".proof-owner"))) == proof.owner
        }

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

@MainActor
final class VMManagerActivation: NSObject {
    static let shared = VMManagerActivation()
    private static let center = DistributedNotificationCenter.default()
    private static let request = Notification.Name("local.agentctl.AgentVM.Manager.open")
    private static let response = Notification.Name("local.agentctl.AgentVM.Manager.opened")
    private static let lock = FileManager.default.temporaryDirectory.appending(
        path: "local.agentctl.AgentVM.manager.lock")
    private var lease: VMFileLock?
    private var reopen: (() -> Void)?
    private var libraryID: String?
    private var pendingReply: (pid: pid_t, matching: Bool)?

    private static func identity(_ root: URL) -> String {
        let path = root.standardizedFileURL.resolvingSymlinksInPath().path
        return Data(SHA256.hash(data: Data(path.utf8))).base64EncodedString()
    }

    func claim() -> Bool {
        do {
            lease = try VMFileLock(at: Self.lock)
            Self.center.addObserver(
                self, selector: #selector(activate(_:)), name: Self.request, object: nil,
                suspensionBehavior: .deliverImmediately)
            return true
        } catch {
            if VMFileLock.isHeld(at: Self.lock) {
                Self.center.post(name: Self.request, object: nil, userInfo: nil)
            } else {
                NSAlert(error: error).runModal()
            }
            return false
        }
    }

    func register(_ library: VMLibrary, open: OpenWindowAction) {
        libraryID = Self.identity(library.root)
        reopen = { open(id: "manager") }
    }

    @objc private func activate(_ notification: Notification) {
        guard let reopen, let libraryID else { return }
        let matching = notification.userInfo?["library"] as? String == libraryID
        if let window = NSApp.windows.first(where: { $0.toolbar?.identifier == "AgentVM.ManagerToolbar" }),
            window.isVisible || window.isMiniaturized
        {
            if window.isMiniaturized { window.deminiaturize(nil) }
            (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
        } else {
            reopen()
        }
        NSApp.activate()
        if let token = notification.object as? String {
            Self.center.post(name: Self.response, object: token, userInfo: ["matching": matching, "pid": getpid()])
        }
    }

    static func open(_ library: VMLibrary) async throws {
        let client = VMManagerActivation()
        let token = UUID().uuidString
        center.addObserver(
            client, selector: #selector(receive(_:)), name: response, object: token,
            suspensionBehavior: .deliverImmediately)
        defer { center.removeObserver(client) }
        if !VMFileLock.isHeld(at: lock) {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.allowsRunningApplicationSubstitution = false
            if VMLibrary.hasEnvironmentOverride() {
                config.environment = ["AGENTVM_STATE_DIR": library.root.path]
            }
            _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
        }
        let deadline = ContinuousClock.now + .seconds(8)
        let id = identity(library.root)
        while .now < deadline {
            center.post(name: request, object: token, userInfo: ["library": id])
            try await Task.sleep(for: .milliseconds(200))
            if let reply = client.pendingReply {
                guard let manager = NSRunningApplication(processIdentifier: reply.pid),
                    manager.bundleURL?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
                else { throw AgentVMError("Could not identify the VM Manager process.") }
                if NSApp.isActive { NSApp.yieldActivation(to: manager) }
                _ = manager.activate(from: .current)
                guard reply.matching else {
                    throw AgentVMError("Manager is open with a different library. Check its Library Options.")
                }
                return
            }
        }
        throw AgentVMError("Could not confirm that VM Manager opened. Check the AgentVM window.")
    }

    @objc private func receive(_ notification: Notification) {
        guard let pid = notification.userInfo?["pid"] as? NSNumber,
            let matching = notification.userInfo?["matching"] as? Bool
        else { return }
        pendingReply = (pid.int32Value, matching)
    }
}

struct AgentVMApp: App {
    @State private var library = VMLibrary.configured()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("AgentVM", id: "manager") {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                ManagerView(library: library, onLibraryChange: changeLibrary)
                    .id(library.root)
                    .frame(minWidth: 580, minHeight: 380)
                    .onAppear { VMManagerActivation.shared.register(library, open: openWindow) }
            }
        }
        .defaultSize(width: 820, height: 560)
        .windowToolbarStyle(.unified)
    }

    private var changeLibrary: ((VMLibrary.Selection, URL) throws -> Void)? {
        guard !VMLibrary.hasEnvironmentOverride() else { return nil }
        return { selection, previous in
            guard library.root == previous else {
                throw AgentVMError("The current library changed. Choose the library again.")
            }
            library = try VMLibrary.choose(selection)
        }
    }
}
