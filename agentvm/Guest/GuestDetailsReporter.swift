import Darwin
import Foundation

enum GuestDetailsReporter {
    static let system: VMGuestSystem = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return VMGuestSystem(
            release: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)", build: build())
    }()

    static func collect() -> GuestDetails {
        let volume = try? URL(filePath: "/", directoryHint: .isDirectory).resourceValues(forKeys: [
            .volumeAvailableCapacityKey
        ])
        let availableBytes = volume?.volumeAvailableCapacity.map(Int64.init)
        let xcodeURL = URL(filePath: "/Applications/Xcode.app", directoryHint: .isDirectory)
        let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].map { detect(URL(filePath: $0)) }
        let brewNotFound: GuestDetails.Tool = brew.contains(.unavailable) ? .unavailable : .notDetected
        return GuestDetails(
            macOSVersion: system.release, macOSBuild: system.build, availableBytes: availableBytes,
            xcode: detect(xcodeURL, directory: true),
            commandLineTools: detect(URL(filePath: "/Library/Developer/CommandLineTools/usr/bin/clang")),
            homebrew: brew.contains(.detected) ? .detected : brewNotFound)
    }

    private static func build() -> String? {
        var chars = [UInt8](repeating: 0, count: 64)
        var size = chars.count
        guard sysctlbyname("kern.osversion", &chars, &size, nil, 0) == 0, size > 1, size <= chars.count,
            chars[size - 1] == 0
        else { return nil }
        let value = String(decoding: chars.prefix(size - 1), as: UTF8.self)
        return GuestDetails.isVersionText(value) ? value : nil
    }

    private static func detect(_ url: URL, directory: Bool = false) -> GuestDetails.Tool {
        do {
            let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            let exists = directory ? values.isDirectory : values.isRegularFile
            return exists.map { $0 ? .detected : .notDetected } ?? .unavailable
        } catch CocoaError.fileReadNoSuchFile {
            return .notDetected
        } catch CocoaError.fileNoSuchFile {
            return .notDetected
        } catch {
            return .unavailable
        }
    }
}
