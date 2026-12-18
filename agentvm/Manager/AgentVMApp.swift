import AppKit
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
            guard arguments.count == 6, let id = UUID(uuidString: arguments[2]),
                let boot = UUID(uuidString: arguments[3])
            else {
                throw AgentVMError("Invalid VM startup arguments.")
            }
            let library = VMLibrary(root: URL(filePath: arguments[1], directoryHint: .isDirectory))
            let record = try library.read(VMRecord.self, from: library.instance(id).appending(path: "vm.json"))
            guard record.id == id else { throw AgentVMError("The saved VM identity changed.") }
            let runner = VMRunner(
                runtime: VMRuntime(library: library, record: record), bootID: boot,
                showOnStart: arguments[4] == "console", connected: arguments[5] == "online")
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
