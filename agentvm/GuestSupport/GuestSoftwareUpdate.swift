import Foundation

struct GuestSoftwareUpdate: Codable, Equatable, Sendable {
    enum Source: Codable, Equatable, Sendable {
        case library(GuestInstallerItem)
        case download(GuestCodexOffer)
        case python(GuestPackageRequest, interpreter: String)
        case macOS(from: VMGuestSystem, to: VMGuestSystem)
        case tool(GuestDeveloperTool, version: String)
        case formula(GuestPackageRequest, version: String)
    }

    let installed: String
    let source: Source

    var id: String {
        switch source {
        case .python(let request, _), .formula(let request, _): request.identity.id
        case .macOS: "macOS"
        case .tool(let tool, _): tool.rawValue
        case .library, .download: GuestDeveloperTool.codex.rawValue
        }
    }

    var offered: String? {
        switch source {
        case .library(let item): item.version
        case .download(let offer): offer.version
        case .python(let request, _): request.version
        case .macOS(_, let target): target.release
        case .tool(_, let version), .formula(_, let version): version
        }
    }

    var instructions: String? {
        switch source {
        case .macOS:
            "Approve the update in Guest Software Update and restart. Sign in to the same account."
        case .tool(.commandLineTools, _):
            "Install Command Line Tools in Guest Software Update, then check again."
        case .tool(.homebrew, _):
            "Run brew update in Guest Terminal, then check again."
        default: nil
        }
    }

    var needsNetwork: Bool {
        switch source {
        case .python, .formula: true
        default: false
        }
    }

    func allowed(pins: Set<String>?) -> Bool {
        guard pins?.contains(id) != true else { return false }
        if case .formula = source {
            return pins?.contains(where: { $0.hasPrefix("homebrew:default:") }) != true
        }
        return true
    }

    var summary: String {
        if case .macOS(let before, let after) = source { return "\(before.summary) → \(after.summary)" }
        return "\(installed) → \(offered ?? "Unknown")"
    }

    static func newer(_ offered: String, than installed: String) -> Bool {
        let pattern = /[0-9]+(?:\.[0-9]+)*/
        guard installed.utf8.count <= 64, offered.utf8.count <= 64,
            installed.wholeMatch(of: pattern) != nil, offered.wholeMatch(of: pattern) != nil
        else { return false }
        let a = installed.split(separator: ".")
        let b = offered.split(separator: ".")
        for index in 0..<max(a.count, b.count) {
            let left = index < a.count ? a[index] : "0"
            let right = index < b.count ? b[index] : "0"
            let order = right.compare(left, options: .numeric)
            if order != .orderedSame { return order == .orderedDescending }
        }
        return false
    }

    func matches(_ inventory: GuestSoftwareInventory) -> Bool {
        guard let offered, Self.newer(offered, than: installed) else { return false }
        switch source {
        case .library(let item):
            return item.kind == .codex && item.isValid && matchesCodex(inventory)
        case .download(let offer):
            return offer.isValid && matchesCodex(inventory)
        case .python(let request, let interpreter):
            guard request.isValid, !request.createEnvironment, let environment = request.identity.environment,
                let packages = inventory.packages, !packages.incomplete
            else { return false }
            return packages.installed[request.identity] == installed
                && packages.environments.contains { $0.name == environment && $0.python == interpreter }
        case .macOS(let before, let after):
            guard before.release == installed, before == inventory.check?.system,
                let build = after.build, let current = before.build
            else { return false }
            return GuestDetails.isVersionText(build) && build != current && after.version != nil
        case .tool(let tool, _):
            return (tool == .homebrew || tool == .commandLineTools)
                && inventory.entries.contains { $0.id == id && $0.version == installed }
        case .formula(let request, _):
            return request.isValid && request.identity.ecosystem == .homebrew && request.identity.kind == .formula
                && !request.identity.name.contains("@") && inventory.packages?.installed[request.identity] == installed
        }
    }

    func verified(in inventory: GuestSoftwareInventory, after session: GuestShutdown.Session) -> Bool {
        guard let check = inventory.check, inventory.complete, check.session.user == session.user,
            let offered
        else { return false }
        switch source {
        case .macOS(_, let target):
            return check.session.guestBoot != session.guestBoot && check.system.version == target.version
                && target.build != nil && check.system.build == target.build
        case .tool:
            return inventory.entries.contains { $0.id == id && $0.version == offered }
        default: return false
        }
    }

    private func matchesCodex(_ inventory: GuestSoftwareInventory) -> Bool {
        inventory.entries.contains { $0.id == id && $0.managed == true && $0.version == installed }
    }
}
