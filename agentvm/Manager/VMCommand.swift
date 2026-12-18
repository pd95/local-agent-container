import AppKit
import Foundation
import Virtualization

@MainActor
enum VMCommand {
    static func run(_ arguments: [String]) async {
        do {
            try await execute(arguments)
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data("AgentVM: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func execute(_ arguments: [String]) async throws {
        let library = VMLibrary.configured()
        guard VZVirtualMachine.isSupported else {
            throw AgentVMError("This Mac cannot run AgentVM virtual machines.")
        }
        guard let action = arguments.first else { throw AgentVMError("Specify a VM command.") }
        let options = Array(arguments.dropFirst())
        switch action {
        case "list":
            guard options.isEmpty else { throw AgentVMError("The list command takes no options.") }
            for record in try library.records() { print(record.name) }
        case "base":
            try await base(options, library: library)
        case "create":
            try await create(options, library: library)
        case "start", "status", "stop", "console":
            guard options.count >= 2, options[0] == "--name",
                options.count == 2 || (action == "start" && options.count == 3 && options[2] == "--no-network")
            else {
                throw AgentVMError("Use \(action) --name NAME.")
            }
            let name = options[1]
            guard let record = try library.records().first(where: { $0.name == name }) else {
                throw AgentVMError("No VM named “\(name)”.")
            }
            let runtime = VMRuntime(library: library, record: record)
            switch action {
            case "start":
                try await runtime.start(showConsole: true, offline: options.count == 3 ? true : nil)
            case "status":
                if let boot = runtime.status() {
                    print("VM: running\nNetwork: \(boot.networkConnected ? "connected" : "disconnected")")
                    print("AgentVM-Guest: \(boot.guestIsConnected() ? "connected" : "disconnected")")
                } else {
                    print(VMFileLock.isHeld(at: runtime.lock) ? "VM: starting or stopping" : "VM: stopped")
                }
            case "stop":
                guard let boot = runtime.status() else {
                    guard !VMFileLock.isHeld(at: runtime.lock) else {
                        throw AgentVMError("The VM is starting or stopping. Try again in a moment.")
                    }
                    print("VM: stopped")
                    return
                }
                try runtime.request(.stop, boot: boot)
                print("Guest shutdown requested. Use the console if macOS asks for confirmation.")
            default:
                guard let boot = runtime.status() else { throw AgentVMError("Start the VM first.") }
                try runtime.request(.console, boot: boot)
            }
        default:
            throw AgentVMError("Unknown VM command “\(action)”. See agentctl vm --help.")
        }
    }

    private static func base(_ arguments: [String], library: VMLibrary) async throws {
        let store = VMBaseStore(library: library)
        if arguments == ["list"] {
            for revision in try store.revisions() { print(revision.name) }
            return
        }
        guard arguments.count == 5, arguments[0] == "save", arguments[1] == "--vm", arguments[3] == "--name" else {
            throw AgentVMError("Use vm base list or vm base save --vm NAME --name BASE.")
        }
        let sourceName = arguments[2]
        let baseName = arguments[4]
        guard let source = try library.records().first(where: { $0.name == sourceName }) else {
            throw AgentVMError("No VM named “\(sourceName)”.")
        }
        let saved = try await Task.detached(priority: .userInitiated) {
            try store.save(source: source, name: baseName)
        }.value
        print("Saved base \(saved.name)")
    }

    private static func create(_ arguments: [String], library: VMLibrary) async throws {
        let options = try parseCreation(arguments)
        if let baseName = options.base {
            guard options.image == nil, options.diskGiB == nil else {
                throw AgentVMError("Create from a base using --base. The base supplies the image and disk size.")
            }
            let key = library.canonicalName(baseName)
            guard
                let base = try VMBaseStore(library: library).revisions().first(where: {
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
            let record = try await VMCloneStore(library: library).createVM(from: base, options: settings)
            print("Created VM \(record.name) (stopped)")
            return
        }

        guard options.networkOnStart == nil else {
            throw AgentVMError("Use --network when creating a VM from a base.")
        }
        var settings = VMCreation()
        settings.image = options.image
        settings.name = options.name
        settings.diskGiB = options.diskGiB ?? settings.diskGiB
        settings.cpuCount = options.cpuCount ?? settings.cpuCount
        settings.memoryGiB = options.memoryGiB ?? settings.memoryGiB
        _ = try settings.validatedImage()
        let attempt = try library.begin(settings)
        let record = try await VMRestore(library: library).run(attempt)
        print("Created VM \(record.name)")
        try await VMRuntime(library: library, record: record).start(showConsole: true)
    }

    private struct CreationOptions {
        var image: URL?
        var base: String?
        var name = ""
        var diskGiB: Int?
        var cpuCount: Int?
        var memoryGiB: Int?
        var networkOnStart: Bool?
    }

    private static func parseCreation(_ arguments: [String]) throws -> CreationOptions {
        var settings = CreationOptions()
        var remaining = arguments[...]
        while let flag = remaining.popFirst() {
            guard let value = remaining.popFirst() else { throw AgentVMError("Missing value for \(flag).") }
            switch flag {
            case "--ipsw": settings.image = URL(filePath: value)
            case "--base": settings.base = value
            case "--name": settings.name = value
            case "--disk-gib": settings.diskGiB = try wholeNumber(value, flag: flag)
            case "--cpu": settings.cpuCount = try wholeNumber(value, flag: flag)
            case "--memory-gib": settings.memoryGiB = try wholeNumber(value, flag: flag)
            case "--network":
                guard value == "connected" || value == "disconnected" else {
                    throw AgentVMError("Use --network connected or --network disconnected.")
                }
                settings.networkOnStart = value == "connected"
            default: throw AgentVMError("Unknown creation option “\(flag)”.")
            }
        }
        return settings
    }

    private static func wholeNumber(_ value: String, flag: String) throws -> Int {
        guard let number = Int(value), number > 0 else {
            throw AgentVMError("Enter a positive whole number for \(flag).")
        }
        return number
    }
}
