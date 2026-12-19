import Foundation
import Virtualization

@MainActor
enum GuestSetupShare {
    static func attach(
        to configuration: VZVirtualMachineConfiguration, privateResult: URL? = nil, sharedFolders: [VMSharedFolder] = []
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
            for (folder, url) in try VMSharedFolder.resolveAll(sharedFolders) {
                directories[folder.name] = VZSharedDirectory(url: url, readOnly: folder.readOnly)
            }
        }
        device.share = VZMultipleDirectoryShare(directories: directories)
        configuration.directorySharingDevices = [device]
        configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    }
}
