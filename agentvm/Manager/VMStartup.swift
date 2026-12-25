import Foundation

enum VMStartRequirement: Equatable {
    case normal, guestPassword, automaticPassword, verifyGuestSetup, isolated

    var needsPassword: Bool { self == .guestPassword || self == .automaticPassword }
}

struct VMStartup {
    static let installerRetryHint = "On the stopped VM, open Developer Tools or Installer Files to try again."

    let boot: VMBoot
    var setupRunner: Process?
}

extension VMRuntime {
    func startRequirement() throws -> VMStartRequirement {
        guard automaticSetupAccount != nil else {
            return try needsGuestAccount() ? .guestPassword : .normal
        }
        guard let journal = try readGuestSetupJournal() else { return .automaticPassword }
        switch journal.phase {
        case .installing:
            if !journal.firstBootClaimed { return .automaticPassword }
            return (try? recoverableGuestRetirement(journal)) == nil ? .isolated : .verifyGuestSetup
        case .retired:
            return journal.provesRetirement ? .verifyGuestSetup : .isolated
        case .verified:
            return journal.provesCompletion ? .normal : .isolated
        }
    }

    @MainActor
    func startWithGuestSetup(
        showConsole: Bool, offline: Bool? = nil, password: String? = nil,
        installers: VMInstallerSelection? = nil,
        guestCommands: Bool? = nil, requiresGuestCommands: Bool = false, skipGuestUpdate: Bool = false,
        progress: (VMGuestSetupCoordinator.Phase) -> Void = { _ in }
    ) async throws -> VMStartup {
        let requirement = try startRequirement()
        if requirement != .normal, !showConsole || guestCommands == true || requiresGuestCommands {
            throw AgentVMError("Finish guest setup with the console before using headless start or guest commands.")
        }
        let resumeSetupPlan = installers == nil && record.setupPlan != nil
        switch requirement {
        case .normal, .guestPassword:
            let boot = try await start(
                showConsole: showConsole, offline: offline, password: password, installers: installers,
                resumeSetupPlan: resumeSetupPlan, guestCommands: guestCommands,
                requiresGuestCommands: requiresGuestCommands, skipGuestUpdate: skipGuestUpdate)
            return VMStartup(boot: boot)
        case .automaticPassword, .verifyGuestSetup:
            let runner = try await VMGuestSetupCoordinator(runtime: self).runAutomaticSetup(
                password: requirement.needsPassword ? password : nil, installers: installers,
                resumeSetupPlan: resumeSetupPlan, progress: progress)
            guard let runner else {
                let boot = try await start(
                    showConsole: showConsole, offline: offline, installers: installers,
                    resumeSetupPlan: resumeSetupPlan)
                return VMStartup(boot: boot)
            }
            return try await finishAutomaticStart(
                runner, showConsole: showConsole, offline: offline, expectsInstallers: installers != nil)
        case .isolated:
            throw AgentVMError("AgentVM could not verify that temporary SSH was turned off. This VM is isolated.")
        }
    }

    @MainActor
    private func finishAutomaticStart(
        _ runner: Process, showConsole: Bool, offline: Bool?, expectsInstallers: Bool
    ) async throws -> VMStartup {
        guard runner.isRunning, var boot = status(), offline != true || !boot.networkConnected,
            boot.hasVerifiedGuestSetup(try? readGuestSetupJournal())
        else {
            try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
            throw AgentVMError("Guest setup finished, but the verified VM could not be opened. Start it again.")
        }
        if expectsInstallers || boot.installerShare != nil {
            boot = try await waitForInstallerShare(boot: boot, runner: runner)
        }
        if showConsole {
            do {
                try request(.console, boot: boot)
            } catch {
                boot.startupWarning = boot.startupWarning ?? "The VM is running. Open its console to continue."
            }
        }
        return VMStartup(boot: boot, setupRunner: runner)
    }

    @MainActor
    private func waitForInstallerShare(boot: VMBoot, runner: Process) async throws -> VMBoot {
        let deadline = ContinuousClock.now + .seconds(8)
        while runner.isRunning, ContinuousClock.now < deadline {
            if let current = status(), current.id == boot.id,
                current.installerShare == .attached || current.installerShare == .unavailable
            {
                return current
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        guard runner.isRunning else { throw AgentVMError("The VM stopped before the installer share was available.") }
        var warning = boot
        warning.startupWarning = "AgentVM could not confirm the installer share. \(VMStartup.installerRetryHint)"
        return warning
    }
}
