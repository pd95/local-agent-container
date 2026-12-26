import Foundation

enum GuestHomebrewPackage {
    static let receipt = "sh.brew.homebrew"
    static let prefix = "/opt/homebrew"
    static let executable = "\(prefix)/bin/brew"

    static var toolchainEnvironment: [String] {
        guard FileManager.default.isExecutableFile(atPath: GuestToolInstallation.cltCompiler) else { return [] }
        return ["DEVELOPER_DIR=\(GuestToolInstallation.cltDirectory)"]
    }

    static func isTrustedSignature(_ output: String) -> Bool {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let leaf = lines.first { $0.hasPrefix("1. ") }
        return lines.contains("Status: signed by a developer certificate issued by Apple for distribution")
            && leaf?.hasPrefix("1. Developer ID Installer: ") == true
            && leaf?.hasSuffix(" (927JGANW46)") == true
    }

    static func release(distribution: Data, component: Data, guest: GuestMacOSVersion) -> String? {
        let parseOptions: XMLNode.Options = [.nodeLoadExternalEntitiesNever]
        guard let product = try? XMLDocument(data: distribution, options: parseOptions),
            let root = product.rootElement(), root.name == "installer-gui-script",
            let target = root.elements(forName: "options").first,
            target.attribute(forName: "hostArchitectures")?.stringValue == "arm64",
            target.attribute(forName: "rootVolumeOnly")?.stringValue == "true",
            let references = try? product.nodes(forXPath: "/installer-gui-script//pkg-ref"),
            let package = try? XMLDocument(data: component, options: parseOptions).rootElement(),
            package.name == "pkg-info", package.attribute(forName: "identifier")?.stringValue == receipt,
            package.attribute(forName: "install-location")?.stringValue == "/",
            let version = package.attribute(forName: "version")?.stringValue, isSupportedRelease(version)
        else { return nil }
        let versionsPath = "/installer-gui-script/allowed-os-versions/os-version"
        guard let releases = try? product.nodes(forXPath: versionsPath) else { return nil }
        let supportsGuest = releases.contains { entry in
            guard let text = (entry as? XMLElement)?.attribute(forName: "min")?.stringValue,
                let minimum = GuestMacOSVersion(text)
            else { return false }
            return guest >= minimum
        }
        guard supportsGuest else { return nil }
        if let minimum = package.attribute(forName: "minimumSystemVersion")?.stringValue {
            guard let minimum = GuestMacOSVersion(minimum), guest >= minimum else { return nil }
        }
        var payloads = 0
        for reference in references {
            guard let element = reference as? XMLElement,
                element.attribute(forName: "id")?.stringValue == receipt
            else { return nil }
            let name = element.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { continue }
            guard name == "#Homebrew.pkg" || name == "Homebrew.pkg",
                element.attribute(forName: "version")?.stringValue == version
            else { return nil }
            payloads += 1
        }
        return payloads == 1 ? version : nil
    }

    static func version(from output: String) -> String? {
        let prefix = "Homebrew "
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(prefix) }) else {
            return nil
        }
        let version = String(line.dropFirst(prefix.count))
        return isSupportedRelease(version) ? version : nil
    }

    static func installedVersion(
        output: String, package: String, receipt: String?, freshlyInstalled: Bool
    ) -> String? {
        guard receipt == package, isSupportedRelease(package),
            let version = version(from: output), let actual = GuestMacOSVersion(version),
            let expected = GuestMacOSVersion(package)
        else { return nil }
        // The official package can fetch the latest stable tag during a fresh installation.
        return version == package || (freshlyInstalled && actual > expected) ? version : nil
    }

    private static func isSupportedRelease(_ version: String) -> Bool {
        // Homebrew 7.0.4 fixes the upstream Developer ID package advisory GHSA-wh9r-xjmq-6v2h.
        guard version.split(separator: ".", omittingEmptySubsequences: false).count == 3,
            let release = GuestMacOSVersion(version), let minimum = GuestMacOSVersion("7.0.4")
        else { return false }
        return release >= minimum
    }
}
