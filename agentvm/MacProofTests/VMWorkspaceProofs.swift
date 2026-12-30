import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

extension VMGuestCommandProofTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func reviewsConsoleProjectInGuestFinder() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let library = work.library
        let records = try library.records()
        let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library Disabled" })
        try #require(record.sharedFolders?.isEmpty != false)
        let vm = VMRuntime(library: library, record: record)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let cue = checkout.appending(path: "tmp/avm-144-manager.json")
        do {
            let boot = try await readyForWorkspace(vm, commands: false)
            try vm.request(.console, boot: boot)
            let deadline = ContinuousClock.now + .seconds(15)
            while vm.status()?.consoleVisible != true, .now < deadline {
                try await Task.sleep(for: .milliseconds(250))
            }
            try #require(vm.status()?.consoleVisible == true)
            let status = VMConsoleStatus()
            let content = VMConsoleContent(
                display: { _ in Color.clear }, status: status, name: record.name, forceStop: {})
            let window = VMConsolePlacement.makeWindow(rootView: content)
            window.title = "AgentVM — Workspace Proof"
            window.setContentSize(.init(width: 630, height: 600))
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            defer { window.close() }
            let data = try JSONEncoder().encode(["folder": root.path, "pid": String(getpid())])
            try data.write(to: cue, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: cue) }
            try await reviewConsoleFolders(vm, boot: boot, status: status, root: root)
            try vm.request(.stop, boot: boot)
            try await vm.waitForCleanShutdown(bootID: boot.id)
        } catch {
            try await retireUnavailableGuest(vm)
            throw error
        }
    }

    private func reviewConsoleFolders(
        _ vm: VMRuntime, boot: VMBoot, status: VMConsoleStatus, root: URL
    ) async throws {
        for (index, name) in ["Cancel Proof", "Writable Proof", "Read Only Proof"].enumerated() {
            let directory = root.appending(path: name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data().write(to: directory.appending(path: name + " Marker"))
            let item = NSPasteboardItem()
            item.setData(directory.dataRepresentation, forType: .fileURL)
            let folder = try #require(VMConsoleDisplayView.folder(from: [item]))
            status.reviewFolder(folder, in: vm)
            let selection = try #require(status.shareReview)
            try #require(selection.folder.readOnly == (index == 2 ? false : vm.record.newFolderReadOnly))
            status.reviewFolder(folder, in: vm)
            try #require(status.shareReview?.id == selection.id)
            let deadline = ContinuousClock.now + .seconds(90)
            while status.shareReview != nil, .now < deadline { try await Task.sleep(for: .milliseconds(200)) }
            try #require(status.shareReview == nil, "The project review did not finish.")
            let current = try #require(vm.status())
            try #require(current.id == boot.id && current.shutdownSession == boot.shutdownSession)
            try #require(current.guestCommandSocket == nil && !current.networkConnected)
            let saved = try #require(try vm.library.records().first { $0.id == vm.record.id })
            try #require(saved.sharedFolders?.isEmpty != false)
            if index == 0 {
                try #require(current.activeShares?.isEmpty == true && saved == vm.record)
            } else {
                let project = try #require(current.activeShares?.first { $0.name == name })
                try #require(project.readOnly == (index == 2) && saved.newFolderReadOnly == project.readOnly)
                try #require(current.liveProjects()?.opened == true)
                try #require(current.workspace?.reveal == current.project(for: project)?.backing)
                try #require(current.activeShares?.count == index)
            }
            try await Task.sleep(for: .seconds(2))
        }
        try #require(try vm.library.records().filter { $0.id != vm.record.id }.allSatisfy { $0.newFolderReadOnly })
        try await Task.sleep(for: .seconds(25))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func disconnectsAndReusesWorkspaceNamesWithoutLosingOtherWrites() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let library = work.library
        let records = try library.records()
        let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library Enabled" })
        try #require(record.sharedFolders?.isEmpty != false)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Saved", "Other", "New"] {
            let folder = root.appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appending(path: "marker"))
        }
        let add = ["share", "add", "--name", record.name, "--folder"]
        let saved = try await command(add + [root.appending(path: "Saved").path, "--read-write"], in: library)
        try #require(saved.status == 0, "\(saved.diagnostics)")
        let stored = try #require(try library.records().first { $0.id == record.id })
        let runtime = VMRuntime(library: library, record: stored)
        do {
            let boot = try await readyForWorkspace(runtime, commands: true)
            let other = try await command(
                add + [root.appending(path: "Other").path, "--read-write", "--this-boot"], in: library, seconds: 25)
            try #require(other.status == 0 && other.text.contains("Workspace link verified"), "\(other.diagnostics)")
            try await disconnectOpenProject(runtime, boot: boot, root: root)
            try runtime.request(.stop, boot: boot)
            try await runtime.waitForCleanShutdown(bootID: boot.id)
            try #require(try library.records().first { $0.id == record.id } == stored)
            let next = try await readyForWorkspace(runtime, commands: true)
            let restored = try await verifiedShare(runtime, name: "Saved")
            let access = try await command(
                ["exec", "--name", record.name, "--", "/bin/cat", restored + "/marker"], in: library)
            try #require(access.status == 0 && access.text == "Saved")
            let remove = ["share", "remove", "--name", record.name, "--share-name", "Saved"]
            let refused = try await command(remove, in: library)
            try #require(refused.status != 0 && refused.diagnostics.contains("--confirm"))
            let removed = try await command(remove + ["--confirm"], in: library)
            try #require(removed.status == 0, "\(removed.diagnostics)")
            try #require(runtime.status()?.activeShares?.isEmpty == true)
            try runtime.request(.stop, boot: next)
            try await runtime.waitForCleanShutdown(bootID: next.id)
            let clean = try #require(try library.records().first { $0.id == record.id })
            try #require(clean.sharedFolders?.isEmpty != false)
            let after = VMRuntime(library: library, record: clean)
            let third = try await readyForWorkspace(after, commands: false)
            try #require(third.activeShares?.isEmpty == true && third.guestCommandSocket == nil)
            try after.request(.stop, boot: third)
            try await after.waitForCleanShutdown(bootID: third.id)
            try #require(try Data(contentsOf: root.appending(path: "Saved/marker")) == Data("Saved".utf8))
        } catch {
            try await retireUnavailableGuest(runtime)
            let latest = try #require(try library.records().first { $0.id == record.id })
            if let project = stored.sharedFolders?.first, let saved = latest.sharedFolders, saved.contains(project) {
                let remaining = saved.filter { $0 != project }
                try VMRuntime(library: library, record: latest).updateSharedFolders(remaining, replacing: saved)
            }
            throw error
        }
    }

    private func verifiedShare(_ vm: VMRuntime, name: String) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(25)
        while .now < deadline {
            if let current = vm.status(), let folder = current.activeShares?.first(where: { $0.name == name }),
                let path = VMShareStatus(folder: folder, saved: false, boot: current).path
            {
                return path
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("Guest did not verify the link for \(name).")
    }

    private func disconnectOpenProject(_ vm: VMRuntime, boot: VMBoot, root: URL) async throws {
        let library = vm.library
        let name = vm.record.name
        let commandPrefix = ["share", "disconnect", "--name", name, "--share-name"]
        let selected = try #require(vm.status())
        let saved = try #require(selected.activeShares?.first { $0.name == "Saved" })
        let previous = selected.mountName(for: saved)
        let held = """
            cd "$HOME/workspace" || exit 1
            exec 3>>Saved/held && exec 4>>Other/held || exit 2
            echo before >&3
            echo before >&4
            echo ready
            i=0
            while test ! -e "/tmp/$2"; do
                i=$((i + 1))
                test "$i" -lt 400 || exit 5
                sleep .1
            done
            echo after >&4 || exit 3
            if /bin/echo after >&3; then echo old-write; else echo revoked; fi
            rm "/tmp/$2"
            test ! -L Saved && test ! -e "\(GuestSharedFiles.volume.path)/$1" || exit 4
            cat Other/marker
            """
        let exec = ["exec", "--name", name, "--", "/bin/sh", "-c"]
        let signal = UUID().uuidString
        let result = try await command(
            exec + [held, "proof", previous, signal], in: library, seconds: 35
        ) { process, output in
            try await waitForOutput(at: output)
            try #require(try Data(contentsOf: output) == Data("ready\n".utf8))
            let start = ContinuousClock.now
            let refused = try await command(commandPrefix + ["Saved"], in: library)
            try #require(refused.status != 0 && refused.diagnostics.contains("Open writes may fail"))
            try #require(vm.status()?.workspace?.revision == selected.workspace?.revision)
            try #require(process.isRunning, "The command ended before disconnect.")
            let disconnected = try await command(commandPrefix + ["Saved", "--confirm"], in: library)
            try #require(disconnected.status == 0, "\(disconnected.diagnostics)")
            let deadline = ContinuousClock.now + .seconds(25)
            while .now < deadline, vm.status()?.disconnectedShares?.contains(saved) == true {
                try #require(process.isRunning, "The command ended during disconnect.")
                try await Task.sleep(for: .milliseconds(200))
            }
            let status = try #require(vm.status())
            try #require(status.disconnectedShares?.contains(saved) != true, "The retired link was not cleared.")
            let elapsed = start.duration(to: .now)
            try #require(
                status.guestCommandReadiness == .ready && status.shutdownSession == selected.shutdownSession,
                "Guest changed after \(elapsed). \(String(describing: status.guestCommandReadiness))")
            let release = try await command(
                ["exec", "--name", name, "--", "/usr/bin/touch", "/tmp/" + signal], in: library)
            try #require(release.status == 0, "\(release.diagnostics)")
        }
        let old = try String(contentsOf: root.appending(path: "Saved/held"), encoding: .utf8)
        let other = try String(contentsOf: root.appending(path: "Other/held"), encoding: .utf8)
        try #require(
            result.status == 0 && result.text.hasSuffix("\nrevoked\nOther") && old == "before\n"
                && other == "before\nafter\n",
            "\(result.status) \(result.text) \(result.diagnostics) old: \(old) other: \(other)")
        let reconnect = ["share", "reconnect", "--name", name, "--share-name", "Saved", "--confirm"]
        let resumed = try await command(reconnect, in: library, seconds: 30)
        try #require(resumed.status == 0, "\(resumed.diagnostics)")
        let current = try #require(vm.status())
        try #require(current.id == boot.id && current.shutdownSession == boot.shutdownSession)
        try #require(current.guestCommandSocket == boot.guestCommandSocket)
        try #require(current.mountName(for: saved) != previous)
        let check = try await command(exec + ["cat \"$HOME/workspace/Saved/marker\""], in: library)
        try #require(check.text == "Saved")
        let temporary = try await command(commandPrefix + ["Other", "--confirm"], in: library)
        try #require(temporary.status == 0, "\(temporary.diagnostics)")
        let add = ["share", "add", "--name", name, "--folder", root.appending(path: "New").path]
        let changed = try await command(add + ["--share-name", "Other", "--this-boot"], in: library, seconds: 30)
        try #require(changed.status == 0, "\(changed.diagnostics)")
        let fresh = try await verifiedShare(vm, name: "Other")
        let readback = try await command(["exec", "--name", name, "--", "/bin/cat", fresh + "/marker"], in: library)
        try #require(readback.status == 0 && readback.text == "New")
        let end = try await command(commandPrefix + ["Saved", "--confirm"], in: library)
        try #require(end.status == 0 && vm.status()?.activeShares?.count == 1)
    }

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
        try await reviewWorkspaceInManager(disconnecting: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func reviewsProjectDisconnectInManager() async throws {
        try await reviewWorkspaceInManager(disconnecting: true)
    }

    private func reviewWorkspaceInManager(disconnecting: Bool) async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let library = work.library
        let records = try library.records()
        let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library Disabled" })
        try #require(record.sharedFolders?.isEmpty != false)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Manager Project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try VMSharedFolder(directory: folder)
        project.workspace = true
        let vm = VMRuntime(library: library, record: record)
        if disconnecting { try vm.updateSharedFolders([project], replacing: []) }
        let current = try #require(try library.records().first { $0.id == record.id })
        let runtime = VMRuntime(library: library, record: current)
        let cue = checkout.appending(path: "tmp/avm-144-manager.json")
        do {
            let boot = try await readyForWorkspace(runtime, commands: false)
            if disconnecting { _ = try await verifiedShare(runtime, name: project.name) }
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
            if disconnecting {
                try await checkManagerDisconnect(runtime, boot: boot, project: project)
                try runtime.request(.stop, boot: boot)
                try await runtime.waitForCleanShutdown(bootID: boot.id)
                return
            }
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
            if disconnecting {
                let latest = try #require(try library.records().first { $0.id == record.id })
                if latest.sharedFolders == [project] {
                    try VMRuntime(library: library, record: latest).updateSharedFolders([], replacing: [project])
                }
            }
            throw error
        }
    }

    private func checkManagerDisconnect(_ vm: VMRuntime, boot: VMBoot, project: VMSharedFolder) async throws {
        let deadline = ContinuousClock.now + .seconds(180)
        var disconnected = false
        var reconnected = false
        while .now < deadline {
            let current = try #require(vm.status())
            try #require(current.id == boot.id && current.guestCommandSocket == nil)
            let saved = try #require(try vm.library.records().first { $0.id == vm.record.id })
            if current.activeShares?.isEmpty == true && current.disconnectedShares?.isEmpty != false {
                if saved.sharedFolders?.isEmpty != false {
                    let backing = try #require(current.project(for: project)?.backing)
                    try #require(reconnected && current.liveProjects()?.cleaned?.contains(backing) == true)
                    try #require(FileManager.default.fileExists(atPath: project.path))
                    return
                }
                try #require(saved.sharedFolders == [project])
                disconnected = true
            } else if disconnected && current.liveProjects()?.states[project.id] == .ready {
                try #require(current.mountName(for: project) != boot.mountName(for: project))
                reconnected = true
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("Manager proof timed out. Disconnected: \(disconnected), reconnected: \(reconnected).")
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
                test ! -e "$HOME/workspace/Reading" && test ! -e "\(GuestSharedFiles.volume.path)/Reading"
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
