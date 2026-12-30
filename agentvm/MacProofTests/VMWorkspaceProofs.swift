import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

extension VMGuestCommandProofTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func retiresWorkspaceProofVMs() throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let checkpoint = try #require(try work.reservation())
        let records = try work.library.records()
        let revisions = try VMBaseStore(library: work.library).revisions()
        try #require(records.count == 3 && revisions.count == 1)
        for suffix in ["Enabled", "Disabled"] {
            let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library " + suffix })
            try #require(record.baseRevisionID == revisions[0].id && record.sharedFolders?.isEmpty != false)
        }
        try work.removeCloneWorkspace(
            matching: checkpoint, records: records, revisions: revisions, workspace: .installerLibrary)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func reviewsLiveShareInManager() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let library = work.library
        let records = try library.records()
        let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library Disabled" })
        try #require(record.sharedFolders?.isEmpty != false)
        let vm = VMRuntime(library: library, record: record)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Manager Project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cue = checkout.appending(path: "tmp/avm-144-manager.json")
        do {
            let boot = try await readyForWorkspace(vm, commands: false)
            let model = ManagerModel(library: library)
            model.reload()
            model.selection = record.id
            let window = NSWindow(contentViewController: NSHostingController(rootView: ManagerView(model: model)))
            window.title = "AgentVM — Workspace Proof"
            window.setContentSize(.init(width: 950, height: 880))
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            defer { window.close() }
            let data = try JSONEncoder().encode(["folder": folder.path, "pid": String(getpid())])
            try data.write(to: cue, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: cue) }
            let until = ContinuousClock.now + .seconds(145)
            while .now < until {
                if let current = vm.status(), let share = current.activeShares?.first,
                    current.liveProjects()?.states[share.id] == .ready
                {
                    try #require(share.path == VMSharedFolder.physicalDirectory(folder)?.path && share.readOnly)
                    try #require(current.id == boot.id && current.guestCommandSocket == nil)
                    try #require(try library.records().first(where: { $0.id == record.id }) == record)
                    try await Task.sleep(for: .seconds(30))
                    try vm.request(.stop, boot: boot)
                    try await vm.waitForCleanShutdown(bootID: boot.id)
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw AgentVMError("The live Manager share was not verified.")
        } catch {
            try await retireUnavailableGuest(vm)
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func sharesProjectsAcrossAnOfflineRestart() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let library = work.library
        let records = try library.records()
        let selected = try #require(records.first { $0.name == "AgentVM Proof — Installer Library Enabled" })
        let sibling = try #require(records.first { $0.name == "AgentVM Proof — Installer Library Disabled" })
        let vm = VMRuntime(library: library, record: selected)
        try #require(selected.sharedFolders?.isEmpty != false)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let names = ["Saved", "Reading", "Writing"]
        for name in names {
            let directory = root.appending(path: name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: directory.appending(path: "marker"))
        }
        let share = ["share", "add", "--name", selected.name, "--folder"]
        let list = ["share", "list", "--name", selected.name]
        let remove = ["share", "remove", "--name", selected.name, "--share-name"]
        do {
            let first = try await readyForWorkspace(vm, commands: false)
            let saved = try await command(share + [root.appending(path: "Saved").path], in: library, seconds: 30)
            try #require(saved.status == 0, "\(saved.diagnostics)")
            let active = try #require(vm.status())
            try #require(active.id == first.id && active.guestCommandSocket == nil && !active.networkConnected)
            try #require(active.activeShares?.count == 1 && active.activeShares?.first?.readOnly == true)
            try #require(try library.records().first(where: { $0.id == sibling.id }) == sibling)
            let rejected = try await command(remove + ["Saved"], in: library)
            try #require(rejected.status != 0)
            try vm.request(.stop, boot: first)
            try await vm.waitForCleanShutdown(bootID: first.id)
            let changed = try #require(try library.records().first { $0.id == selected.id })
            let next = VMRuntime(library: library, record: changed)
            let second = try await readyForWorkspace(next, commands: true)
            let exec = ["exec", "--name", selected.name, "--", "/bin/sh", "-c"]
            let prepare = """
                mkdir -p "$HOME/workspace/Local"
                echo local > "$HOME/workspace/Local/marker"
                test ! -e "$HOME/workspace/Reading" && test ! -e "/Volumes/My Shared Files/Reading"
                """
            let local = try await command(exec + [prepare], in: library)
            try #require(local.status == 0, "\(local.diagnostics)")
            for name in ["Reading", "Writing"] {
                var options = share + [root.appending(path: name).path, "--this-boot"]
                if name == "Writing" { options.append("--read-write") }
                let added = try await command(options, in: library, seconds: 30)
                try #require(added.status == 0, "\(added.diagnostics)")
            }
            let result = try await command(list, in: library)
            let check = """
                cd "$HOME/workspace" || exit 1
                cat Local/marker Saved/marker Reading/marker Writing/marker || exit 2
                if echo bad >Reading/rejected; then exit 3; fi
                echo written >Writing/created || exit 4
                """
            let access = try await command(exec + [check], in: library)
            try #require(access.status == 0, "\(access.text) \(access.diagnostics) \(result.text)")
            try #require(access.text == "local\nSavedReadingWriting")
            let deadline = ContinuousClock.now + .seconds(24)
            while .now < deadline {
                let current = try #require(next.status())
                if current.liveProjects()?.states.values.filter({ $0 == .ready }).count == 3 { break }
                try await Task.sleep(for: .milliseconds(750))
            }
            let final = try await command(list, in: library)
            try #require(final.text.contains("This boot only") && final.text.contains("Workspace link verified"))
            try #require(final.text.components(separatedBy: "Workspace link verified").count == 4, "\(final.text)")
            let file = root.appending(path: "Writing/marker")
            let verify = ["share", "verify", "--name", selected.name, "--share-name", "Writing", "--file", "marker"]
            for atomic in [true, false] {
                let marker = atomic ? "replace" : "inplace"
                try Data(marker.utf8).write(to: file, options: atomic ? .atomic : [])
                let check = try await command(verify, in: library)
                try #require(check.status == 0 && check.text.contains("Saved bytes match"), "\(check.diagnostics)")
            }
            try Data().write(to: root.appending(path: "Writing/Empty File"))
            let empty = try await command(verify.dropLast() + ["Empty File"], in: library)
            try #require(empty.status == 0 && empty.text.contains("Saved bytes match"))
            let denied = try await command(verify.dropLast() + ["../Saved/marker"], in: library)
            try #require(denied.status != 0)
            let replace = """
                cd "$HOME/workspace" && test -L Reading && unlink Reading && mkdir Reading &&
                echo retained >Reading/local
                """
            let replacement = try await command(exec + [replace], in: library)
            try #require(replacement.status == 0, "\(replacement.diagnostics)")
            let current = try #require(next.status())
            try #require(current.id == second.id && current.shutdownSession == second.shutdownSession)
            try #require(current.guestCommandSocket == second.guestCommandSocket && !current.networkConnected)
            let written = try String(contentsOf: root.appending(path: "Writing/created"), encoding: .utf8)
            try #require(written == "written\n")
            try next.request(.stop, boot: second)
            try await next.waitForCleanShutdown(bootID: second.id)
            let persisted = try #require(try library.records().first { $0.id == selected.id })
            try #require(persisted.sharedFolders?.map(\.name) == ["Saved"])
            let removed = try await command(remove + ["Saved"], in: library)
            try #require(removed.status == 0, "\(removed.diagnostics)")
            try #require(FileManager.default.fileExists(atPath: root.appending(path: "Saved/marker").path))
            let clean = try #require(try library.records().first { $0.id == selected.id })
            let after = VMRuntime(library: library, record: clean)
            let third = try await readyForWorkspace(after, commands: true)
            let deadlineForCleanup = ContinuousClock.now + .seconds(24)
            while after.status()?.liveProjects() == nil, .now < deadlineForCleanup {
                try await Task.sleep(for: .milliseconds(250))
            }
            let inspect = """
                cd "$HOME/workspace" && test ! -L Saved && test ! -L Writing &&
                test ! -L Reading && cat Local/marker Reading/local
                """
            let cleanup = try await command(exec + [inspect], in: library)
            try #require(cleanup.status == 0 && cleanup.text == "local\nretained\n")
            try after.request(.stop, boot: third)
            try await after.waitForCleanShutdown(bootID: third.id)
        } catch {
            try await retireUnavailableGuest(vm)
            throw error
        }
    }

    private func readyForWorkspace(_ vm: VMRuntime, commands: Bool) async throws -> VMBoot {
        let boot = try await vm.start(showConsole: false, offline: true, guestCommands: commands)
        if commands { try await VMGuestCommandClient.wait(for: vm, boot: boot, seconds: 100) }
        let deadline = ContinuousClock.now + .seconds(90)
        while .now < deadline {
            if let current = vm.status(), current.id == boot.id, current.workspace != nil,
                current.liveGuestBuild()?.supportsWorkspace == true, current.guestUpdate?.pending != true
            {
                return current
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AgentVMError("Guest did not report workspace support.")
    }
}
