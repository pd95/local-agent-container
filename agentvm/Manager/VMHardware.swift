import DiskImageKit
import Foundation
import Virtualization

@MainActor
enum VMHardware {
    static func create(
        options: VMCreation,
        image: VZMacOSRestoreImage,
        directory: URL
    ) throws -> VZVirtualMachine {
        guard let requirements = image.mostFeaturefulSupportedConfiguration else {
            throw AgentVMError("This Mac does not support the selected restore image.")
        }
        let minCPU = max(
            requirements.minimumSupportedCPUCount, VZVirtualMachineConfiguration.minimumAllowedCPUCount)
        let maxCPU = VZVirtualMachineConfiguration.maximumAllowedCPUCount
        let minMemory = max(
            requirements.minimumSupportedMemorySize, VZVirtualMachineConfiguration.minimumAllowedMemorySize)
        let maxMemory = VZVirtualMachineConfiguration.maximumAllowedMemorySize
        let memory = UInt64(options.memoryGiB) << 30
        guard options.cpuCount >= minCPU, options.cpuCount <= maxCPU,
            memory >= minMemory, memory <= maxMemory
        else {
            throw AgentVMError(
                "This image needs \(minCPU)–\(maxCPU) CPU cores and "
                    + "\((minMemory + (1 << 30) - 1) >> 30)–\(maxMemory >> 30) GiB of memory."
            )
        }
        let model = requirements.hardwareModel
        try model.dataRepresentation.write(to: directory.appending(path: "hardware"))
        try VZMacMachineIdentifier().dataRepresentation.write(to: directory.appending(path: "identity"))
        let macAddress = VZMACAddress.randomLocallyAdministered()
        try Data(macAddress.string.utf8).write(to: directory.appending(path: "mac-address"))
        _ = try VZMacAuxiliaryStorage(
            creatingStorageAt: directory.appending(path: "auxiliary"), hardwareModel: model, options: [])
        _ = try DiskImage(
            creating: .asif(
                url: directory.appending(path: "disk.asif"), blockCount: options.diskGiB << 21, blockSize: .bytes512))
        return try machine(directory: directory, cpuCount: options.cpuCount, memoryGiB: options.memoryGiB)
    }

    static func machine(
        directory: URL,
        cpuCount: Int,
        memoryGiB: Int,
        networkConnected: Bool = true,
        offersGuestSetup: Bool = false
    ) throws -> VZVirtualMachine {
        guard
            let hardware = VZMacHardwareModel(
                dataRepresentation: try Data(contentsOf: directory.appending(path: "hardware"))),
            let identity = VZMacMachineIdentifier(
                dataRepresentation: try Data(contentsOf: directory.appending(path: "identity"))),
            let address = VZMACAddress(
                string: try String(contentsOf: directory.appending(path: "mac-address"), encoding: .utf8))
        else {
            throw AgentVMError("The saved VM hardware information is invalid.")
        }

        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = hardware
        platform.machineIdentifier = identity
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(contentsOf: directory.appending(path: "auxiliary"))

        let display = VZMacGraphicsDeviceConfiguration()
        display.displays = [
            VZMacGraphicsDisplayConfiguration(widthInPixels: 1440, heightInPixels: 900, pixelsPerInch: 110)
        ]
        let network = VZVirtioNetworkDeviceConfiguration()
        network.macAddress = address
        if networkConnected {
            network.attachment = VZNATNetworkDeviceAttachment()
        }
        let disk = try DiskImage(opening: .open(url: directory.appending(path: "disk.asif")))
        let attachment = try VZDiskImageStorageDeviceAttachment(diskImage: disk)
        let configuration = VZVirtualMachineConfiguration()
        configuration.platform = platform
        configuration.bootLoader = VZMacOSBootLoader()
        configuration.cpuCount = cpuCount
        configuration.memorySize = UInt64(memoryGiB) << 30
        configuration.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]
        configuration.graphicsDevices = [display]
        configuration.keyboards = [VZUSBKeyboardConfiguration()]
        configuration.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        configuration.networkDevices = [network]
        if offersGuestSetup {
            try GuestSetupShare.attach(to: configuration)
        }
        do {
            try configuration.validate()
        } catch {
            throw AgentVMError("VM configuration validation failed: \(error as NSError)")
        }
        return VZVirtualMachine(configuration: configuration, queue: .main)
    }
}
