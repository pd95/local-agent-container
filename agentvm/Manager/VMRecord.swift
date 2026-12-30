import Foundation

struct VMRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    let release: String
    let build: String
    let diskGiB: Int
    var cpuCount: Int
    var memoryGiB: Int
    var minimumResources: VMResourceMinimum?
    var baseRevisionID: UUID?
    var networkOnStart: Bool?
    var guestCommandsOnStart: Bool?
    var automaticGuestUpdates: Bool?
    var guestAccount: VMGuestAccount?
    var temporaryTest: Bool?
    var refreshSourceRevisionID: UUID?
    var sharedFolders: [VMSharedFolder]?
    var lastInteractiveShareReadOnly: Bool?
    var setupPlan: VMSetupPlan?
    var upgradeSourceVMID: UUID?
    var copyCodexOnUpgrade: Bool?
    var temporaryClone: Bool?
    // Older temporary clones have no deletion opt-in and continue to use Finder Trash.
    var deleteOnCleanShutdown: Bool?
    var guestSystem: VMGuestSystem?
    var unattendedUse: GuestSetupPlan.UnattendedUse?
    var verifiedNever: GuestSessionSettings.Login?

    var temporaryDisposalNotice: String {
        deleteOnCleanShutdown == true
            ? "A clean shutdown permanently deletes this VM and its files. Shared Mac folders stay in place."
            : "A clean shutdown moves this VM to Finder Trash."
    }

    var connectsNetworkOnStart: Bool { networkOnStart != false }

    var allowsGuestCommandsOnStart: Bool { guestCommandsOnStart == true }

    var newFolderReadOnly: Bool { lastInteractiveShareReadOnly ?? true }

    var isCloneSource: Bool { temporaryTest != true && refreshSourceRevisionID == nil }

    var allowsInstallerMedia: Bool { temporaryTest != true }

    var guestVersion: GuestMacOSVersion? { guestSystem?.version ?? GuestMacOSVersion(release) }

    var supportsSharedFolders: Bool { (guestVersion?.major ?? 0) >= VMSharedFolder.minimumGuestMajor }

    var supportsAgentVMGuest: Bool { (guestVersion?.major ?? 0) >= 15 }

    func resourceMinimum() throws -> VMResourceMinimum {
        if let minimumResources { return minimumResources }
        guard let memory = UInt64(exactly: memoryGiB), memory <= UInt64.max / VMResourceBounds.gibibyte else {
            throw AgentVMError("The selected VM has invalid memory settings.")
        }
        return VMResourceMinimum(cpuCount: cpuCount, memoryBytes: memory * VMResourceBounds.gibibyte)
    }

    var supportsGuestAccount: Bool {
        guard let major = Int(release.split(separator: ".").first ?? "") else { return false }
        return major >= 27
    }
}

struct VMResourceMinimum: Codable, Equatable, Sendable {
    let cpuCount: Int
    let memoryBytes: UInt64
}

struct VMCreation: Codable, Equatable, Sendable {
    var image: URL?
    var name = ""
    var diskGiB = 160
    var cpuCount = 4
    var memoryGiB = 8
    var guestAccount: VMGuestAccount?
    var networkOnStart: Bool?
    var sharedFolders: [VMSharedFolder]?
    var installers: VMInstallerSelection?
    var software: GuestInstallationQueue?
    var savesSetupPlan: Bool?

    func validatedImage() throws -> URL {
        guard let image, image.isFileURL, image.pathExtension.lowercased() == "ipsw",
            try image.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
            FileManager.default.isReadableFile(atPath: image.path)
        else {
            throw AgentVMError("Choose a readable macOS restore image (.ipsw).")
        }
        guard VMResourceBounds.diskGiB.contains(diskGiB), cpuCount > 0,
            memoryGiB > 0, UInt64(memoryGiB) <= UInt64.max >> 30
        else {
            throw AgentVMError("Enter positive whole values for disk size, CPU cores, and memory.")
        }
        _ = try Self.validatedName(name)
        return image
    }

    static func validatedName(_ name: String, requiresName: Bool = false) throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if requiresName, trimmedName.isEmpty { throw AgentVMError("Enter a VM name.") }
        guard trimmedName.utf8.count <= 80,
            !trimmedName.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            })
        else {
            throw AgentVMError("Use a VM name up to 80 bytes without control characters.")
        }
        return trimmedName
    }
}

struct AgentVMError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}
