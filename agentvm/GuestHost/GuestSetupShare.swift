import Foundation
import Virtualization

@MainActor
enum GuestSetupShare {
    static func attach(
        to configuration: VZVirtualMachineConfiguration, privateResult: URL? = nil,
        sharedFolders: [VMSharedFolder] = [],
        developerTools: URL? = nil, setup: URL? = nil
    ) throws {
        let defaultSetup = Bundle.main.resourceURL?.appending(path: "AgentVM Setup", directoryHint: .isDirectory)
        guard let directory = setup ?? defaultSetup,
            let app = Bundle(url: directory.appending(path: "AgentVM-Guest.app")),
            app.bundleIdentifier == "local.agentctl.AgentVM.Guest"
        else {
            throw AgentVMError("The AgentVM app does not contain AgentVM-Guest. Rebuild the AgentVM scheme.")
        }
        let share = VZSharedDirectory(url: directory, readOnly: true)
        let device = VZVirtioFileSystemDeviceConfiguration(
            tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
        var directories = [VMSharedFolder.setupName: share]
        if let privateResult {
            directories[GuestSSHBootstrapRequest.shareName] = VZSharedDirectory(url: privateResult, readOnly: false)
        } else {
            let folders = try VMSharedFolder.resolveAll(sharedFolders, reserveInstallers: developerTools != nil)
            for (folder, url) in folders {
                directories[folder.mountName] = VZSharedDirectory(url: url, readOnly: folder.readOnly)
            }
            if let developerTools {
                directories[GuestDeveloperToolsJob.shareName] = VZSharedDirectory(url: developerTools, readOnly: true)
            }
        }
        device.share = VZMultipleDirectoryShare(directories: directories)
        configuration.directorySharingDevices = [device]
        configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    }

    static func liveDevice(in machine: VZVirtualMachine) throws -> VZVirtioFileSystemDevice {
        let devices = machine.directorySharingDevices.compactMap { $0 as? VZVirtioFileSystemDevice }
        guard devices.count == 1, let device = devices.first,
            device.tag == VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag
        else { throw AgentVMError("The VM’s automatic share is unavailable. Shut down and check Shared Folders.") }
        return device
    }

    static func changing(
        _ folder: VMSharedFolder, in current: VZMultipleDirectoryShare, boot: VMBoot,
        adding: Bool, mountName: String, setup: URL, installers: URL?
    ) throws -> VZMultipleDirectoryShare {
        var directories = current.directories
        let systemCount = installers == nil ? 1 : 2
        guard let active = boot.activeShares, directories.count == active.count + systemCount,
            directories[VMSharedFolder.setupName]?.isReadOnly == true,
            directories[VMSharedFolder.setupName]?.url.path == setup.path,
            directories[GuestDeveloperToolsJob.shareName]?.url.path == installers?.path,
            installers == nil || directories[GuestDeveloperToolsJob.shareName]?.isReadOnly == true,
            active.allSatisfy({ project in
                let entry = directories[boot.mountName(for: project)]
                return entry?.url.path == project.path && entry?.isReadOnly == project.readOnly
            })
        else { throw AgentVMError("The VM’s shared folders changed. Check their status before continuing.") }
        if adding {
            guard !directories.keys.contains(where: { $0.caseInsensitiveCompare(mountName) == .orderedSame })
            else { throw AgentVMError("The project is already attached.") }
            directories[mountName] = VZSharedDirectory(url: try folder.resolve(), readOnly: folder.readOnly)
        } else {
            guard folder.project != nil, active.contains(folder), mountName == boot.mountName(for: folder) else {
                throw AgentVMError("The project changed. Reopen Shared Folders.")
            }
            directories.removeValue(forKey: mountName)
        }
        return VZMultipleDirectoryShare(directories: directories)
    }

    static func matches(_ actual: VZDirectoryShare?, expected: VZMultipleDirectoryShare) -> Bool {
        guard let actual = actual as? VZMultipleDirectoryShare,
            actual.directories.count == expected.directories.count
        else { return false }
        return expected.directories.allSatisfy { name, entry in
            actual.directories[name]?.url == entry.url && actual.directories[name]?.isReadOnly == entry.isReadOnly
        }
    }

    static func addInstallers(_ directory: URL, to machine: VZVirtualMachine) throws {
        let name = GuestDeveloperToolsJob.shareName
        guard let device = machine.directorySharingDevices.compactMap({ $0 as? VZVirtioFileSystemDevice }).first,
            let share = device.share as? VZMultipleDirectoryShare,
            share.directories[VMSharedFolder.setupName] != nil, share.directories[name] == nil
        else { throw AgentVMError("Could not add the AgentVM Installers share.") }
        var directories = share.directories
        directories[name] = VZSharedDirectory(url: directory, readOnly: true)
        device.share = VZMultipleDirectoryShare(directories: directories)
        guard let attached = (device.share as? VZMultipleDirectoryShare)?.directories[name],
            attached.isReadOnly, attached.url.standardizedFileURL.path == directory.standardizedFileURL.path
        else { throw AgentVMError("Could not confirm the read-only AgentVM Installers share.") }
    }

    static func removeDeveloperTools(from machine: VZVirtualMachine) {
        for device in machine.directorySharingDevices {
            guard let virtio = device as? VZVirtioFileSystemDevice,
                let share = virtio.share as? VZMultipleDirectoryShare,
                share.directories[GuestDeveloperToolsJob.shareName] != nil
            else { continue }
            var remaining = share.directories
            remaining.removeValue(forKey: GuestDeveloperToolsJob.shareName)
            virtio.share = VZMultipleDirectoryShare(directories: remaining)
        }
    }

    static func mountCodexMigration(_ job: VMCodexMigration.Job, on machine: VZVirtualMachine) throws {
        let request = GuestCodexMigration.shareName(GuestCodexMigration.requestShare, for: job.request)
        let data = GuestCodexMigration.shareName(GuestCodexMigration.dataShare, for: job.request)
        let result = GuestCodexMigration.shareName(GuestCodexMigration.resultShare, for: job.request)
        let names = [request, data, result]
        guard let device = machine.directorySharingDevices.compactMap({ $0 as? VZVirtioFileSystemDevice }).first,
            let current = device.share as? VZMultipleDirectoryShare,
            !current.directories.keys.contains(where: { name in
                names.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
            })
        else { throw AgentVMError("The AgentVM Codex transfer share names are already in use.") }
        var shares = current.directories
        shares[request] = VZSharedDirectory(url: job.control, readOnly: true)
        shares[data] = VZSharedDirectory(url: job.data, readOnly: job.request.role == .import)
        shares[result] = VZSharedDirectory(url: job.results, readOnly: false)
        device.share = VZMultipleDirectoryShare(directories: shares)
        guard let mounted = device.share as? VZMultipleDirectoryShare,
            names.allSatisfy({ name in
                mounted.directories[name]?.url == shares[name]?.url
                    && mounted.directories[name]?.isReadOnly == shares[name]?.isReadOnly
            })
        else { throw AgentVMError("Could not mount the AgentVM Codex transfer shares.") }
    }

    static func unmountCodexMigration(_ job: VMCodexMigration.Job, from machine: VZVirtualMachine) {
        let roles = [
            GuestCodexMigration.requestShare: job.control,
            GuestCodexMigration.dataShare: job.data,
            GuestCodexMigration.resultShare: job.results,
        ]
        guard let device = machine.directorySharingDevices.compactMap({ $0 as? VZVirtioFileSystemDevice }).first,
            let current = device.share as? VZMultipleDirectoryShare
        else { return }
        var directories = current.directories
        for (role, url) in roles {
            let name = GuestCodexMigration.shareName(role, for: job.request)
            if directories[name]?.url == url { directories.removeValue(forKey: name) }
        }
        if directories.count != current.directories.count {
            device.share = VZMultipleDirectoryShare(directories: directories)
        }
    }
}
