import Darwin
import Foundation

struct GuestPackageTools: Sendable {
    struct Environment: Codable, Equatable, Sendable {
        let name: String
        let python: String
    }

    struct Snapshot: Codable, Equatable, Sendable {
        var installed: [GuestPackageRequest.Identity: String] = [:]
        var ambiguous: Set<GuestPackageRequest.Identity> = []
        var environments: [Environment] = []
        var homebrew = false
        var python = false
        var incomplete = false

        var isValid: Bool {
            let names = Set(environments.map(\.name))
            guard names.count == environments.count, names.count <= 48, installed.count + ambiguous.count <= 256,
                environments.allSatisfy({
                    GuestDetails.isVersionText($0.python)
                        && GuestPackageRequest.Identity(ecosystem: .python, name: "pip", environment: $0.name).isValid
                })
            else { return false }
            return installed.allSatisfy { id, version in
                id.isValid && id.isVersion(version) && !ambiguous.contains(id)
                    && (id.environment.map(names.contains) ?? homebrew)
            } && ambiguous.allSatisfy { $0.isValid && ($0.environment.map(names.contains) ?? homebrew) }
        }

        mutating func record(_ id: GuestPackageRequest.Identity, versions: [String]) {
            guard id.isValid else {
                incomplete = true
                return
            }
            guard !ambiguous.contains(id), installed[id] == nil, versions.count == 1,
                let version = versions.first, id.isVersion(version)
            else {
                installed[id] = nil
                ambiguous.insert(id)
                return
            }
            installed[id] = version
        }
    }

    enum Problem: String, Codable, Sendable, Error {
        case homebrewMissing, pythonMissing, environmentMissing, environmentExists, environmentInvalid
        case network, failed, unverified, canceled, caskFailed, formulaChanged

        var message: String {
            switch self {
            case .homebrewMissing: "Install Homebrew in Guest and check Command Line Tools, then retry."
            case .pythonMissing: "Install Python 3 in Guest, then check again."
            case .environmentMissing: "This environment is missing. Choose an existing environment or create a new one."
            case .environmentExists: "This environment already exists. Choose it or use a different name."
            case .environmentInvalid: "Check this environment’s Python and pip installation in Guest."
            case .network: "Connect the VM to the network, then retry."
            case .failed: "Installation failed. Check the package, version and Guest network, then retry."
            case .caskFailed: "Check the cask in Guest. It may require an interactive install in Guest Terminal."
            case .unverified: "Couldn’t verify this package in its destination. Check in Guest before retrying."
            case .canceled: "Canceled. Check the destination before retrying."
            case .formulaChanged: "Check the formula, pins and available version in Guest. Review updates again."
            }
        }
    }

    enum Result: Codable, Equatable, Sendable {
        case installed(String)
        case absent
        case problem(Problem)
    }

    typealias Command = @Sendable (URL, [String]) throws -> Data
    let root: URL
    let python: URL?
    let brew: URL?
    let run: Command

    private struct PythonInfo: Decodable {
        let executable: String
        let prefix: String
        let base: String
        let pip: String
        let version: String
    }

    private struct Distribution: Decodable {
        let name: String
        let version: String
    }

    private static let probe = """
        import json, sys, pip
        print(json.dumps(dict(executable=sys.executable, prefix=sys.prefix, base=sys.base_prefix,
                              pip=pip.__file__, version=sys.version.split()[0])))
        """

    private func directory(_ path: URL) -> Bool {
        var info = stat()
        return lstat(path.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid()
    }

    private func environment(_ name: String) throws -> (URL, Environment) {
        let path = root.appending(path: name, directoryHint: .isDirectory)
        guard directory(root), directory(path), directory(path.appending(path: "bin")) else {
            throw Problem.environmentInvalid
        }
        let config = path.appending(path: "pyvenv.cfg")
        let (file, _) = try GuestDeveloperToolsJob.openFile(config)
        try file.close()
        let executable = path.appending(path: "bin/python3")
        let result = try run(executable, ["-I", "-c", Self.probe])
        let info = try JSONDecoder().decode(PythonInfo.self, from: result)
        guard info.prefix == path.path, info.base != info.prefix, info.executable == executable.path,
            info.pip.hasPrefix(path.path + "/lib/"),
            URL(filePath: info.pip).resolvingSymlinksInPath().path.hasPrefix(
                path.resolvingSymlinksInPath().path + "/lib/"),
            GuestDetails.isVersionText(info.version)
        else { throw Problem.environmentInvalid }
        return (executable, .init(name: name, python: info.version))
    }

    private func create(_ name: String, job: UUID) throws {
        guard let python else { throw Problem.pythonMissing }
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard directory(root) else { throw Problem.environmentInvalid }
        let path = root.appending(path: name, directoryHint: .isDirectory)
        guard mkdir(path.path, 0o700) == 0 else {
            throw errno == EEXIST ? Problem.environmentExists : Problem.environmentInvalid
        }
        try Data(job.uuidString.utf8).write(to: path.appending(path: ".agentvm-creation"), options: .withoutOverwriting)
        _ = try run(python, ["-I", "-m", "venv", path.path])
    }

    private func createdBy(_ job: UUID, at path: URL) -> Bool {
        guard directory(path),
            let (file, size) = try? GuestDeveloperToolsJob.openFile(path.appending(path: ".agentvm-creation"))
        else { return false }
        defer { try? file.close() }
        let expected = Data(job.uuidString.utf8)
        return size == expected.count && (try? file.read(upToCount: expected.count)) == expected
    }

    private func packages(in name: String, snapshot: inout Snapshot) throws {
        let (executable, _) = try environment(name)
        let arguments = [
            "-I", "-m", "pip", "--isolated", "--disable-pip-version-check", "list", "--format=json", "--local",
        ]
        let data = try run(executable, arguments)
        let list = try JSONDecoder().decode([Distribution].self, from: data)
        for package in list {
            let id = GuestPackageRequest(ecosystem: .python, name: package.name, environment: name).identity
            snapshot.record(id, versions: [package.version])
        }
    }

    private func homebrew(_ kind: GuestPackageRequest.HomebrewKind, snapshot: inout Snapshot) throws {
        guard let brew else { throw Problem.homebrewMissing }
        let data = try run(brew, ["list", kind.flag, "--versions"])
        guard let output = String(data: data, encoding: .utf8) else { throw Problem.unverified }
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard !fields.isEmpty else { continue }
            let id = GuestPackageRequest(ecosystem: .homebrew, name: String(fields[0]), kind: kind).identity
            snapshot.record(id, versions: fields.dropFirst().map(String.init))
        }
    }

    func snapshot() throws -> Snapshot {
        var result = Snapshot()
        result.homebrew = brew != nil
        result.python = python != nil
        if brew != nil {
            for kind in GuestPackageRequest.HomebrewKind.allCases {
                do { try homebrew(kind, snapshot: &result) } catch { result.incomplete = true }
            }
        }
        guard directory(root) else { return result }
        let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for child in children {
            let name = child.lastPathComponent
            let id = GuestPackageRequest(ecosystem: .python, name: "pip", environment: name).identity
            guard id.isValid, let (_, info) = try? environment(name) else {
                result.incomplete = true
                continue
            }
            result.environments.append(info)
            do { try packages(in: name, snapshot: &result) } catch { result.incomplete = true }
        }
        result.environments.sort { $0.name < $1.name }
        if result.installed.count + result.ambiguous.count > 256 {
            result.incomplete = true
            let retained = Set(result.installed.keys).union(result.ambiguous).sorted { $0.id < $1.id }.prefix(256)
            let ids = Set(retained)
            result.installed = result.installed.filter { ids.contains($0.key) }
            result.ambiguous.formIntersection(ids)
        }
        if !result.isValid {
            result.incomplete = true
            result.installed.removeAll()
            result.ambiguous.removeAll()
            result.environments = Array(result.environments.prefix(48))
        }
        return result
    }

    func perform(
        _ request: GuestPackageRequest, install: Bool, network: Bool, job: UUID = UUID(), retry: Bool = false,
        update: GuestSoftwareUpdate? = nil
    ) -> Result {
        guard request.isValid else { return .problem(.unverified) }
        let id = request.identity
        do {
            let executable: URL
            if let name = id.environment {
                let path = root.appending(path: name)
                var info = stat()
                if lstat(path.path, &info) != 0 {
                    guard errno == ENOENT else { return .problem(.environmentInvalid) }
                    guard install, request.createEnvironment, !retry else { return .problem(.environmentMissing) }
                    guard network else { return .problem(.network) }
                    try create(name, job: job)
                } else if request.createEnvironment, !createdBy(job, at: path) {
                    return .problem(.environmentExists)
                }
                executable = try environment(name).0
            } else {
                guard let brew else { return .problem(.homebrewMissing) }
                executable = brew
            }
            if let update, case .formula(let selected, let version) = update.source {
                guard request == selected, id.ecosystem == .homebrew, id.kind == .formula,
                    !id.name.contains("@"), GuestSoftwareUpdate.newer(version, than: update.installed)
                else { return .problem(.formulaChanged) }
                return try upgradeFormula(
                    executable, name: id.name, installed: update.installed, target: version,
                    install: install, network: network)
            }
            let before: String?
            do {
                before = try observed(id)
            } catch Problem.failed where install && !network && id.ecosystem == .homebrew {
                // A fresh Homebrew installation may need to fetch its runtime before it can list packages.
                return .problem(.network)
            }
            if let update {
                guard case .python(let reviewed, let interpreter) = update.source, reviewed == request,
                    let name = id.environment, try environment(name).1.python == interpreter,
                    !install || before == update.installed
                else { return .problem(.unverified) }
            }
            if let before, request.accepts(before) { return .installed(before) }
            guard install else { return .absent }
            guard network else { return .problem(.network) }
            try Task.checkCancellation()
            do {
                var arguments = request.installArguments
                if update != nil { arguments.insert("--no-deps", at: arguments.count - 1) }
                _ = try run(executable, arguments)
            } catch Problem.failed where id.kind == .cask {
                return .problem(.caskFailed)
            }
            try Task.checkCancellation()
            guard let after = try observed(id), request.accepts(after) else { return .problem(.unverified) }
            return .installed(after)
        } catch let problem as Problem {
            return .problem(problem)
        } catch is CancellationError {
            return .problem(.canceled)
        } catch {
            return .problem(install ? .failed : .unverified)
        }
    }

    private func observed(_ id: GuestPackageRequest.Identity) throws -> String? {
        var result = Snapshot()
        if let name = id.environment {
            try packages(in: name, snapshot: &result)
        } else {
            try homebrew(id.kind, snapshot: &result)
            guard !result.incomplete else { throw Problem.unverified }
        }
        guard !result.ambiguous.contains(id) else { throw Problem.unverified }
        return result.installed[id]
    }

    private struct FormulaInfo: Decodable {
        struct Formula: Decodable {
            struct Versions: Decodable { let stable: String? }
            struct Installation: Decodable { let version: String }
            let name: String
            let tap: String
            let versions: Versions
            let revision: Int
            let pinned: Bool
            let linkedKeg: String?
            let installed: [Installation]
        }
        let formulae: [Formula]
    }

    private func formula(_ brew: URL, name: String) throws -> FormulaInfo.Formula {
        let data = try run(brew, ["info", "--json=v2", "--formula", name])
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let info = try decoder.decode(FormulaInfo.self, from: data)
        guard info.formulae.count == 1, let formula = info.formulae.first,
            formula.name == name, formula.tap == "homebrew/core"
        else { throw Problem.formulaChanged }
        return formula
    }

    private func upgradeFormula(
        _ brew: URL, name: String, installed: String, target: String, install: Bool, network: Bool
    ) throws -> Result {
        guard network || !install else { return .problem(.network) }
        let current = try formula(brew, name: name)
        guard install else {
            return current.linkedKeg == target && current.installed.contains(where: { $0.version == target })
                ? .installed(target) : .problem(.unverified)
        }
        guard !current.pinned, current.revision == 0, current.versions.stable == target,
            current.installed.count == 1, current.installed.first?.version == installed,
            current.linkedKeg == installed
        else { return .problem(.formulaChanged) }
        try Task.checkCancellation()
        _ = try run(brew, ["upgrade", "--formula", name])
        try Task.checkCancellation()
        let result = try formula(brew, name: name)
        guard result.linkedKeg == target, result.installed.contains(where: { $0.version == target })
        else { return .problem(.unverified) }
        return .installed(target)
    }
}
