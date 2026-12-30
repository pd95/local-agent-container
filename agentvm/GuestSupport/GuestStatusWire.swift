import Darwin
import Foundation

enum GuestStatusWire {
    struct Contact: Equatable, Sendable {
        let details: GuestDetails?
        var setupAction: GuestSetupPlan.Action?
        var restartEvidence: GuestSetupPlan.RestartEvidence?
        var refreshAction: GuestRefreshPlan.Action?
        var supportsUnattendedUse: Bool?
        var guestSystem: VMGuestSystem?
        var guestBuild: GuestBuild.Report?
        var clockOffset: TimeInterval?
        var checkedSystem = false
        var xcodeMCP: GuestXcodeMCP?
        var exec: GuestExecWire.Capability?
        var checkedExec = false
        var shutdownSession: GuestShutdown.Session?
        var shutdownResult: GuestShutdown.Result?
        var administrator: GuestAdministratorVerification.Account?
        var sessionSettings: GuestSessionSettings?
        var computerName: GuestComputerName.Reading?
        var workspace: GuestWorkspace.Report?
        var checkedWorkspace = false
    }

    // Keep release and build at the top level for older Manager versions.
    private struct SystemResponse: Codable {
        let release: String
        let guestUTC: TimeInterval?
        let build: String?
        let xcodeMCP: GuestXcodeMCP?
        let shutdownSession: GuestShutdown.Session?
        let shutdownResult: GuestShutdown.Result?
        let administrator: GuestAdministratorVerification.Account?
        let guestBuild: GuestBuild.Report?
        let sessionSettings: GuestSessionSettings?
        let computerName: GuestComputerName.Reading?

        init(
            release: String, build: String?, xcodeMCP: GuestXcodeMCP?,
            shutdownSession: GuestShutdown.Session?, shutdownResult: GuestShutdown.Result?,
            administrator: GuestAdministratorVerification.Account?, guestBuild: GuestBuild.Report?,
            sessionSettings: GuestSessionSettings?, computerName: GuestComputerName.Reading?
        ) {
            self.release = release
            guestUTC = Date().timeIntervalSince1970
            self.build = build
            self.xcodeMCP = xcodeMCP
            self.shutdownSession = shutdownSession
            self.shutdownResult = shutdownResult
            self.administrator = administrator
            self.guestBuild = guestBuild
            self.sessionSettings = sessionSettings
            self.computerName = computerName
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            release = try values.decode(String.self, forKey: .release)
            guestUTC = try? values.decode(TimeInterval.self, forKey: .guestUTC)
            build = try values.decodeIfPresent(String.self, forKey: .build)
            xcodeMCP = try? values.decode(GuestXcodeMCP.self, forKey: .xcodeMCP)
            shutdownSession = try? values.decode(GuestShutdown.Session.self, forKey: .shutdownSession)
            shutdownResult = try? values.decode(GuestShutdown.Result.self, forKey: .shutdownResult)
            administrator = try? values.decode(GuestAdministratorVerification.Account.self, forKey: .administrator)
            guestBuild = try? values.decode(GuestBuild.Report.self, forKey: .guestBuild)
            sessionSettings = try? values.decode(GuestSessionSettings.self, forKey: .sessionSettings)
            computerName = try? values.decode(GuestComputerName.Reading.self, forKey: .computerName)
        }
    }

    // Keep the legacy action fields at the top level for older Manager versions.
    private struct SetupResponse: Codable {
        let planID: UUID
        let bootID: UUID
        let kind: GuestSetupPlan.Action.Kind?
        let restartEvidence: GuestSetupPlan.RestartEvidence?
        let refreshAction: GuestRefreshPlan.Action?
        let supportsUnattendedUse: Bool?
    }

    private struct NameReply: Codable {
        let target: GuestComputerName
        let administrator: GuestAdministratorVerification.Status?
    }

    struct HostContact: Sendable {
        var workspace: GuestWorkspace.Request?
        var update: GuestUpdate.Request?
        var computerName: GuestComputerName?
        var setupPlan: GuestSetupPlan?
        var codexMigration: GuestCodexMigration.Request?
        var shutdown: GuestShutdown.Request?
        var checkedAdministrator = false
        var administrator: GuestAdministratorVerification.Status?
    }

    static let port: UInt32 = 51793
    static let leaseDuration: TimeInterval = 5

    static func clockOffset(
        guest: TimeInterval?, start: TimeInterval, end: TimeInterval, elapsed: TimeInterval
    ) -> TimeInterval? {
        guard let guest, (0...253_402_300_799).contains(guest),
            (0...1).contains(elapsed), (0...1).contains(end - start),
            abs(end - start - elapsed) <= 0.25
        else { return nil }
        return guest - (start + end) / 2
    }
    private static let detailsMaximumBytes = 1024
    private static let setupMaximumBytes = 4096

    private enum Message: UInt8 {
        case challenge = 1
        case reply
        case acknowledgement
        case detailsRequest
        case detailsResponse
        // Guests using the previous media name can still complete the normal heartbeat.
        case setupRequest = 10
        case setupResponse
        case refreshRequest = 17
        case codexMigrationRequest  // Legacy scoped transfer. Whole-home consent uses a separate opcode.
        case codexFullHomeRequest
        case recoverableCodexRequest
        case systemRequest
        case systemResponse
        case execRequest
        case execResponse
        case shutdownRequest
        case administratorStatus
        case updateRequest
        case computerNameRequest
        case workspaceRequest
        case workspaceResponse
    }

    static func withSocketIO(_ operation: @escaping @Sendable () -> Bool) async -> Bool {
        await GuestSocketIO.perform(operation)
    }

    static func probeHost(
        workspace: GuestWorkspace.Report? = nil,
        details: @escaping () -> GuestDetails,
        setupAction: GuestSetupPlan.Action? = nil, restartEvidence: GuestSetupPlan.RestartEvidence? = nil,
        refreshAction: GuestRefreshPlan.Action? = nil, execSession: GuestExecWire.Session? = nil,
        xcodeMCP: GuestXcodeMCP? = nil, shutdownSession: GuestShutdown.Session? = nil,
        shutdownResult: GuestShutdown.Result? = nil, administrator: GuestAdministratorVerification.Account? = nil,
        sessionSettings: GuestSessionSettings? = nil, computerName: GuestComputerName.Reading? = nil,
        guestBuild: () -> GuestBuild.Report? = { nil }
    ) -> HostContact? {
        let descriptor = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let deadline = ContinuousClock.now + .seconds(1)
        guard GuestSocketIO.prepare(descriptor), GuestSocketIO.connectToHost(descriptor, port: port, deadline: deadline)
        else { return nil }
        return respondToHost(
            on: descriptor, deadline: deadline, details: details, workspace: workspace,
            setupAction: setupAction, restartEvidence: restartEvidence,
            refreshAction: refreshAction, execSession: execSession, xcodeMCP: xcodeMCP,
            shutdownSession: shutdownSession, shutdownResult: shutdownResult, administrator: administrator,
            sessionSettings: sessionSettings, computerName: computerName, guestBuild: guestBuild)
    }

    static func checkGuest(
        on descriptor: Int32, requestDetails: Bool = false, setupPlan: GuestSetupPlan? = nil,
        codexMigration: GuestCodexMigration.Request? = nil,
        requestSystem: Bool = false, requestExec: Bool = false, shutdown: GuestShutdown.Request? = nil,
        administrator: GuestAdministratorVerification.Status? = nil, update: GuestUpdate.Request? = nil,
        computerName: GuestComputerName? = nil, workspace: GuestWorkspace.Request? = nil, nonce: UUID = UUID()
    ) -> Contact? {
        let deadline = ContinuousClock.now + .seconds(1)
        var uuid = nonce.uuid
        let bytes = withUnsafeBytes(of: &uuid) { Array($0) }
        guard GuestSocketIO.prepare(descriptor),
            GuestSocketIO.write(message(.challenge, bytes), on: descriptor, deadline: deadline),
            GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == message(.reply, bytes),
            GuestSocketIO.write(message(.acknowledgement, bytes), on: descriptor, deadline: deadline)
        else { return nil }
        var contact = Contact(details: requestDetails ? readDetails(on: descriptor, nonce: bytes) : nil)
        if requestDetails { return contact }
        if let shutdown {
            _ = sendSetup(shutdown, kind: .shutdownRequest, on: descriptor, nonce: bytes, deadline: deadline)
            return contact
        }
        if requestSystem {
            contact.checkedSystem = true
            let deadline = ContinuousClock.now + .seconds(1)
            let start = Date().timeIntervalSince1970
            let uptime = ProcessInfo.processInfo.systemUptime
            if GuestSocketIO.write(message(.systemRequest, bytes), on: descriptor, deadline: deadline),
                GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == message(.systemResponse, bytes),
                let response = readSetup(SystemResponse.self, on: descriptor, deadline: deadline)
            {
                let system = VMGuestSystem(release: response.release, build: response.build)
                if system.version != nil {
                    contact.guestSystem = system
                    contact.clockOffset = clockOffset(
                        guest: response.guestUTC, start: start, end: Date().timeIntervalSince1970,
                        elapsed: ProcessInfo.processInfo.systemUptime - uptime)
                    if let mcp = response.xcodeMCP, mcp.isValid { contact.xcodeMCP = mcp }
                    if let session = response.shutdownSession, session.user != 0 {
                        contact.shutdownSession = session
                        if let report = response.guestBuild, report.isValid, report.session == session {
                            contact.guestBuild = report
                            if response.sessionSettings?.isValid == true {
                                contact.sessionSettings = response.sessionSettings
                            }
                            if response.computerName?.isValid == true {
                                contact.computerName = response.computerName
                            }
                        }
                        if response.shutdownResult?.request.session == session {
                            contact.shutdownResult = response.shutdownResult
                        }
                    }
                    if let update, let report = contact.guestBuild, update.matches(report) {
                        _ = sendSetup(update, kind: .updateRequest, on: descriptor, nonce: bytes, deadline: deadline)
                    }
                    if let account = response.administrator, account.isValid { contact.administrator = account }
                    let status = administrator?.account == contact.administrator ? administrator : nil
                    if update == nil,
                        let computerName, computerName.isValid, let reading = contact.computerName,
                        reading.needsRequest(computerName)
                    {
                        _ = sendSetup(
                            NameReply(target: computerName, administrator: status),
                            kind: .computerNameRequest, on: descriptor, nonce: bytes, deadline: deadline)
                    } else if update == nil, let status {
                        _ = sendSetup(
                            status, kind: .administratorStatus, on: descriptor, nonce: bytes, deadline: deadline)
                    }
                }
            }
            return contact
        }
        if let workspace {
            contact.checkedWorkspace = true
            let deadline = ContinuousClock.now + .seconds(1)
            let limit = GuestWorkspace.maximumBytes
            if GuestSocketIO.write(message(.workspaceRequest, bytes), on: descriptor, deadline: deadline),
                GuestSocketIO.writeMessage(workspace, on: descriptor, deadline: deadline, limit: limit),
                GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == message(.workspaceResponse, bytes),
                let report = GuestSocketIO.readMessage(
                    GuestWorkspace.Report.self, on: descriptor, deadline: deadline, limit: limit),
                report.matches(workspace)
            {
                contact.workspace = report
            }
            return contact
        }
        if requestExec {
            contact.checkedExec = true
            let deadline = ContinuousClock.now + .seconds(1)
            if GuestSocketIO.write(message(.execRequest, bytes), on: descriptor, deadline: deadline),
                GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == message(.execResponse, bytes)
            {
                contact.exec = readSetup(GuestExecWire.Capability.self, on: descriptor, deadline: deadline)
            }
        } else if let codexMigration, codexMigration.format == GuestCodexMigration.currentFormat {
            _ = sendSetup(
                codexMigration, kind: codexMigration.canRecover ? .recoverableCodexRequest : .codexFullHomeRequest,
                on: descriptor, nonce: bytes,
                deadline: ContinuousClock.now + .seconds(1))
        } else if let setupPlan, let bootID = setupPlan.bootID {
            let deadline = ContinuousClock.now + .seconds(1)
            let kind: Message = setupPlan.refresh == nil ? .setupRequest : .refreshRequest
            if sendSetup(setupPlan, kind: kind, on: descriptor, nonce: bytes, deadline: deadline),
                GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == message(.setupResponse, bytes),
                let response = readSetup(SetupResponse.self, on: descriptor, deadline: deadline),
                response.planID == setupPlan.id, response.bootID == bootID
            {
                contact.supportsUnattendedUse = response.supportsUnattendedUse ?? false
                if setupPlan.restart?.verified == false || setupPlan.refresh != nil {
                    contact.restartEvidence = response.restartEvidence
                }
                if setupPlan.refresh != nil {
                    contact.refreshAction = response.refreshAction
                } else {
                    contact.setupAction = response.kind.map { .init(planID: response.planID, bootID: bootID, kind: $0) }
                }
            }
        }
        return contact
    }

    static func respond(
        on descriptor: Int32, deadline: ContinuousClock.Instant, details: (() -> GuestDetails)? = nil
    ) -> Bool {
        guard let nonce = handshake(on: descriptor, deadline: deadline) else { return false }
        if let details {
            let deadline = ContinuousClock.now + .seconds(1)
            if GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == message(.detailsRequest, nonce) {
                sendDetails(on: descriptor, nonce: nonce, collect: details)
            }
        }
        return true
    }

    static func respondToHost(
        on descriptor: Int32, deadline: ContinuousClock.Instant, details: () -> GuestDetails,
        workspace: GuestWorkspace.Report? = nil,
        setupAction: GuestSetupPlan.Action? = nil,
        restartEvidence: GuestSetupPlan.RestartEvidence? = nil, refreshAction: GuestRefreshPlan.Action? = nil,
        execSession: GuestExecWire.Session? = nil, xcodeMCP: GuestXcodeMCP? = nil,
        shutdownSession: GuestShutdown.Session? = nil, shutdownResult: GuestShutdown.Result? = nil,
        administrator: GuestAdministratorVerification.Account? = nil,
        sessionSettings: GuestSessionSettings? = nil, computerName: GuestComputerName.Reading? = nil,
        guestBuild: () -> GuestBuild.Report? = { nil }
    ) -> HostContact? {
        guard let nonce = handshake(on: descriptor, deadline: deadline) else { return nil }
        let responseDeadline = ContinuousClock.now + .seconds(1)
        let next = GuestSocketIO.read(count: 20, on: descriptor, deadline: responseDeadline)
        let setupRequests: [Message] = [.setupRequest, .refreshRequest]
        if next == message(.detailsRequest, nonce) {
            sendDetails(on: descriptor, nonce: nonce, collect: details)
        } else if next == message(.workspaceRequest, nonce), let shutdownSession,
            let request = GuestSocketIO.readMessage(
                GuestWorkspace.Request.self, on: descriptor, deadline: responseDeadline,
                limit: GuestWorkspace.maximumBytes),
            request.session == shutdownSession, request.valid
        {
            if let workspace, workspace.matches(request),
                GuestSocketIO.write(message(.workspaceResponse, nonce), on: descriptor, deadline: responseDeadline)
            {
                _ = GuestSocketIO.writeMessage(
                    workspace, on: descriptor, deadline: responseDeadline, limit: GuestWorkspace.maximumBytes)
            }
            return HostContact(workspace: request)
        } else if next == message(.execRequest, nonce) {
            _ = sendSetup(
                GuestExecWire.Capability(session: execSession), kind: .execResponse, on: descriptor, nonce: nonce,
                deadline: responseDeadline)
        } else if next == message(.shutdownRequest, nonce), let shutdownSession,
            let request = readSetup(GuestShutdown.Request.self, on: descriptor, deadline: responseDeadline),
            request.session == shutdownSession, request.session.user != 0
        {
            return HostContact(shutdown: request)
        } else if next == message(.systemRequest, nonce), let system = restartEvidence?.guestSystem,
            system.version != nil
        {
            let sample = xcodeMCP.flatMap { $0.session == execSession && $0.isValid ? $0 : nil }
            let response = SystemResponse(
                release: system.release, build: system.build, xcodeMCP: sample,
                shutdownSession: shutdownSession, shutdownResult: shutdownResult, administrator: administrator,
                guestBuild: guestBuild(), sessionSettings: sessionSettings, computerName: computerName)
            _ = sendSetup(response, kind: .systemResponse, on: descriptor, nonce: nonce, deadline: responseDeadline)
            if administrator != nil || response.guestBuild?.supportsUpdate == true || computerName != nil {
                var contact = HostContact(checkedAdministrator: administrator != nil)
                let reply = GuestSocketIO.read(count: 20, on: descriptor, deadline: responseDeadline)
                if reply == message(.updateRequest, nonce), let report = response.guestBuild,
                    let request = readSetup(GuestUpdate.Request.self, on: descriptor, deadline: responseDeadline),
                    request.matches(report)
                {
                    contact.update = request
                } else if reply == message(.administratorStatus, nonce), let administrator,
                    let status = readSetup(
                        GuestAdministratorVerification.Status.self, on: descriptor, deadline: responseDeadline),
                    status.account == administrator
                {
                    contact.administrator = status
                } else if reply == message(.computerNameRequest, nonce), computerName != nil,
                    let report = response.guestBuild, report.isValid, report.session == shutdownSession,
                    let names = readSetup(NameReply.self, on: descriptor, deadline: responseDeadline),
                    names.target.isValid
                {
                    contact.computerName = names.target
                    if names.administrator?.account == administrator {
                        contact.administrator = names.administrator
                    }
                }
                return contact
            }
        } else if next == message(.codexFullHomeRequest, nonce) || next == message(.recoverableCodexRequest, nonce),
            let request = readSetup(GuestCodexMigration.Request.self, on: descriptor, deadline: responseDeadline),
            request.format == GuestCodexMigration.currentFormat,
            request.recoveryVersion == nil || request.canRecover,
            request.canRecover == (next == message(.recoverableCodexRequest, nonce))
        {
            return HostContact(codexMigration: request)
        } else if setupRequests.contains(where: { next == message($0, nonce) }),
            let setup = readSetup(GuestSetupPlan.self, on: descriptor, deadline: responseDeadline),
            (next == message(.refreshRequest, nonce)) == (setup.refresh != nil)
        {
            let action: GuestSetupPlan.Action? = setupAction.flatMap { action in
                guard action.planID == setup.id, action.bootID == setup.bootID else { return nil }
                if action.kind == .keepCurrentUnattendedSettings,
                    setup.unattendedUse != .pending, setup.unattendedUse != .configured
                {
                    return nil
                }
                return action
            }
            let sharesBootEvidence = setup.restart?.verified == false || setup.refresh != nil
            var scopedEvidence = restartEvidence
            if setup.unattendedUse == nil || setup.refresh != nil {
                scopedEvidence?.unattendedSettingsReady = nil
            }
            let refresh: GuestRefreshPlan.Action? = refreshAction.flatMap { action in
                guard setup.refresh != nil, action.planID == setup.id, action.bootID == setup.bootID,
                    action.guest == scopedEvidence
                else { return nil }
                return action
            }
            let response = setup.bootID.map {
                SetupResponse(
                    planID: setup.id, bootID: $0, kind: setup.refresh == nil ? action?.kind : nil,
                    restartEvidence: sharesBootEvidence ? scopedEvidence : nil, refreshAction: refresh,
                    supportsUnattendedUse: true)
            }
            _ = sendSetup(response, kind: .setupResponse, on: descriptor, nonce: nonce, deadline: responseDeadline)
            return HostContact(setupPlan: setup)
        }
        return HostContact()
    }

    private static func readSetup<Value: Decodable>(
        _ type: Value.Type, on descriptor: Int32, deadline: ContinuousClock.Instant
    ) -> Value? {
        guard let length = GuestSocketIO.read(count: 2, on: descriptor, deadline: deadline) else { return nil }
        let size = Int(length[0]) << 8 | Int(length[1])
        guard (1...setupMaximumBytes).contains(size),
            let body = GuestSocketIO.read(count: size, on: descriptor, deadline: deadline)
        else { return nil }
        return try? JSONDecoder().decode(type, from: Data(body))
    }

    private static func sendSetup(
        _ value: some Encodable, kind: Message, on descriptor: Int32, nonce: [UInt8],
        deadline: ContinuousClock.Instant
    ) -> Bool {
        guard let body = try? JSONEncoder().encode(value), body.count <= setupMaximumBytes else { return false }
        let length = [UInt8(body.count >> 8), UInt8(truncatingIfNeeded: body.count)]
        return GuestSocketIO.write(message(kind, nonce) + length + Array(body), on: descriptor, deadline: deadline)
    }

    private static func handshake(on descriptor: Int32, deadline: ContinuousClock.Instant) -> [UInt8]? {
        guard GuestSocketIO.prepare(descriptor),
            let challenge = GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline)
        else { return nil }
        let nonce = Array(challenge.dropFirst(4))
        guard challenge == message(.challenge, nonce),
            GuestSocketIO.write(message(.reply, nonce), on: descriptor, deadline: deadline),
            GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == message(.acknowledgement, nonce)
        else { return nil }
        return nonce
    }

    private static func readDetails(on descriptor: Int32, nonce: [UInt8]) -> GuestDetails? {
        let deadline = ContinuousClock.now + .seconds(1)
        guard GuestSocketIO.write(message(.detailsRequest, nonce), on: descriptor, deadline: deadline),
            let header = GuestSocketIO.read(count: 22, on: descriptor, deadline: deadline),
            Array(header.prefix(20)) == message(.detailsResponse, nonce)
        else { return nil }
        let length = Int(header[20]) << 8 | Int(header[21])
        guard (1...detailsMaximumBytes).contains(length),
            let body = GuestSocketIO.read(count: length, on: descriptor, deadline: deadline),
            let report = try? JSONDecoder().decode(GuestDetails.self, from: Data(body)), report.isValid
        else { return nil }
        return report
    }

    private static func sendDetails(on descriptor: Int32, nonce: [UInt8], collect: () -> GuestDetails) {
        let deadline = ContinuousClock.now + .seconds(1)
        let report = collect()
        guard report.isValid, let body = try? JSONEncoder().encode(report), body.count <= detailsMaximumBytes else {
            return
        }
        let length = [UInt8(body.count >> 8), UInt8(truncatingIfNeeded: body.count)]
        let response = message(.detailsResponse, nonce) + length + Array(body)
        _ = GuestSocketIO.write(response, on: descriptor, deadline: deadline)
    }

    private static func message(_ kind: Message, _ nonce: [UInt8]) -> [UInt8] {
        [0x41, 0x56, 1, kind.rawValue] + nonce
    }

}
