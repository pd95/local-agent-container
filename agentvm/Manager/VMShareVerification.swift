import Darwin
import Foundation

struct VMShareVerification {
    static let limit = 16 * 1024 * 1024

    static func read(_ folder: VMSharedFolder, relative: String) throws -> Data {
        let parts = relative.components(separatedBy: "/")
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
            relative.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw AgentVMError("Use a file path relative to the selected project.") }
        let root = try folder.resolve()
        let flags = O_NOFOLLOW | O_RDONLY | O_CLOEXEC | O_NONBLOCK
        var descriptor = open(root.path, flags | O_DIRECTORY)
        guard descriptor >= 0 else { throw AgentVMError("Could not open the selected Mac project.") }
        defer { close(descriptor) }
        for part in parts.dropLast() {
            let child = openat(descriptor, part, flags | O_DIRECTORY)
            guard child >= 0 else { throw AgentVMError("Choose a saved Mac file without symbolic links.") }
            close(descriptor)
            descriptor = child
        }
        let file = openat(descriptor, parts[parts.count - 1], flags)
        guard file >= 0 else { throw AgentVMError("Could not open the saved Mac file. Check the path and links.") }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= Int64(limit)
        else { throw AgentVMError("Choose a regular saved file of at most 16 MiB.") }
        var data = Data()
        while data.count <= limit {
            let bytes = try GuestExecWire.readChunk(from: file)
            if bytes.isEmpty { return data }
            data.append(contentsOf: bytes)
        }
        throw AgentVMError("The Mac file grew while checking. Save and try again.")
    }

    static func matches(expected: Data, saved: Data, guest: Data?) throws -> Bool {
        guard saved == expected else { throw AgentVMError("The Mac file changed during the check. Save it and retry.") }
        return guest == expected
    }

    static func check(_ runtime: VMRuntime, share: String, relative: String) async throws -> Int {
        guard let boot = runtime.status(), boot.guestCommandReadiness == .ready,
            let folder = boot.activeShares?.first(where: { $0.name == share }),
            let session = boot.shutdownSession
        else { throw AgentVMError("Select a running VM with Guest Commands enabled and an attached share.") }
        let status = VMShareStatus(folder: folder, saved: false, boot: boot)
        guard let guest = status.path else { throw AgentVMError(status.status) }
        let expected = try read(folder, relative: relative)
        let deadline = ContinuousClock.now + .seconds(8)
        var attempts = 0
        var found = false
        func currentBoot() throws -> VMBoot {
            guard let current = runtime.status(), current.id == boot.id, current.shutdownSession == session,
                current.guestCommandReadiness == .ready, current.activeShares?.contains(folder) == true,
                current.mountName(for: folder) == boot.mountName(for: folder),
                VMShareStatus(folder: folder, saved: false, boot: current).path == guest
            else { throw AgentVMError("The selected VM or project changed. Check vm share list before retrying.") }
            return current
        }
        while .now < deadline {
            try Task.checkCancellation()
            attempts += 1
            let actual = try await VMGuestCommandClient.readSharedFile(
                guest + "/" + relative, in: runtime, boot: currentBoot(), deadline: deadline)
            found = actual != nil
            let saved = try read(folder, relative: relative)
            if try matches(expected: expected, saved: saved, guest: actual) {
                _ = try currentBoot()
                return attempts
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        let problem = found ? "Guest bytes still differ" : "Guest could not read the file"
        throw AgentVMError("\(problem) after \(attempts) checks. Check both paths and retry before building.")
    }
}
