import Darwin
import Foundation
import Virtualization
import vmnet

struct VMPrivateSetupEndpoint: Codable, Equatable, Sendable {
    let hostAddress: String
    let guestAddress: String
    let macAddress: String
    let interfaceName: String
    let interfaceIndex: UInt32
}

enum VMPrivateSetupProof: String, Codable, Sendable {
    case network = "private-network-proof"
    case install = "ssh-install-proof"
    case verify = "ssh-retirement-proof"

    var workspace: String { self == .network ? "ssh-network-work" : "ssh-bootstrap-work" }
}

struct VMPrivateSetupTicket: Codable, Equatable, Sendable {
    let bootID: UUID
    let proof: VMPrivateSetupProof
    var priorRetirement: GuestSSHBootstrapReceipt?
}

extension VMRuntime {
    var bootstrapQuarantine: URL { directory.appending(path: ".ssh-bootstrap-pending") }
    var bootstrapResult: URL { directory.appending(path: "ssh-bootstrap-result", directoryHint: .isDirectory) }
    var privateSetupLock: URL { directory.appending(path: "private-setup.lock") }
    var privateSetupTicket: URL { directory.appending(path: ".private-network-boot.json") }

    func privateSetupDirectory(for request: GuestSSHBootstrapRequest) -> URL {
        directory.appending(path: "ssh-setup-\(request.nonce.uuidString)", directoryHint: .isDirectory)
    }

    func privateSetupResult(for journal: VMGuestSetupJournal?) -> URL {
        guard let journal else { return bootstrapResult }
        return privateSetupDirectory(for: journal.request).appending(path: "results", directoryHint: .isDirectory)
    }

    func hasBootstrapQuarantine() throws -> Bool {
        var info = stat()
        if lstat(bootstrapQuarantine.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw AgentVMError("Could not verify the VM’s temporary SSH cleanup.")
    }

    func checkPrivateSetupBoot(
        _ proof: VMPrivateSetupProof?, bootID: UUID, provisioning: VMGuestProvisioning?
    ) throws {
        guard let proof else {
            try requireGuestSetupComplete()
            return
        }
        let installsGuest = proof == .install || proof == .verify
        let journal = try automaticSetupAccount == nil ? nil : readGuestSetupJournal()
        if automaticSetupAccount != nil, journal == nil || !installsGuest {
            throw AgentVMError("This VM has no matching automatic setup authorization.")
        }
        guard try hasBootstrapQuarantine() == (installsGuest && journal == nil) else {
            throw AgentVMError("This VM is isolated until temporary SSH cleanup is verified.")
        }
        let reserved = try readPrivateSetupFile(VMPrivateSetupTicket.self, at: privateSetupTicket)
        guard reserved.bootID == bootID, reserved.proof == proof else {
            throw AgentVMError("This boot is not reserved for the private network proof.")
        }
        if installsGuest, !VMFileLock.isHeld(at: privateSetupLock) {
            throw AgentVMError("The private setup operation no longer owns this VM.")
        }
        switch proof {
        case .network:
            break
        case .install:
            let result = privateSetupResult(for: journal)
            try library.requireOwnedDirectory(result)
            let file = result.appending(path: GuestSSHBootstrapRequest.requestFilename)
            let request = try readPrivateSetupFile(GuestSSHBootstrapRequest.self, at: file)
            guard request.vmID == record.id, request.bootID == bootID,
                request.username == (automaticSetupAccount ?? provisioning?.proofAccount)?.username
            else { throw AgentVMError("The SSH setup request does not match the provisioned account and boot.") }
            if let journal {
                guard journal.phase == .installing, !journal.firstBootClaimed, journal.request == request else {
                    throw AgentVMError("This VM’s first private boot has already been claimed.")
                }
            }
        case .verify:
            guard let receipt = reserved.priorRetirement,
                receipt.request.vmID == record.id, receipt.request.bootID != bootID,
                receipt.remoteLoginOff, receipt.installed
            else { throw AgentVMError("The prior SSH retirement and clean shutdown could not be verified.") }
            if let journal {
                guard journal.phase == .retired, journal.provesRetirement, journal.retirement == receipt else {
                    throw AgentVMError("The prior SSH retirement was not recorded for this VM.")
                }
            } else if !hasCleanShutdown(bootID: receipt.request.bootID) {
                throw AgentVMError("The prior SSH retirement and clean shutdown could not be verified.")
            }
        }
    }

    func recordPrivateSetupClaim(bootID: UUID) throws {
        guard var journal = try readGuestSetupJournal(), journal.phase == .installing, !journal.firstBootClaimed,
            journal.request.bootID == bootID
        else {
            throw AgentVMError("This VM’s first private boot has already been claimed.")
        }
        journal.firstBootClaimed = true
        try library.write(journal, to: guestSetupJournal)
    }

    private func readPrivateSetupFile<T: Decodable>(_ type: T.Type, at file: URL) throws -> T {
        let identity = try VMFileIdentity(of: file)
        guard (1...4096).contains(identity.size) else { throw AgentVMError("The SSH setup request is invalid.") }
        return try library.read(type, from: file)
    }
}

@MainActor
struct VMPrivateSetupNetwork {
    enum Discovery {
        case waiting(String)
        case reachable(VMPrivateSetupEndpoint)
    }

    let attachment: VZNetworkDeviceAttachment
    private let subnet: UInt32
    private let netmask: UInt32
    private let macAddress: String

    init(mac: VZMACAddress) throws {
        let interfaces = try Self.ipv4Interfaces()
        var status = vmnet_return_t.VMNET_FAILURE
        guard let configuration = vmnet_network_configuration_create(.VMNET_HOST_MODE, &status) else {
            throw AgentVMError("Could not configure host-only vmnet (status \(status.rawValue)).")
        }
        vmnet_network_configuration_disable_dns_proxy(configuration)
        vmnet_network_configuration_disable_router_advertisement(configuration)
        guard let network = vmnet_network_create(configuration, &status) else {
            throw AgentVMError("Could not create host-only vmnet (status \(status.rawValue)).")
        }
        var actualAddress = in_addr()
        var actualMask = in_addr()
        vmnet_network_get_ipv4_subnet(network, &actualAddress, &actualMask)
        let assignedMask = UInt32(bigEndian: actualMask.s_addr)
        let assignedSubnet = UInt32(bigEndian: actualAddress.s_addr) & assignedMask
        let device: VZNetworkDeviceAttachment? = VZVmnetNetworkDeviceAttachment(network: network)
        guard assignedSubnet != 0, assignedMask > 0, assignedMask <= 0xffff_fffc, let device
        else {
            throw AgentVMError("Virtualization did not supply a host-only IPv4 subnet.")
        }
        let overlaps = interfaces.contains { interface in
            let mask = interface.netmask & assignedMask
            return interface.address & mask == assignedSubnet & mask
        }
        guard !overlaps else { throw AgentVMError("The private setup network overlaps an existing interface.") }
        attachment = device
        netmask = assignedMask
        subnet = assignedSubnet
        macAddress = mac.string
    }

    func findEndpoint(until expiry: ContinuousClock.Instant) async throws -> Discovery {
        let links = try Self.ipv4Interfaces().filter { $0.address == subnet + 1 && $0.netmask == netmask }
        guard links.count == 1, let link = links.first else {
            return .waiting("The Mac did not expose a unique interface for the host-only subnet.")
        }
        let index = if_nametoindex(link.name)
        guard index != 0 else { return .waiting("The private interface no longer exists.") }
        guard let leases = try Self.readLeases() else {
            return .waiting("The Mac did not expose a readable DHCP lease file.")
        }
        let candidates = Self.leasedAddresses(for: macAddress, in: leases, now: Date()).filter {
            $0 & netmask == subnet && $0 > subnet + 1 && $0 < (subnet | ~netmask)
        }
        guard candidates.count == 1, let guestAddress = candidates.first else {
            return .waiting("No unique, unexpired DHCP lease matched the proof VM’s MAC on the host-only subnet.")
        }
        let endpoint = VMPrivateSetupEndpoint(
            hostAddress: Self.ipv4(link.address), guestAddress: Self.ipv4(guestAddress),
            macAddress: macAddress, interfaceName: link.name, interfaceIndex: index)
        if await Self.respondsToPing(endpoint, until: expiry) { return .reachable(endpoint) }
        return .waiting("The proof VM’s DHCP address did not respond on the private interface.")
    }

    static func leasedAddresses(for mac: String, in leases: String, now: Date) -> Set<UInt32> {
        var matches: Set<UInt32> = []
        for block in leases.split(separator: "{", omittingEmptySubsequences: false).dropFirst() {
            guard let end = block.firstIndex(of: "}") else { continue }
            let record = block[..<end]
            var fields: [Substring: Substring] = [:]
            var duplicate = false
            for entry in record.split(whereSeparator: \.isNewline) {
                let pair = entry.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                if pair.count == 2, fields.updateValue(pair[1], forKey: pair[0]) != nil { duplicate = true }
            }
            guard !duplicate, let hardware = fields["hw_address"], hardware.hasPrefix("1,"),
                normalizeMAC(hardware.dropFirst(2)) == mac.lowercased(),
                let expiry = fields["lease"], expiry.hasPrefix("0x"),
                let time = UInt64(expiry.dropFirst(2), radix: 16),
                TimeInterval(time) > now.timeIntervalSince1970, let ip = fields["ip_address"]
            else { continue }
            var address = in_addr()
            if inet_pton(AF_INET, String(ip), &address) == 1 {
                matches.insert(UInt32(bigEndian: address.s_addr))
            }
        }
        return matches
    }

    private static func normalizeMAC(_ hardware: Substring) -> String? {
        let fields = hardware.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 6 else { return nil }
        let octets = fields.compactMap { $0.count <= 2 ? UInt8($0, radix: 16) : nil }
        guard octets.count == 6 else { return nil }
        return octets.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    private static func readLeases() throws -> String? {
        let capacity = 1_048_576
        let descriptor = open("/private/var/db/dhcpd_leases", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor == -1, errno == ENOENT { return nil }
        guard descriptor >= 0 else {
            throw AgentVMError("Could not read the host DHCP lease file (errno \(errno)).")
        }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == 0,
            info.st_mode & 0o022 == 0, info.st_size <= off_t(capacity)
        else {
            throw AgentVMError("The host DHCP lease file could not be verified.")
        }
        guard let data = try input.read(upToCount: capacity + 1), data.count <= capacity else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func respondsToPing(_ endpoint: VMPrivateSetupEndpoint, until expiry: ContinuousClock.Instant)
        async -> Bool
    {
        let probe = Process()
        probe.executableURL = URL(filePath: "/sbin/ping")
        probe.arguments = [
            "-n", "-b", endpoint.interfaceName, "-S", endpoint.hostAddress, "-c", "1", "-t", "2",
            endpoint.guestAddress,
        ]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        do {
            try probe.run()
            defer { if probe.isRunning { probe.terminate() } }
            let end = min(ContinuousClock.now + .seconds(2), expiry)
            while probe.isRunning, ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(50))
            }
            return !probe.isRunning && probe.terminationReason == .exit && probe.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func ipv4Interfaces() throws -> [(name: String, address: UInt32, netmask: UInt32)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { throw AgentVMError("Could not inspect the Mac’s network interfaces.") }
        guard let list else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0.pointee.ifa_next }).compactMap { entry in
            let interface = entry.pointee
            guard let address = interface.ifa_addr, address.pointee.sa_family == AF_INET,
                let mask = interface.ifa_netmask, let name = interface.ifa_name
            else { return nil }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            return (String(cString: name), UInt32(bigEndian: ip), UInt32(bigEndian: netmask))
        }
    }

    private static func ipv4(_ address: UInt32) -> String {
        [24, 16, 8, 0].map { String((address >> $0) & 255) }.joined(separator: ".")
    }

    static func hasHostAddress(_ endpoint: VMPrivateSetupEndpoint) throws -> Bool {
        try ipv4Interfaces().contains { ipv4($0.address) == endpoint.hostAddress }
    }
}
