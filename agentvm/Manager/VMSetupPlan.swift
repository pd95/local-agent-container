import Darwin
import Foundation

struct VMSetupPlan: Codable, Equatable, Sendable {
    let id: UUID
    let installers: VMInstallerSelection?
    let sources: [URL: Source]
    var reviewsUnattendedUse: Bool?
    var softwareJobs: Set<UUID>?

    init(id: UUID, installers: VMInstallerSelection?, reviewsUnattendedUse: Bool? = nil) throws {
        self.id = id
        self.installers = installers
        self.reviewsUnattendedUse = reviewsUnattendedUse
        var sources: [URL: Source] = [:]
        if let installers {
            for url in Array(installers.tools.values) + installers.additionalFiles {
                sources[url] = try Source(url)
            }
        }
        self.sources = sources
    }

    init(id: UUID, installers: VMInstallerSelection, sources: [URL: Source]) {
        self.id = id
        self.installers = installers
        self.sources = sources.filter {
            installers.tools.values.contains($0.key) || installers.additionalFiles.contains($0.key)
        }
    }

    func verifySources(for selection: VMInstallerSelection) throws {
        for url in Array(selection.tools.values) + selection.additionalFiles {
            guard let saved = sources[url], (try? Source(url)) == saved else {
                throw AgentVMError("“\(url.lastPathComponent)” is missing or changed at its saved location.")
            }
        }
    }

    struct Source: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ url: URL) throws {
            let info = try VMInstallerFolderCopy.sourceStatus(url)
            device = info.st_dev
            inode = info.st_ino
            mode = info.st_mode
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }
}
