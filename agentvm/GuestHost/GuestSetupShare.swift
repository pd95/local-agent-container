import Foundation
import Virtualization

@MainActor
enum GuestSetupShare {
    static func attach(
        to configuration: VZVirtualMachineConfiguration, privateResult: URL? = nil,
        sharedFolders: [VMSharedFolder] = [],
        developerTools: URL? = nil
    ) throws {
        guard let directory = Bundle.main.resourceURL?.appending(path: "AgentVM Setup", directoryHint: .isDirectory),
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
                directories[folder.name] = VZSharedDirectory(url: url, readOnly: folder.readOnly)
            }
            if let developerTools {
                directories[GuestDeveloperToolsJob.shareName] = VZSharedDirectory(url: developerTools, readOnly: true)
            }
        }
        device.share = VZMultipleDirectoryShare(directories: directories)
        configuration.directorySharingDevices = [device]
        configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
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
}
