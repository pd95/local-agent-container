import Darwin
import Foundation

enum GuestInstallerWire {
    static let port: UInt32 = 51811
    static let responseLimit = 60_000
    static let directory = GuestSharedFiles.setup.appending(path: "installers", directoryHint: .isDirectory)

    enum Operation: Codable, Sendable {
        case catalog
        case homebrewSearch(query: String, refresh: Bool)
        case codexReleases(version: String?)
        case downloadCodex(id: String, latest: Bool, after: UUID?, revision: UUID, reapprove: UUID? = nil)
        case poll
        case queue
        case edit(GuestInstallationQueue.Edit, revision: UUID)
        case checked(job: UUID, attempt: UUID, check: UUID, result: GuestInstallationQueue.Observation)
        case packageResult(job: UUID, attempt: UUID, check: UUID?, result: GuestPackageTools.Result)
        case onlineResult(job: UUID, attempt: UUID, result: GuestDeveloperToolsReport.Result)
        case inventory(
            [GuestSoftwareInventory.Entry]?, packages: GuestPackageTools.Snapshot? = nil,
            check: GuestSoftwareInventory.Check? = nil)
        case inventoryFailed
        case prepare(request: UUID, item: String)
        case release(request: UUID)
        case finish(
            request: UUID, version: String?, manual: Bool = false, verified: Bool = false,
            needsFirstLaunch: Bool = false, build: String? = nil, xcodeBuild: GuestXcodeBuild? = nil,
            setupProblem: String? = nil)
        case attention(request: UUID, preparingXcode: Bool? = nil)
        case checkNativeInstall(request: UUID, manifest: String)
        case continuing(request: UUID)
        case xcodeInstalled(request: UUID, build: GuestXcodeBuild, step: GuestXcodeSetup.Step? = nil)
    }

    struct Request: Codable, Sendable {
        let session: GuestShutdown.Session
        let operation: Operation
    }

    struct Media: Codable, Sendable {
        let item: GuestInstallerItem
        let digest: String
        let fileName: String
        var xcodeAgreement: String?
        var resumeXcode: GuestXcodeBuild?
        var update: GuestSoftwareUpdate?

        var bytes: Int64 { item.bytes }

        func matches(_ job: GuestDeveloperToolsJob) -> Bool {
            if let resumeXcode {
                return item.kind == .xcode && job.resumeXcode == resumeXcode && job.isValid
            }
            guard let tool = item.kind.tool, job.media.count == 1, let media = job.media.first else { return false }
            return media.tool == tool && media.fileName == fileName && media.bytes == bytes && media.digest == digest
                && job.xcodeAgreement == xcodeAgreement && (xcodeAgreement == nil || xcodeAgreement == digest)
                && job.usesSavedAdministrator != true && !job.needsNetwork && job.hasAdditionalFiles != true
        }
        var isValid: Bool {
            item.isValid && GuestDeveloperToolsJob.isDigest(digest) && !fileName.contains("/")
                && !fileName.hasPrefix(".") && !fileName.isEmpty
                && (xcodeAgreement == nil || (item.kind == .xcode && xcodeAgreement == digest))
                && (resumeXcode == nil
                    || (item.kind == .xcode && resumeXcode?.isValid == true && xcodeAgreement == nil))
        }
    }

    struct PackageWork: Codable, Sendable {
        let job: UUID
        let attempt: UUID
        let check: UUID?
        let request: GuestPackageRequest
        let network: Bool
        let retry: Bool
        var update: GuestSoftwareUpdate?
    }

    enum Reply: Codable, Sendable {
        case catalog([GuestInstallerItem])
        case homebrewSearch(GuestHomebrewSearch, connected: Bool)
        case codexReleases([GuestCodexOffer])
        case install(request: UUID, item: GuestInstallerItem)
        case queue(GuestInstallationQueue)
        case check(job: UUID, attempt: UUID, check: UUID, target: GuestInstallationQueue.Target)
        case checkXcode(job: UUID, attempt: UUID, check: UUID, launchForSetup: Bool, expected: GuestXcodeBuild? = nil)
        case package(PackageWork)
        case online(job: UUID, attempt: UUID, tool: GuestDeveloperTool)
        case refreshInventory
        case checkInventory(UUID)
        case checkSystemUpdates(UUID)
        case ready(Media)
        case accepted
        case failed(String)
    }

    struct Progress: Codable, Equatable, Sendable {
        enum MediaFailure: String, Codable, Error, Sendable {
            case unavailable, changed, copyFailed

            var message: String {
                switch self {
                case .unavailable: "The installer is missing or unreadable."
                case .changed: "The library has a different file with this name."
                case .copyFailed: "Couldn’t prepare or verify the installer copy."
                }
            }
        }

        enum Phase: String, Codable, Sendable {
            case waiting, preparing, installing, attention, verifying, complete, manual, failed
        }

        let request: UUID
        let item: String
        var phase: Phase
        var version: String?
        var build: String?
        var needsFirstLaunch: Bool?
        var xcodeBuild: GuestXcodeBuild?
        var setupProblem: String?
        var mediaFailure: MediaFailure?
        var approvalTool: GuestDeveloperTool?
        var preparingXcode: Bool?
        var xcodeStep: GuestXcodeSetup.Step?

        var busy: Bool { phase != .complete && phase != .failed && phase != .manual }

        var title: String {
            switch phase {
            case .waiting: return "Waiting for Guest…"
            case .preparing: return "Preparing installer…"
            case .installing: return "Installing in Guest…"
            case .attention:
                if preparingXcode == true { return "Preparing the Xcode archive in Guest…" }
                if let approvalTool { return "Approve \(approvalTool.title) in Guest." }
                return "Open Console to continue in Guest."
            case .verifying:
                if approvalTool == .xcode { return xcodeStep?.title ?? "Installing and verifying Xcode…" }
                return "Verifying installation…"
            case .complete:
                if needsFirstLaunch == true { return "Open Xcode to finish setup." }
                return version.map { "Installed \($0)" } ?? "Installed"
            case .manual: return "Finish in Guest. Installation unverified."
            case .failed:
                return mediaFailure?.message ?? setupProblem ?? "Installation unconfirmed. Check Guest before retrying."
            }
        }
    }

    private static func exchange(_ request: Request, timeout: Duration) -> Reply? {
        let socketFD = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return nil }
        defer { close(socketFD) }
        let deadline = ContinuousClock.now + timeout
        guard GuestSocketIO.prepare(socketFD),
            GuestSocketIO.connectToHost(socketFD, port: port, deadline: deadline),
            GuestSocketIO.writeMessage(request, on: socketFD, deadline: deadline, limit: responseLimit)
        else { return nil }
        return GuestSocketIO.readMessage(Reply.self, on: socketFD, deadline: deadline, limit: responseLimit)
    }

    // This checks whether the request is still current. Only macOS authorizes the privileged operation.
    static func nativeInstallIsCurrent(_ id: UUID, manifest: String, session: GuestShutdown.Session) -> Bool {
        let request = Request(session: session, operation: .checkNativeInstall(request: id, manifest: manifest))
        if case .accepted = exchange(request, timeout: .seconds(3)) { return true }
        return false
    }

    static func send(_ operation: Operation, session: GuestShutdown.Session) async throws -> Reply {
        let request = Request(session: session, operation: operation)
        let response = await GuestSocketIO.perform { exchange(request, timeout: .seconds(90)) }
        guard let response else { throw GuestDeveloperToolsError("The Mac installer library is unavailable.") }
        if case .failed(let message) = response { throw GuestDeveloperToolsError(message) }
        return response
    }
}
