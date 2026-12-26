import Foundation

struct VMInstallationQueueStore: Sendable {
    static let filename = "installation-queue.json"
    let library: VMLibrary
    let vm: UUID

    private var directory: URL { library.instance(vm) }
    private var file: URL { directory.appending(path: Self.filename) }

    func read() throws -> GuestInstallationQueue {
        do {
            let queue = try library.read(GuestInstallationQueue.self, from: file)
            guard queue.vm == vm else { throw AgentVMError("This installation queue belongs to another VM.") }
            return queue
        } catch CocoaError.fileReadNoSuchFile {
            return GuestInstallationQueue(vm: vm)
        }
    }

    func update<Result>(_ change: (inout GuestInstallationQueue) throws -> Result) throws -> Result {
        let catalog = VMInstallerLibrary(library: library)
        let storageLock = try VMFileLock(at: catalog.storageLock, wait: true)
        defer { storageLock.release() }
        let lock = try VMFileLock(at: directory.appending(path: "installation-queue.lock"), wait: true)
        defer { lock.release() }
        var queue = try read()
        let revision = queue.revision
        let result = try change(&queue)
        if queue.revision != revision {
            for job in queue.jobs where job.state == .waiting || job.state == .running {
                if let item = job.media, job.resumeXcode == nil { try catalog.checkSelection(item.id) }
            }
            try library.write(queue, to: file)
        }
        return result
    }
}
