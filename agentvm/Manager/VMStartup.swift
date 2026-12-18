import Foundation

enum VMStartRequirement: Equatable {
    case normal, guestPassword, automaticPassword, verifyGuestSetup, isolated

    var needsPassword: Bool { self == .guestPassword || self == .automaticPassword }
}

struct VMStartup {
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
        progress: (VMGuestSetupCoordinator.Phase) -> Void = { _ in }
    ) async throws -> VMStartup {
        let requirement = try startRequirement()
        switch requirement {
        case .normal, .guestPassword:
            return VMStartup(boot: try await start(showConsole: showConsole, offline: offline, password: password))
        case .automaticPassword, .verifyGuestSetup:
            let runner = try await VMGuestSetupCoordinator(runtime: self).runAutomaticSetup(
                password: requirement.needsPassword ? password : nil, progress: progress)
            guard let runner else {
                return VMStartup(boot: try await start(showConsole: showConsole, offline: offline))
            }
            return try await finishAutomaticStart(runner, showConsole: showConsole, offline: offline)
        case .isolated:
            throw AgentVMError("AgentVM could not verify that temporary SSH was turned off. This VM is isolated.")
        }
    }

    @MainActor
    private func finishAutomaticStart(_ runner: Process, showConsole: Bool, offline: Bool?) async throws -> VMStartup {
        guard runner.isRunning, var boot = status(), offline != true || !boot.networkConnected,
            let journal = try? readGuestSetupJournal(), journal.provesCompletion, journal.coldBootID == boot.id
        else {
            try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
            throw AgentVMError("Guest setup finished, but the verified VM could not be opened. Start it again.")
        }
        if showConsole {
            do {
                try request(.console, boot: boot)
            } catch {
                boot.startupWarning = "The VM is running. Open its console to continue."
            }
        }
        return VMStartup(boot: boot, setupRunner: runner)
    }
}
