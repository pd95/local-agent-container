import Darwin
import Foundation

enum GuestPackageProcess {
    static var tools: GuestPackageTools {
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        let root = home.appending(path: "Library/Application Support/AgentVM/Environments", directoryHint: .isDirectory)
        let python = [
            "/opt/homebrew/bin/python3", "/Library/Developer/CommandLineTools/usr/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
        ].first { files.isExecutableFile(atPath: $0) }
        let brew = GuestHomebrewPackage.executable
        return GuestPackageTools(
            root: root, python: python.map { URL(filePath: $0) },
            brew: files.isExecutableFile(atPath: brew) ? URL(filePath: brew) : nil, run: run)
    }

    private static func run(_ executable: URL, _ arguments: [String]) throws -> Data {
        try Task.checkCancellation()
        let work = FileManager.default.temporaryDirectory.appending(path: "avm-package-\(UUID())")
        try FileManager.default.createDirectory(
            at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let output = work.appending(path: "output")
        let descriptor = open(output.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw GuestPackageTools.Problem.failed }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        let child = try spawn(executable, arguments: arguments, output: descriptor)
        let deadline = ContinuousClock.now + .seconds(600)
        var status: Int32 = 0
        while true {
            let result = waitpid(child, &status, WNOHANG)
            if result == child { break }
            if result == -1, errno != EINTR { throw GuestPackageTools.Problem.unverified }
            if Task.isCancelled || .now >= deadline {
                kill(-child, SIGTERM)
                Thread.sleep(forTimeInterval: 0.25)
                kill(-child, SIGKILL)
                while waitpid(child, &status, 0) < 0, errno == EINTR {}
                throw Task.isCancelled ? GuestPackageTools.Problem.canceled : .unverified
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard status == 0 else { throw GuestPackageTools.Problem.failed }
        try file.seek(toOffset: 0)
        let limit = 256 * 1024
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw GuestPackageTools.Problem.unverified }
        return data
    }

    private static func spawn(_ executable: URL, arguments: [String], output: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        let failure = GuestPackageTools.Problem.failed
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw failure }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = Int16(truncatingIfNeeded: POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
            posix_spawnattr_setpgroup(&attributes, 0) == 0,
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
            posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
        else { throw failure }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let environment =
            [
                "HOME=\(home)", "PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C",
                "PIP_CONFIG_FILE=/dev/null", "PIP_REQUIRE_VIRTUALENV=1", "HOMEBREW_NO_AUTO_UPDATE=1",
                "HOMEBREW_NO_INSTALL_CLEANUP=1", "HOMEBREW_NO_ANALYTICS=1",
            ] + GuestHomebrewPackage.toolchainEnvironment
        var child: pid_t = 0
        let status = try GuestExecProcess.withArguments(environment) { variables in
            try GuestExecProcess.withArguments([executable.path] + arguments) { argv in
                posix_spawn(&child, executable.path, &actions, &attributes, argv, variables)
            }
        }
        guard status == 0 else { throw failure }
        return child
    }
}
