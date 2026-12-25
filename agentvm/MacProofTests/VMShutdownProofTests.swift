import Foundation
import Testing

@testable import AgentVM

#if DEBUG
    @MainActor
    @Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "shutdown"))
    struct VMShutdownProofTests {
        @Test func stopsOfflineCloneWithoutGuestCommandsOrConsole() async throws {
            let library = VMLibrary.configured()
            let bases = try VMBaseStore(library: library).currentRevisions()
            let name = try #require(
                ProcessInfo.processInfo.environment["AGENTVM_SHUTDOWN_PROOF_BASE"],
                "Set AGENTVM_SHUTDOWN_PROOF_BASE to a prepared base name in the scheme’s Test environment.")
            let base = try #require(bases.first { $0.name == name && $0.guestVersion?.major == 27 })
            var options = VMCloneOptions(base: base)
            options.name = "AgentVM Proof — Shutdown \(UUID().uuidString.prefix(8))"
            let clone = try await VMCloneStore(library: library).createVM(from: base, options: options)
            let runtime = VMRuntime(library: library, record: clone)
            let progress = RestoreProofProgress()
            progress.title = "Starting \(clone.name) offline…"
            progress.detail = "Waiting for the installed Guest to connect."
            progress.show()
            defer { progress.close() }
            let boot = try await runtime.start(showConsole: false, offline: true, guestCommands: false)
            let deadline = ContinuousClock.now + .seconds(150)
            var opened = false
            while .now < deadline {
                let current = try #require(runtime.status())
                try #require(current.id == boot.id && !current.networkConnected && current.guestCommandSocket == nil)
                if current.guestIsConnected(), current.shutdownSession != nil, current.consoleVisible == false {
                    progress.title = "Waiting for clean shutdown…"
                    progress.detail = clone.name
                    let result = try await VMGuestCommandProofTests().command(
                        ["stop", "--name", clone.name, "--wait"], in: library, seconds: 100)
                    try #require(result.status == 0 && result.text.contains("stopped cleanly"), "\(result.diagnostics)")
                    try #require(!VMFileLock.isHeld(at: runtime.lock) && runtime.hasCleanShutdown(bootID: boot.id))
                    let trash = VMLibraryTrash(library: library)
                    let candidate = try trash.candidate(for: .vm(clone))
                    if VMAdministratorKeychain.accessGroup == nil {
                        try trash.move(candidate)
                    } else {
                        let report = trash.moveAndForget(candidate)
                        try #require(report.moveFailure == nil && report.credentialFailures.isEmpty)
                    }
                    return
                }
                if !opened, current.guestIsConnected(), current.guestSystem != nil, current.shutdownSession == nil {
                    opened = true
                    progress.detail = "Open Guest from AgentVM Setup, choose Replace & Connect and close the console."
                    try runtime.request(.console, boot: current)
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw AgentVMError("Waiting for the current Guest in \(clone.name). Check the console.")
        }
    }
#endif
