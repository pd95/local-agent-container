import Foundation
import Synchronization
import Testing

@testable import AgentVM

struct GuestPackageTests {
    @Test func normalizesPythonNamesAndRejectsArgumentsPathsAndUnboundedConstraints() {
        let package = GuestPackageRequest(ecosystem: .python, name: "Demo_Pkg", environment: "Docs", version: "1.2")
        #expect(package.isValid)
        #expect(package.identity.id == "python:docs:demo-pkg")
        #expect(package.installArguments.last == "demo-pkg==1.2")
        #expect(package.accepts("1.2.0"))
        #expect(!package.accepts("1.2.1"))
        #expect(package.identity.isVersion("1!2.0+local"))
        for value in ["-r", "a/b", "https://example.invalid", "x; open", "a[extra]", ".foo", "a@b"] {
            #expect(!GuestPackageRequest(ecosystem: .python, name: value, environment: "docs").isValid)
            #expect(!GuestPackageRequest(ecosystem: .homebrew, name: value).isValid)
        }
        for name in ["../env", ".hidden", "some/env", "", "my env"] {
            #expect(!GuestPackageRequest(ecosystem: .python, name: "demo", environment: name).isValid)
        }
        #expect(!GuestPackageRequest(ecosystem: .python, name: "demo", environment: "docs", version: ">1").isValid)
        let formula = GuestPackageRequest(ecosystem: .homebrew, name: "python@3.13")
        #expect(formula.isValid && formula.installArguments == ["install", "--formula", "python@3.13"])
        #expect(!GuestPackageRequest(ecosystem: .homebrew, name: "formula.rb").isValid)
    }

    @Test func distinguishesCasksFromSameNamedFormulaeAndVerifiesEachDestination() throws {
        let formula = GuestPackageRequest(ecosystem: .homebrew, name: "demo")
        let cask = GuestPackageRequest(ecosystem: .homebrew, name: "demo", kind: .cask)
        #expect(formula.identity.id == "homebrew:default:demo")
        #expect(cask.identity.id == "homebrew:cask:demo")
        #expect(cask.installArguments == ["install", "--cask", "demo"])
        #expect(!GuestPackageRequest(ecosystem: .homebrew, name: "../demo", kind: .cask).isValid)
        let installed = Mutex(false)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let tools = GuestPackageTools(root: root, python: nil, brew: URL(filePath: "/brew")) { _, arguments in
            if arguments == ["install", "--cask", "demo"] { installed.withLock { $0 = true } }
            if arguments == ["list", "--formula", "--versions"] { return Data("demo 1.0\n".utf8) }
            return installed.withLock { $0 } ? Data("demo 2.0,41\n".utf8) : Data()
        }
        #expect(tools.perform(cask, install: true, network: false) == .problem(.network))
        #expect(tools.perform(cask, install: true, network: true) == .installed("2.0,41"))
        let inventory = try tools.snapshot()
        #expect(inventory.installed[formula.identity] == "1.0")
        #expect(inventory.installed[cask.identity] == "2.0,41")
    }

    @Test func offlineHomebrewListingFailureWaitsForNetworkingWithoutInstalling() {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let commands = Mutex<[[String]]>([])
        let tools = GuestPackageTools(root: root, python: nil, brew: URL(filePath: "/brew")) { _, args in
            commands.withLock { $0.append(args) }
            throw GuestPackageTools.Problem.failed
        }
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "chatgpt", kind: .cask)
        #expect(tools.perform(request, install: true, network: false) == .problem(.network))
        #expect(commands.withLock { $0 } == [["list", "--cask", "--versions"]])
        #expect(tools.perform(request, install: true, network: true) == .problem(.failed))
        #expect(tools.perform(request, install: false, network: false) == .problem(.failed))
    }

    @Test func keepsTwoEnvironmentsSeparateAndChecksBeforeRetrying() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let versions = Mutex(["one": "1.0", "two": "2.0"])
        let installs = Mutex<[String]>([])
        for name in ["one", "two"] { try makeEnvironment(root.appending(path: name)) }
        let tools = GuestPackageTools(root: root, python: nil, brew: nil) { executable, arguments in
            let folder = executable.deletingLastPathComponent().deletingLastPathComponent()
            let name = folder.lastPathComponent
            if arguments.contains("-c") { return try probe(executable, folder: folder) }
            if arguments.contains("install") {
                installs.withLock { $0.append(name) }
                versions.withLock { $0[name] = "1.0" }
                return Data()
            }
            let version = versions.withLock { $0[name] }
            return try JSONSerialization.data(withJSONObject: [["name": "Demo_Pkg", "version": version ?? ""]])
        }
        let first = GuestPackageRequest(ecosystem: .python, name: "demo-pkg", environment: "one", version: "1.0")
        let second = GuestPackageRequest(ecosystem: .python, name: "demo-pkg", environment: "two", version: "1.0")
        let inventory = try tools.snapshot()
        #expect(inventory.installed[first.identity] == "1.0" && inventory.installed[second.identity] == "2.0")
        #expect(inventory.environments.map(\.python) == ["3.13.2", "3.13.2"])
        let report = GuestSoftwareInventory(observedAt: Date(), entries: [], packages: inventory)
        let encoded = try JSONEncoder().encode(report)
        let restored = try JSONDecoder().decode(GuestSoftwareInventory.self, from: encoded)
        #expect(restored.isValid && restored.packages == inventory)
        #expect(tools.perform(first, install: true, network: false) == .installed("1.0"))
        #expect(tools.perform(second, install: true, network: false) == .problem(.network))
        #expect(tools.perform(second, install: true, network: true) == .installed("1.0"))
        #expect(tools.perform(second, install: true, network: true) == .installed("1.0"))
        #expect(installs.withLock { $0 } == ["two"])
    }

    @Test func upgradesOnlyTheReviewedUnpinnedCoreFormula() throws {
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "demo")
        let update = GuestSoftwareUpdate(installed: "1.0", source: .formula(request, version: "2.0"))
        let brew = URL(filePath: GuestHomebrewPackage.executable)
        let upgrades = Mutex<[[String]]>([])
        let state = Mutex("1.0")
        let tools = GuestPackageTools(root: brew, python: nil, brew: brew) { _, arguments in
            if arguments.first == "upgrade" {
                upgrades.withLock { $0.append(arguments) }
                state.withLock { $0 = "2.0" }
                return Data()
            }
            #expect(arguments == ["info", "--json=v2", "--formula", "demo"])
            let linked = state.withLock { $0 }
            let installed = linked == "1.0" ? ["1.0"] : ["1.0", "2.0"]
            let formula: [String: Any] = [
                "name": "demo", "tap": "homebrew/core", "versions": ["stable": "2.0"], "revision": 0,
                "pinned": false, "linked_keg": linked, "installed": installed.map { ["version": $0] },
            ]
            return try JSONSerialization.data(withJSONObject: ["formulae": [formula]])
        }
        #expect(tools.perform(request, install: true, network: false, update: update) == .problem(.network))
        #expect(tools.perform(request, install: true, network: true, update: update) == .installed("2.0"))
        #expect(tools.perform(request, install: false, network: false, update: update) == .installed("2.0"))
        #expect(tools.perform(request, install: true, network: true, update: update) == .problem(.formulaChanged))
        #expect(upgrades.withLock { $0 } == [["upgrade", "--formula", "demo"]])
    }

    @Test func rejectsAChangedOrPinnedFormulaAndUnverifiedUpgrade() {
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "demo")
        let update = GuestSoftwareUpdate(installed: "1.0", source: .formula(request, version: "2.0"))
        let brew = URL(filePath: GuestHomebrewPackage.executable)
        for change in ["pinned", "version", "revision", "tap", "ambiguous", "missing", "failure", "canceled"] {
            let upgrades = Mutex(0)
            let tools = GuestPackageTools(root: brew, python: nil, brew: brew) { _, arguments in
                if arguments.first == "upgrade" {
                    upgrades.withLock { $0 += 1 }
                    if change == "failure" { throw GuestPackageTools.Problem.failed }
                    if change == "canceled" { throw CancellationError() }
                    return Data()
                }
                let versions = change == "ambiguous" ? ["1.0", "1.1"] : ["1.0"]
                let formula: [String: Any] = [
                    "name": "demo", "tap": change == "tap" ? "other/core" : "homebrew/core",
                    "versions": ["stable": change == "version" ? "2.1" : "2.0"],
                    "revision": change == "revision" ? 1 : 0, "pinned": change == "pinned",
                    "linked_keg": "1.0", "installed": versions.map { ["version": $0] },
                ]
                return try JSONSerialization.data(withJSONObject: ["formulae": [formula]])
            }
            let result = tools.perform(request, install: true, network: true, update: update)
            switch change {
            case "missing": #expect(result == .problem(.unverified))
            case "failure": #expect(result == .problem(.failed))
            case "canceled": #expect(result == .problem(.canceled))
            default:
                #expect(result == .problem(.formulaChanged))
                #expect(upgrades.withLock { $0 } == 0)
            }
        }
    }

    @Test func updatesOnlyTheReviewedPythonPackageAndInterpreter() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try makeEnvironment(root.appending(path: "one"))
        let version = Mutex("1.0")
        let installs = Mutex<[[String]]>([])
        let tools = GuestPackageTools(root: root, python: nil, brew: nil) { executable, arguments in
            let folder = executable.deletingLastPathComponent().deletingLastPathComponent()
            if arguments.contains("-c") { return try probe(executable, folder: folder) }
            if arguments.contains("install") {
                installs.withLock { $0.append(arguments) }
                version.withLock { $0 = "2.0" }
                return Data()
            }
            return try JSONSerialization.data(withJSONObject: [["name": "demo", "version": version.withLock { $0 }]])
        }
        let request = GuestPackageRequest(ecosystem: .python, name: "demo", environment: "one", version: "2.0")
        let update = GuestSoftwareUpdate(installed: "1.0", source: .python(request, interpreter: "3.13.2"))
        let stale = GuestSoftwareUpdate(installed: "1.0", source: .python(request, interpreter: "3.12"))
        #expect(tools.perform(request, install: true, network: true, update: stale) == .problem(.unverified))
        #expect(tools.perform(request, install: true, network: true, update: update) == .installed("2.0"))
        #expect(tools.perform(request, install: false, network: false, update: stale) == .problem(.unverified))
        #expect(tools.perform(request, install: false, network: false, update: update) == .installed("2.0"))
        #expect(tools.perform(request, install: true, network: true, update: update) == .problem(.unverified))
        #expect(installs.withLock { $0.count == 1 && $0[0].contains("--no-deps") && $0[0].last == "demo==2.0" })
    }

    @Test func distinguishesMissingBrewFromAnOfflineFormulaRequest() {
        let brew = URL(filePath: GuestHomebrewPackage.executable)
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "jq")
        let unavailable = GuestPackageTools(root: brew, python: nil, brew: nil) { _, _ in
            Issue.record("Missing Homebrew must never launch a command.")
            return Data()
        }
        #expect(unavailable.perform(request, install: true, network: false) == .problem(.homebrewMissing))
        let offline = GuestPackageTools(root: brew, python: nil, brew: brew) { _, arguments in
            #expect(arguments == ["list", "--formula", "--versions"])
            return Data()
        }
        #expect(offline.perform(request, install: true, network: false) == .problem(.network))
        let installed = GuestPackageTools(root: brew, python: nil, brew: brew) { _, arguments in
            #expect(arguments == ["list", "--formula", "--versions"])
            return Data("jq 1.8.1\n".utf8)
        }
        #expect(installed.perform(request, install: true, network: false) == .installed("1.8.1"))
    }

    @Test func updatesPackagesIndependentlyOfAnUnavailableAppScan() {
        let original = GuestSoftwareInventory(
            observedAt: .distantPast, entries: [.init(id: "demo", name: "Demo", version: "1")])
        let snapshot = GuestPackageTools.Snapshot(homebrew: true)
        let now = Date()
        let next = GuestSoftwareInventory.updated(entries: nil, packages: snapshot, previous: original, at: now)
        #expect(next.isValid && next.entries == original.entries && next.observedAt == original.observedAt)
        #expect(next.packages == snapshot && next.packageDate == now)
    }

    @Test func rejectsMissingSymlinkedAndMismatchedDestinationsWithoutGlobalFallback() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let env = root.appending(path: "project")
        let request = GuestPackageRequest(ecosystem: .python, name: "demo", environment: "project")
        let tools = GuestPackageTools(root: root, python: nil, brew: nil) { executable, _ in
            try probe(executable, folder: root)
        }
        #expect(tools.perform(request, install: true, network: true) == .problem(.environmentMissing))
        try makeEnvironment(env)
        #expect(tools.perform(request, install: true, network: true) == .problem(.environmentInvalid))
        let renamed = root.appending(path: "renamed")
        try FileManager.default.moveItem(at: env, to: renamed)
        try FileManager.default.createSymbolicLink(at: env, withDestinationURL: renamed)
        #expect(tools.perform(request, install: true, network: true) == .problem(.environmentInvalid))
        let create = GuestPackageRequest(
            ecosystem: .python, name: "demo", environment: "project", createEnvironment: true)
        #expect(tools.perform(create, install: true, network: true) == .problem(.environmentExists))
        let formula = GuestPackageRequest(ecosystem: .homebrew, name: "jq")
        #expect(tools.perform(formula, install: true, network: true) == .problem(.homebrewMissing))
    }

    @Test func usesOnlyFormulaOperationsAndReadsBackTheActualVersion() throws {
        let version = Mutex<String?>(nil)
        let command = Mutex<[[String]]>([])
        let brew = URL(filePath: GuestHomebrewPackage.executable)
        let tools = GuestPackageTools(root: brew, python: nil, brew: brew) { executable, arguments in
            #expect(executable == brew)
            command.withLock { $0.append(arguments) }
            if arguments.contains("--cask") { return Data() }
            if arguments.first == "install" { version.withLock { $0 = "1.8.1" } }
            let installed = version.withLock { $0 }.map { "jq \($0)\n" } ?? ""
            return Data(("openssl@3 3.5.4_1\nold 1.0 2.0\n" + installed).utf8)
        }
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "jq")
        #expect(tools.perform(request, install: true, network: true) == .installed("1.8.1"))
        let list = ["list", "--formula", "--versions"]
        #expect(command.withLock { $0 } == [list, ["install", "--formula", "jq"], list])
        let old = GuestPackageRequest(ecosystem: .homebrew, name: "old")
        #expect(tools.perform(old, install: true, network: true) == .problem(.unverified))
        let snapshot = try tools.snapshot()
        #expect(snapshot.ambiguous == [old.identity])
        #expect(snapshot.installed[GuestPackageRequest(ecosystem: .homebrew, name: "openssl@3").identity] == "3.5.4_1")
    }

    @Test func retriesOnlyTheEnvironmentCreatedByThisJob() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appending(path: "docs")
        let job = UUID()
        let request = GuestPackageRequest(
            ecosystem: .python, name: "demo", environment: "docs", createEnvironment: true)
        let tools = GuestPackageTools(root: root, python: URL(filePath: "/python"), brew: nil) { executable, args in
            if args.contains("venv") {
                try makeEnvironment(path)
            } else if args.contains("-c") {
                return try probe(executable, folder: path)
            } else if args.contains("install") {
                throw GuestPackageTools.Problem.failed
            }
            return Data("[]".utf8)
        }
        #expect(tools.perform(request, install: true, network: true, job: job) == .problem(.failed))
        #expect(tools.perform(request, install: true, network: true, retry: true) == .problem(.environmentExists))
        #expect(tools.perform(request, install: false, network: false, job: job) == .absent)
        try FileManager.default.moveItem(at: path, to: root.appending(path: "renamed"))
        let retry = tools.perform(request, install: true, network: true, job: job, retry: true)
        #expect(retry == .problem(.environmentMissing))
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }

    private func makeEnvironment(_ path: URL) throws {
        try FileManager.default.createDirectory(at: path.appending(path: "bin"), withIntermediateDirectories: true)
        try Data([1]).write(to: path.appending(path: "pyvenv.cfg"))
    }

    private func probe(_ executable: URL, folder: URL) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "executable": executable.path, "prefix": folder.path, "base": "/python",
            "pip": folder.appending(path: "lib/python3.13/site-packages/pip/__init__.py").path,
            "version": "3.13.2",
        ])
    }
}
