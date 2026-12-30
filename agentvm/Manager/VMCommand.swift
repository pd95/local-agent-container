import AppKit
import Darwin
import Foundation
import Virtualization

@MainActor
enum VMCommand {
    static func run(_ arguments: [String]) async {
        do {
            try await execute(arguments)
            exit(EXIT_SUCCESS)
        } catch is CancellationError {
            exit(130)
        } catch {
            FileHandle.standardError.write(Data("AgentVM: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func execute(_ arguments: [String]) async throws {
        if arguments.first == "chatgpt" {
            try await VMChatGPTCommand.run(Array(arguments.dropFirst()))
            return
        }
        let library = VMLibrary.configured()
        guard VZVirtualMachine.isSupported else {
            throw AgentVMError("This Mac cannot run AgentVM virtual machines.")
        }
        guard let action = arguments.first else { throw AgentVMError("Specify a VM command.") }
        let options = Array(arguments.dropFirst())
        switch action {
        case "manager":
            guard options.isEmpty else { throw AgentVMError("Use agentctl vm manager without arguments.") }
            try await VMManagerActivation.open(library)
        case "list":
            guard options.isEmpty else { throw AgentVMError("The list command takes no options.") }
            for record in try library.records() where record.temporaryTest != true { print(record.name) }
        case "base":
            try await base(options, library: library)
        case "create":
            try await create(options, library: library)
        case "share":
            try await VMShareCommand.run(options, library: library)
        case "start", "status", "stop", "console", "exec", "codex", "xcode-mcp":
            guard options.count >= 2, options[0] == "--name" else {
                throw AgentVMError("Use \(action) --name NAME.")
            }
            let extra = options.dropFirst(2)
            let waitForStop = action == "stop" && extra.elementsEqual(["--wait"])
            let showDetails = action == "status" && extra.elementsEqual(["--details"])
            guard
                extra.isEmpty || waitForStop || showDetails
                    || ["start", "exec", "codex", "xcode-mcp"].contains(action)
            else {
                throw AgentVMError("Use \(action) --name NAME. See agentctl vm --help for startup options.")
            }
            let name = options[1]
            var record = try findVM(named: name, in: library.records(), library: library)
            if action == "start", record.refreshSourceRevisionID != nil {
                let store = VMBaseStore(library: library)
                if let revisions = try? store.revisions() {
                    record = try store.recoverPublishedRefresh(record, in: revisions)
                }
            }
            let runtime = VMRuntime(library: library, record: record)
            switch action {
            case "start":
                let flags = try VMStartFlags(extra)
                var password: String?
                if flags.password {
                    guard try runtime.startRequirement().needsPassword, runtime.status() == nil else {
                        throw AgentVMError("This VM is not waiting for guest account setup.")
                    }
                    password = try readGuestPassword()
                }
                let started = try await runtime.startWithGuestSetup(
                    showConsole: !flags.headless, offline: flags.offline ? true : nil, password: password,
                    guestCommands: flags.guestCommands, requiresGuestCommands: flags.wait,
                    skipGuestUpdate: flags.skipGuestUpdate
                ) { print($0.rawValue) }
                if let warning = started.boot.startupWarning { print(warning) }
                if flags.wait {
                    try await VMGuestCommandClient.wait(for: runtime, boot: started.boot, seconds: flags.timeout)
                }
            case "exec":
                let request = try GuestExecRequest(extra)
                guard let boot = runtime.status() else { throw AgentVMError("Start the selected VM first.") }
                let status = try await VMGuestCommandClient.run(request, in: runtime, boot: boot)
                exit(status)
            case "codex":
                if extra.elementsEqual(["--disable-relay"]) {
                    try await disableSavedRelay(runtime)
                    return
                }
                guard let boot = runtime.status() else { throw AgentVMError("Start the selected VM first.") }
                let status = try await VMGuestCodexClient.run(extra, in: runtime, boot: boot)
                exit(status)
            case "xcode-mcp":
                let policy = try VMGuestXcodeMCP.parse(extra)
                guard let boot = runtime.status(), boot.liveXcodeMCP() != nil else {
                    throw AgentVMError("Start the VM and check Xcode MCP status with vm status --name NAME.")
                }
                let operation = try VMGuestXcodeMCP(runtime: runtime, boot: boot, policy: policy)
                let status = try await operation.apply()
                print("Xcode MCP: \(status.summary)")
            case "status":
                if let boot = runtime.status() {
                    let network =
                        boot.privateSetupLeaseUntil != nil
                        ? "private during setup" : (boot.networkConnected ? "connected" : "disconnected")
                    print("VM: running\nNetwork: \(network)")
                    for request in boot.attention(for: record.id) {
                        print("Attention: \(request.message) \(request.action).")
                    }
                    if let hint = boot.shutdownHint, boot.shutdown == nil || boot.shutdown == .forcing {
                        print("Shutdown: \(hint)")
                    }
                    print("AgentVM-Guest: \(boot.guestStatus)")
                    if let reading = boot.liveComputerName() {
                        print("Guest computer name: \(reading.computer ?? "Unavailable")")
                        print("Bonjour hostname: \(reading.local.map { $0 + ".local" } ?? "Unavailable")")
                        let target = GuestComputerName(vm: record.id, name: record.name)
                        if target.isValid, !reading.matches(target) {
                            print("Requested computer name: \(target.computer)")
                            print("Requested Bonjour hostname: \(target.local).local")
                        }
                        if let guidance = reading.guidance(for: target) {
                            print(guidance)
                        }
                    }
                    if let settings = boot.liveSessionSettings() {
                        print("Automatic login: \(settings.automaticLogin.text)")
                        print("Lock screen password: \(settings.idleLockPassword.text)")
                        print("Screen saver: \(settings.screenSaverText)")
                        print("Display off: \(settings.displayOffText)")
                    }
                    if let report = boot.liveGuestBuild() {
                        if let offered = report.offered { print("Guest in AgentVM Setup: \(offered.label)") }
                        if showDetails {
                            print("Installed Guest details: \(report.installed.details)")
                            if let offered = report.offered { print("Setup Guest details: \(offered.details)") }
                        }
                    }
                    if record.supportsAgentVMGuest, let guidance = boot.guestGuidance { print(guidance) }
                    if let hint = boot.clockHint() { print(hint) }
                    print("Guest commands: \(boot.guestCommandReadiness?.title ?? "Disabled")")
                    if boot.guestCommandReadiness == .revoked { print(VMGuestCommandReadiness.recovery) }
                    if let mcp = boot.liveXcodeMCP() {
                        print("Selected Xcode: \(mcp.installation)")
                        print("Xcode MCP: \(mcp.summary)")
                        if mcp.permission == .ordinary {
                            print("Open the console and click the hammer in the guest’s menu bar for Xcode requests.")
                        }
                    } else {
                        print("Xcode MCP: Unverified · Check the selected Xcode and update AgentVM-Guest if needed.")
                    }
                    if let relay = boot.relay { print("Relay: \(relay.detail)") }
                } else {
                    print(VMFileLock.isHeld(at: runtime.lock) ? "VM: starting or stopping" : "VM: stopped")
                }
                if runtime.automaticSetupAccount != nil {
                    print("Guest setup: \(automaticSetupStatus(runtime))")
                }
                if showDetails { VMShareCommand.list(runtime) }
            case "stop":
                if waitForStop, record.temporaryClone == true {
                    throw AgentVMError("Use stop without --wait for temporary VMs removed after clean shutdown.")
                }
                guard let boot = runtime.status() else {
                    guard !VMFileLock.isHeld(at: runtime.lock) else {
                        throw AgentVMError("The VM is starting or stopping. Try again in a moment.")
                    }
                    if waitForStop, !runtime.hasCleanShutdown() {
                        throw AgentVMError("The VM is stopped, but AgentVM cannot verify a clean shutdown.")
                    }
                    print("VM: stopped")
                    return
                }
                if boot.shutdown == nil { try runtime.request(.stop, boot: boot) }
                if waitForStop {
                    try await runtime.waitForCleanShutdown(
                        bootID: boot.id, ignoringAttempt: boot.shutdown == nil ? boot.shutdownID : nil)
                    print("VM: stopped cleanly")
                } else {
                    let hint = boot.shutdown == nil ? nil : boot.shutdownHint
                    print(hint ?? "Guest shutdown requested. Check vm status for progress.")
                }
            default:
                guard let boot = runtime.status() else { throw AgentVMError("Start the VM first.") }
                try runtime.request(.console, boot: boot)
            }
        default:
            throw AgentVMError("Unknown VM command “\(action)”. See agentctl vm --help.")
        }
    }

    private static func disableSavedRelay(_ runtime: VMRuntime) async throws {
        try runtime.disableRelay()
        let deadline = ContinuousClock.now + .seconds(5)
        while runtime.status()?.relay?.runnerActive == true {
            guard .now < deadline else {
                throw AgentVMError("Saved relay permission removed. The VM runner is still stopping the relay.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        if runtime.status()?.relay?.phase == .command {
            print("Saved relay permission removed. Stop the active relay from its Mac command or AgentVM-Guest.")
        } else {
            print("Saved relay permission removed.")
        }
    }

    static func findVM(named name: String, in records: [VMRecord], library: VMLibrary) throws -> VMRecord {
        let visible = records.filter { $0.temporaryTest != true }
        let exact = visible.filter { $0.name == name }
        let key = library.canonicalName(name)
        let matches = exact.isEmpty ? visible.filter { library.canonicalName($0.name) == key } : exact
        guard let record = matches.first else { throw AgentVMError("No VM named “\(name)”.") }
        guard matches.count == 1 else {
            throw AgentVMError("More than one VM matches “\(name)”. Check the exact name with agentctl vm list.")
        }
        return record
    }

    private static func base(_ arguments: [String], library: VMLibrary) async throws {
        let store = VMBaseStore(library: library)
        if arguments == ["list"] {
            for revision in try store.currentRevisions() { print(revision.name) }
            return
        }
        if arguments.first == "test" {
            try await baseTest(Array(arguments.dropFirst()), library: library)
            return
        }
        guard arguments.count == 5, arguments[0] == "save", arguments[1] == "--vm", arguments[3] == "--name" else {
            throw AgentVMError("Use vm base list or vm base save --vm NAME --name BASE.")
        }
        let sourceName = arguments[2]
        let baseName = arguments[4]
        let source = try findVM(named: sourceName, in: library.records(), library: library)
        let saved = try await Task.detached(priority: .userInitiated) {
            try store.save(source: source, name: baseName)
        }.value
        print("Saved base \(saved.name)")
    }

    private static func baseTest(_ arguments: [String], library: VMLibrary) async throws {
        guard (2...3).contains(arguments.count), arguments[0] == "--name" else {
            throw AgentVMError("Use vm base test --name BASE. See agentctl vm --help for test controls.")
        }
        let name = arguments[1]
        let key = library.canonicalName(name)
        let matching = try VMBaseStore(library: library).currentRevisions().first {
            library.canonicalName($0.name) == key
        }
        guard let base = matching else { throw AgentVMError("No base named “\(name)”.") }
        let store = VMBaseTestStore(library: library)
        switch arguments.dropFirst(2).first {
        case nil:
            try await store.run(base) { print($0.title) }
            printGuestDetails(try store.journal(base.id))
        case "--check-again":
            try await store.checkAgain(base.id) { print($0.title) }
            printGuestDetails(try store.journal(base.id))
        case "--status":
            guard let test = try store.journal(base.id) else {
                print("No test run for \(base.name)")
                return
            }
            print(test.phase.title)
            if let message = test.message { print(message) }
            printGuestDetails(test)
        case "--console":
            try store.request(.console, for: base.id)
        case "--stop":
            try store.request(.stop, for: base.id)
        case "--discard":
            try await store.discard(base.id)
        default:
            throw AgentVMError("Unknown test control. See agentctl vm --help.")
        }
    }

    private static func printGuestDetails(_ test: VMBaseTest?) {
        guard test?.phase == .passed else { return }
        guard let details = test?.guestDetails else {
            print("Guest details unavailable.")
            return
        }
        print("macOS: \(details.macOSSummary)")
        print("Free Guest Storage: \(details.freeStorageSummary)")
        print("Tools at standard installation paths:")
        print("  Xcode: \(details.xcode.summary)")
        print("  Command Line Tools: \(details.commandLineTools.summary)")
        print("  Homebrew: \(details.homebrew.summary)")
    }

    private static func create(_ arguments: [String], library: VMLibrary) async throws {
        let options = try parseCreation(arguments)
        if let baseName = options.base {
            guard options.image == nil, options.diskGiB == nil, !options.hasGuestOptions else {
                throw AgentVMError("The base supplies the disk and guest settings. Use --ipsw to set up a new account.")
            }
            let key = library.canonicalName(baseName)
            guard
                let base = try VMBaseStore(library: library).currentRevisions().first(where: {
                    library.canonicalName($0.name) == key
                })
            else {
                throw AgentVMError("No base named “\(baseName)”. Use agentctl vm base list to see saved bases.")
            }
            var settings = VMCloneOptions(base: base)
            settings.name = options.name
            settings.cpuCount = options.cpuCount ?? settings.cpuCount
            settings.memoryGiB = options.memoryGiB ?? settings.memoryGiB
            settings.networkOnStart = options.networkOnStart ?? settings.networkOnStart
            settings.guestCommandsOnStart = options.guestCommands == true
            let record = try await VMCloneStore(library: library).createVM(from: base, options: settings)
            print("Created VM \(record.name) (stopped)")
            return
        }

        guard options.guestCommands == nil else {
            throw AgentVMError("Use --exec with --base, or configure guest commands after initial setup.")
        }
        if options.installGuest, options.enableSSH {
            throw AgentVMError("Choose automatic guest installation or permanent Remote Login.")
        }
        if options.installGuest, options.guestUser == nil || !options.passwordFromInput {
            throw AgentVMError("Use --guest-user NAME together with --password-stdin.")
        }
        var settings = VMCreation()
        settings.image = options.image
        settings.name = options.name
        settings.diskGiB = options.diskGiB ?? settings.diskGiB
        settings.cpuCount = options.cpuCount ?? settings.cpuCount
        settings.memoryGiB = options.memoryGiB ?? settings.memoryGiB
        settings.networkOnStart = options.networkOnStart
        let image = try settings.validatedImage()
        var password: String?
        if options.hasGuestOptions {
            guard let username = options.guestUser, options.passwordFromInput else {
                throw AgentVMError("Use --guest-user NAME together with --password-stdin.")
            }
            let info = try await VMRestoreImageInfo.load(image)
            guard info.offersGuestAccount else {
                throw AgentVMError("Guest account setup requires a macOS 27 or later restore image.")
            }
            let account = VMGuestAccount(
                fullName: options.guestFullName ?? username, username: username, remoteLogin: options.enableSSH,
                installGuestAutomatically: options.installGuest ? true : nil)
            try account.validateAutomaticSetup()
            let supplied = try readGuestPassword()
            _ = try account.startOptions(password: supplied)
            settings.guestAccount = account
            password = supplied
        }
        let attempt = try library.begin(settings)
        let record = try await VMRestore(library: library).run(attempt)
        print("Created VM \(record.name)")
        let started = try await VMRuntime(library: library, record: record).startWithGuestSetup(
            showConsole: true, password: password
        ) { print($0.rawValue) }
        if let warning = started.boot.startupWarning { print(warning) }
    }

    private static func automaticSetupStatus(_ runtime: VMRuntime) -> String {
        if VMFileLock.isHeld(at: runtime.privateSetupLock) { return "in progress" }
        switch (try? runtime.startRequirement()) ?? .isolated {
        case .normal: return "complete"
        case .guestPassword, .automaticPassword: return "waiting for the guest password"
        case .verifyGuestSetup: return "ready to finish verification"
        case .isolated: return "isolated pending SSH cleanup verification"
        }
    }

    private struct CreationOptions {
        var image: URL?
        var base: String?
        var name = ""
        var diskGiB: Int?
        var cpuCount: Int?
        var memoryGiB: Int?
        var networkOnStart: Bool?
        var guestCommands: Bool?
        var guestUser: String?
        var guestFullName: String?
        var passwordFromInput = false
        var enableSSH = false
        var installGuest = false

        var hasGuestOptions: Bool {
            guestUser != nil || guestFullName != nil || passwordFromInput || enableSSH || installGuest
        }
    }

    private static func parseCreation(_ arguments: [String]) throws -> CreationOptions {
        var settings = CreationOptions()
        var remaining = arguments[...]
        while let flag = remaining.popFirst() {
            if flag == "--password-stdin" {
                settings.passwordFromInput = true
                continue
            }
            if flag == "--enable-ssh" {
                settings.enableSSH = true
                continue
            }
            if flag == "--install-guest" {
                settings.installGuest = true
                continue
            }
            guard let value = remaining.popFirst() else { throw AgentVMError("Missing value for \(flag).") }
            switch flag {
            case "--ipsw": settings.image = URL(filePath: value)
            case "--base": settings.base = value
            case "--name": settings.name = value
            case "--disk-gib": settings.diskGiB = try wholeNumber(value, flag: flag)
            case "--cpu": settings.cpuCount = try wholeNumber(value, flag: flag)
            case "--memory-gib": settings.memoryGiB = try wholeNumber(value, flag: flag)
            case "--guest-user": settings.guestUser = value
            case "--guest-full-name": settings.guestFullName = value
            case "--network":
                guard value == "connected" || value == "disconnected" else {
                    throw AgentVMError("Use --network connected or --network disconnected.")
                }
                settings.networkOnStart = value == "connected"
            case "--exec":
                guard settings.guestCommands == nil, value == "enabled" || value == "disabled" else {
                    throw AgentVMError("Use --exec enabled or --exec disabled once.")
                }
                settings.guestCommands = value == "enabled"
            default: throw AgentVMError("Unknown creation option “\(flag)”.")
            }
        }
        return settings
    }

    static func readGuestPassword(from input: FileHandle = .standardInput) throws -> String {
        guard isatty(input.fileDescriptor) == 0 else {
            throw AgentVMError("Supply the guest password through standard input.")
        }
        var data = Data()
        let limit = VMGuestProvisioning.maximumPasswordBytes + 2
        while data.count <= limit {
            let next = try input.read(upToCount: limit + 1 - data.count)
            guard let next, !next.isEmpty else { break }
            data.append(next)
            if data.firstIndex(of: 0x0a) != nil { break }
        }
        if data.last == 0x0a { data.removeLast() }
        if data.last == 0x0d { data.removeLast() }
        guard !data.isEmpty, data.count <= VMGuestProvisioning.maximumPasswordBytes,
            let password = String(data: data, encoding: .utf8), !password.contains("\n"), !password.contains("\r")
        else {
            throw AgentVMError("Supply one UTF-8 guest password of up to 256 bytes.")
        }
        return password
    }

    private static func wholeNumber(_ value: String, flag: String) throws -> Int {
        guard let number = Int(value), number > 0 else {
            throw AgentVMError("Enter a positive whole number for \(flag).")
        }
        return number
    }
}

struct VMStartFlags {
    var headless = false
    var offline = false
    var password = false
    var guestCommands: Bool?
    var skipGuestUpdate = false
    var wait = false
    var timeout = 120

    init(_ arguments: ArraySlice<String>) throws {
        var remaining = arguments
        var seen = Set<String>()
        while let option = remaining.popFirst() {
            guard seen.insert(option).inserted else { throw AgentVMError("Specify \(option) only once.") }
            switch option {
            case "--headless": headless = true
            case "--no-network": offline = true
            case "--no-guest-update": skipGuestUpdate = true
            case "--password-stdin": password = true
            case "--allow-exec", "--no-exec":
                guard guestCommands == nil else { throw AgentVMError("Choose --allow-exec or --no-exec.") }
                guestCommands = option == "--allow-exec"
            case "--wait-for-guest": wait = true
            case "--guest-timeout":
                guard let value = remaining.popFirst(), let seconds = Int(value), (1...3600).contains(seconds) else {
                    throw AgentVMError("Use a guest timeout of 1 to 3600 seconds.")
                }
                timeout = seconds
            default: throw AgentVMError("Unknown start option “\(option)”. See agentctl vm --help.")
            }
        }
        guard wait || !seen.contains("--guest-timeout") else {
            throw AgentVMError("--guest-timeout requires --wait-for-guest.")
        }
        guard !wait || guestCommands != false else {
            throw AgentVMError("--wait-for-guest requires guest command access.")
        }
    }
}
