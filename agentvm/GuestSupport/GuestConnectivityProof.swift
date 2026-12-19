#if DEBUG
    import Darwin
    import Foundation

    struct GuestConnectivityProof: Codable, Equatable, Sendable {
        let bootID: String
        let interface: String
        let matchedCurrentMAC: Bool
        let pinnedAddress: String?
        let transfer: Transfer
        let defaultRouteTransfer: Transfer?

        var connectionFailed: Bool {
            transfer.connectionFailed || (transfer.exitCode == 45 && defaultRouteTransfer?.connectionFailed == true)
        }

        struct Transfer: Codable, Equatable, Sendable {
            let exitCode: Int32
            let statusCode: Int?
            let remoteAddress: String
            let connectTime: Double?
            let connections: Int?

            var reachedApple: Bool { exitCode == 0 && statusCode == 200 }
            var connectionFailed: Bool {
                [7, 28].contains(exitCode) && statusCode == 0 && connectTime == 0 && connections == 0
            }
        }

        var encoded: String? {
            guard let data = try? JSONEncoder().encode(self) else { return nil }
            return String(data: data, encoding: .utf8)
        }

        static func guestSample(mac: String, priorInterface: String?, pin: String?) -> Self? {
            let matchedInterface = interfaceName(for: mac)
            guard let interface = matchedInterface ?? priorInterface, let bootID = guestBootID(),
                let transfer = requestApple(on: interface, pin: pin)
            else { return nil }
            // curl may be unable to bind an adapter with no address. In that case also try the guest's default route.
            let defaultRouteTransfer = transfer.exitCode == 45 && pin != nil ? requestApple(pin: pin) : nil
            return Self(
                bootID: bootID, interface: interface, matchedCurrentMAC: matchedInterface != nil,
                pinnedAddress: pin, transfer: transfer,
                defaultRouteTransfer: defaultRouteTransfer)
        }

        static func requestApple(on interface: String? = nil, pin: String? = nil) -> Transfer? {
            let process = Process()
            let output = Pipe()
            let url = "https://www.apple.com/library/test/success.html?agentvm=\(UUID().uuidString)"
            process.executableURL = URL(filePath: "/usr/bin/curl")
            var arguments = [
                "--disable", "-4", "--noproxy", "*", "--connect-timeout", "2", "--max-time", "3",
                "--silent", "--fail", "--output", "/dev/null", "--write-out",
                "%{http_code}|%{remote_ip}|%{time_connect}|%{num_connects}",
            ]
            if let interface { arguments += ["--interface", interface] }
            if let pin {
                var address = in_addr()
                guard inet_pton(AF_INET, pin, &address) == 1 else { return nil }
                arguments += ["--resolve", "www.apple.com:443:\(pin)"]
            }
            process.arguments = arguments + [url]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            try? output.fileHandleForWriting.close()
            process.waitUntilExit()
            let status = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let fields = status.split(separator: "|", omittingEmptySubsequences: false)
            guard process.terminationReason == .exit, fields.count == 4 else { return nil }
            return Transfer(
                exitCode: process.terminationStatus, statusCode: Int(fields[0]), remoteAddress: String(fields[1]),
                connectTime: Double(fields[2]), connections: Int(fields[3]))
        }

        private static func interfaceName(for mac: String) -> String? {
            var list: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&list) == 0 else { return nil }
            defer { if let list { freeifaddrs(list) } }
            var cursor = list
            while let address = cursor?.pointee {
                defer { cursor = address.ifa_next }
                guard let pointer = address.ifa_addr, pointer.pointee.sa_family == AF_LINK,
                    Int(pointer.pointee.sa_len) >= MemoryLayout<sockaddr_dl>.size
                else { continue }
                let link = pointer.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
                guard link.sdl_alen == 6 else { continue }
                let bytes = withUnsafeBytes(of: link.sdl_data) { Array($0.dropFirst(Int(link.sdl_nlen)).prefix(6)) }
                let formatted = bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
                if formatted == mac { return String(cString: address.ifa_name) }
            }
            return nil
        }

        private static func guestBootID() -> String? {
            var value = [CChar](repeating: 0, count: 64)
            var size = value.count
            guard sysctlbyname("kern.bootsessionuuid", &value, &size, nil, 0) == 0 else { return nil }
            let text = String(decoding: value.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            return UUID(uuidString: text) == nil ? nil : text
        }
    }
#endif
