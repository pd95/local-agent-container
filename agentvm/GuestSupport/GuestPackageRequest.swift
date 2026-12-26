import Foundation

struct GuestPackageRequest: Codable, Equatable, Sendable {
    enum Ecosystem: String, Codable, Sendable {
        case homebrew, python
    }

    enum HomebrewKind: String, Codable, Hashable, Sendable, CaseIterable {
        case formula, cask

        var flag: String { "--" + rawValue }
        var title: String { self == .formula ? "Formula" : "Cask" }
    }

    struct Identity: Codable, Hashable, Sendable {
        let ecosystem: Ecosystem
        let name: String
        let environment: String?
        var homebrewKind: HomebrewKind?

        var kind: HomebrewKind { homebrewKind ?? .formula }
        var id: String {
            let scope = environment ?? (kind == .cask ? "cask" : "default")
            return "\(ecosystem.rawValue):\(scope):\(name)"
        }
        var destination: String { environment.map { "Python · \($0)" } ?? "Homebrew \(kind.title)" }

        func isVersion(_ value: String) -> Bool {
            guard value.utf8.count <= 96 else { return false }
            if homebrewKind == .cask {
                return value != "latest" && value.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._+!,-]*/) != nil
            }
            return value.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._+!-]*/) != nil
        }

        var isValid: Bool {
            guard name.utf8.count <= 96, homebrewKind == nil || (ecosystem == .homebrew && homebrewKind == .cask)
            else { return false }
            switch ecosystem {
            case .homebrew:
                if homebrewKind == .cask {
                    let token = /[a-z0-9][a-z0-9+._-]*(?:@[a-z0-9][a-z0-9._-]*)?/
                    return environment == nil && !name.hasSuffix(".rb") && name.wholeMatch(of: token) != nil
                }
                let formula = /[a-z0-9][a-z0-9+._-]*(?:@[0-9]+(?:\.[0-9]+)*)?/
                return environment == nil && !name.hasSuffix(".rb") && name.wholeMatch(of: formula) != nil
            case .python:
                guard let environment, environment.utf8.count <= 48,
                    environment.wholeMatch(of: /[a-z0-9][a-z0-9_-]*/) != nil
                else { return false }
                return name.wholeMatch(of: /[a-z0-9]+(?:-[a-z0-9]+)*/) != nil
            }
        }
    }

    let identity: Identity
    let version: String?
    let createEnvironment: Bool

    init(
        ecosystem: Ecosystem, name: String, environment: String? = nil, version: String? = nil,
        createEnvironment: Bool = false, kind: HomebrewKind = .formula
    ) {
        let normalized = name.lowercased()
        let package = ecosystem == .python ? normalized.replacing(/[._-]+/, with: "-") : normalized
        identity = .init(
            ecosystem: ecosystem, name: package, environment: environment?.lowercased(),
            homebrewKind: kind == .cask ? .cask : nil)
        self.version = version
        self.createEnvironment = createEnvironment
    }

    var isValid: Bool {
        guard identity.isValid else { return false }
        if identity.ecosystem == .homebrew { return version == nil && !createEnvironment }
        return version.map { $0.utf8.count <= 48 && $0.wholeMatch(of: /[0-9]+(?:\.[0-9]+)*/) != nil } ?? true
    }

    var title: String {
        let requested = version.map { " == \($0)" } ?? ""
        return "\(identity.name)\(requested) · \(identity.destination)"
    }

    func accepts(_ observed: String) -> Bool {
        guard identity.isVersion(observed) else { return false }
        guard let version else { return true }
        guard observed.wholeMatch(of: /[0-9]+(?:\.[0-9]+)*/) != nil else { return false }
        func components(_ value: String) -> [Substring] {
            var parts = value.split(separator: ".").map { $0.drop(while: { $0 == "0" }) }
            while parts.last?.isEmpty == true { parts.removeLast() }
            return parts
        }
        return components(version) == components(observed)
    }

    var installArguments: [String] {
        switch identity.ecosystem {
        case .homebrew:
            return ["install", identity.kind.flag, identity.name]
        case .python:
            let requirement = identity.name + (version.map { "==\($0)" } ?? "")
            return [
                "-I", "-m", "pip", "--isolated", "--disable-pip-version-check", "--no-input", "install",
                "--only-binary=:all:", requirement,
            ]
        }
    }
}
