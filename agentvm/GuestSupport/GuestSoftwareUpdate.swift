import Foundation

struct GuestSoftwareUpdate: Codable, Equatable, Sendable {
    enum Source: Codable, Equatable, Sendable {
        case library(GuestInstallerItem)
        case download(GuestCodexOffer)
        case python(GuestPackageRequest, interpreter: String)
    }

    let installed: String
    let source: Source

    var id: String {
        if case .python(let request, _) = source { return request.identity.id }
        return GuestDeveloperTool.codex.rawValue
    }

    var offered: String? {
        switch source {
        case .library(let item): item.version
        case .download(let offer): offer.version
        case .python(let request, _): request.version
        }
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
        }
    }

    private func matchesCodex(_ inventory: GuestSoftwareInventory) -> Bool {
        inventory.entries.contains { $0.id == id && $0.managed == true && $0.version == installed }
    }
}
