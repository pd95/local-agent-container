import DiskImageKit
import Foundation
import Virtualization

@MainActor
enum VMHardware {
    static func create(
        options: VMCreation,
        image: VZMacOSRestoreImage,
        directory: URL
    ) throws -> (machine: VZVirtualMachine, minimum: VMResourceMinimum) {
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
        try newIdentity().write(to: directory)
        _ = try VZMacAuxiliaryStorage(
            creatingStorageAt: directory.appending(path: "auxiliary"), hardwareModel: model, options: [])
        _ = try DiskImage(
            creating: .asif(
                url: directory.appending(path: "disk.asif"), blockCount: options.diskGiB << 21, blockSize: .bytes512))
        let minimum = VMResourceMinimum(
            cpuCount: requirements.minimumSupportedCPUCount, memoryBytes: requirements.minimumSupportedMemorySize)
        let vm = try machine(directory: directory, cpuCount: options.cpuCount, memoryGiB: options.memoryGiB)
        return (vm, minimum)
    }

    struct Identity: Sendable {
        let machineIdentifier: Data
        let macAddress: String

        func write(to directory: URL) throws {
            try machineIdentifier.write(to: directory.appending(path: "identity"))
            try Data(macAddress.utf8).write(to: directory.appending(path: "mac-address"))
        }
    }

    static func newIdentity() -> Identity {
        Identity(
            machineIdentifier: VZMacMachineIdentifier().dataRepresentation,
            macAddress: VZMACAddress.randomLocallyAdministered().string)
    }

    static func machine(
        directory: URL,
        cpuCount: Int,
        memoryGiB: Int,
        networkConnected: Bool = true,
        offersGuestSetup: Bool = false,
        baseDisk: URL? = nil,
        privateNetwork: VZNetworkDeviceAttachment? = nil,
        privateResult: URL? = nil
    ) throws -> VZVirtualMachine {
        let configuration = try configuration(
            directory: directory, cpuCount: cpuCount, memoryGiB: memoryGiB, networkConnected: networkConnected,
            offersGuestSetup: offersGuestSetup, baseDisk: baseDisk, privateNetwork: privateNetwork,
            privateResult: privateResult)
        return VZVirtualMachine(configuration: configuration, queue: .main)
    }

    static func configuration(
        directory: URL,
        cpuCount: Int,
        memoryGiB: Int,
        networkConnected: Bool,
        offersGuestSetup: Bool,
        baseDisk: URL?,
        privateNetwork: VZNetworkDeviceAttachment? = nil,
        privateResult: URL? = nil
    ) throws -> VZVirtualMachineConfiguration {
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
        if let privateNetwork {
            network.attachment = privateNetwork
        } else if networkConnected {
            network.attachment = VZNATNetworkDeviceAttachment()
        }
        let disk = try bootDisk(at: directory.appending(path: "disk.asif"), baseDisk: baseDisk)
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
            try GuestSetupShare.attach(to: configuration, privateResult: privateResult)
        }
        do {
            try configuration.validate()
        } catch {
            throw AgentVMError("VM configuration validation failed: \(error as NSError)")
        }
        return configuration
    }

    private static func bootDisk(at location: URL, baseDisk: URL?) throws -> DiskImage {
        if let baseDisk { return try VMCloneStore.openStack(at: location, baseDisk: baseDisk) }
        _ = try VMFileIdentity(of: location)
        let writable = try DiskImage(opening: .open(url: location))
        guard writable.parentUUID == nil else {
            throw AgentVMError("The clone is missing its base revision.")
        }
        return writable
    }
}
