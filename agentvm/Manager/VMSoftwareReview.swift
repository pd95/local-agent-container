import Foundation

struct VMSoftwareReview {
    let inventory: GuestSoftwareInventory
    let check: GuestSoftwareInventory.Check
    var queue: GuestInstallationQueue
    let offers: [GuestSoftwareUpdate]
    let issues: [String]
    let media: [GuestInstallerItem]
    var connected = true

    var automatic: [GuestSoftwareUpdate] {
        var seen = Set<String>()
        return offers.filter {
            $0.id != "macOS" && $0.allowed(pins: queue.pinnedUpdates) && (connected || !$0.needsNetwork)
                && seen.insert($0.id).inserted
        }
    }

    func addingAll(to selected: [GuestSoftwareUpdate]) -> [GuestSoftwareUpdate] {
        let existing = Set(selected.map(\.id))
        return selected + automatic.filter { !existing.contains($0.id) }
    }

    static func offers(
        inventory: GuestSoftwareInventory, local: [GuestInstallerItem], remote: [GuestCodexOffer],
        homebrew: VMHomebrewCatalog.Snapshot?
    ) -> [GuestSoftwareUpdate] {
        var offers: [GuestSoftwareUpdate] = []
        if let check = inventory.check, let systemOffers = check.systemOffers {
            offers += systemOffers.map {
                .init(installed: check.system.release, source: .macOS(from: check.system, to: $0))
            }
        }
        if let codex = inventory.entries.first(where: { $0.id == "codex" }), let version = codex.version {
            let candidates = local.filter { $0.kind == .codex }
            let byVersion = Dictionary(grouping: candidates, by: \.version)
            for item in candidates where byVersion[item.version]?.count == 1 {
                offers.append(.init(installed: version, source: .library(item)))
            }
            offers += remote.map { .init(installed: version, source: .download($0)) }
        }
        if let homebrew, homebrew.fresh, let packages = inventory.packages {
            for entry in homebrew.entries where entry.kind == .formula {
                let request = entry.request
                guard let installed = packages.installed[request.identity], let version = entry.version else {
                    continue
                }
                offers.append(.init(installed: installed, source: .formula(request, version: version)))
            }
        }
        return offers.filter { $0.matches(inventory) }.sorted {
            if $0.id != $1.id { return $0.id < $1.id }
            return GuestSoftwareUpdate.newer($0.offered ?? "", than: $1.offered ?? "")
        }
    }
}

extension VMRuntime {
    func reviewInventory(boot: VMBoot) async throws -> GuestSoftwareInventory {
        let id = UUID()
        try await refreshInventory(boot: boot, check: id)
        let deadline = ContinuousClock.now + .seconds(45)
        while .now < deadline {
            guard let report = status()?.installerReport(matching: boot), report.supportsSoftwareUpdates == true
            else { throw AgentVMError("Guest changed. Check for updates again.") }
            if let inventory = GuestSoftwareInventory.read(from: directory), inventory.check?.id == id,
                inventory.check?.session == report.session
            {
                guard inventory.complete else {
                    throw AgentVMError("Some software could not be checked. Review Installed Software in Guest.")
                }
                return inventory
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("Guest did not return a complete inventory. Reconnect and try again.")
    }

    func reviewSoftware(boot: VMBoot) async throws -> VMSoftwareReview {
        let inventory = try await reviewInventory(boot: boot)
        guard let check = inventory.check else { throw AgentVMError("Check for updates again.") }
        var issues: [String] = []
        if boot.networkConnected, check.systemOffers == nil {
            issues.append("Couldn’t verify macOS offers. Check Software Update in Guest or choose Check Again.")
        }
        let library = VMInstallerLibrary(library: self.library)
        var items: [GuestInstallerItem] = []
        do {
            items = try await Task.detached(priority: .utility) { try library.catalog() }.value
        } catch {
            issues.append("Installer Library unavailable. Check local files and try again.")
        }
        var remote: [GuestCodexOffer] = []
        if inventory.entries.contains(where: { $0.id == "codex" && $0.managed == true }) {
            do {
                remote = try await VMCodexReleases.fetch()
            } catch {
                issues.append("Couldn’t check Codex releases. Local installers are still available.")
            }
        }
        var homebrew: VMHomebrewCatalog.Snapshot?
        if inventory.packages?.homebrew == true {
            let catalog = VMHomebrewCatalog(library: self.library)
            let search = await catalog.search("", refresh: false)
            if search.fresh { homebrew = try? catalog.read() }
            if homebrew?.fresh != true { issues.append("Homebrew catalog unavailable. Check again later.") }
        }
        guard status()?.installerReport(matching: boot)?.session == check.session else {
            throw AgentVMError("Guest changed. Check for updates again.")
        }
        let offers = VMSoftwareReview.offers(inventory: inventory, local: items, remote: remote, homebrew: homebrew)
        return .init(
            inventory: inventory, check: check, queue: try installationQueue.read(), offers: offers,
            issues: issues, media: items, connected: boot.networkConnected)
    }
}
