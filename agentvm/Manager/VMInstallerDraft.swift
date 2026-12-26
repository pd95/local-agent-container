import Foundation

struct VMInstallerDraft {
    var includesAdditionalFiles: Bool
    var additionalFiles: [URL]

    init(_ selection: VMInstallerSelection? = nil) {
        additionalFiles = selection?.additionalFiles ?? []
        includesAdditionalFiles = !additionalFiles.isEmpty
    }

    var selection: VMInstallerSelection {
        .init(tools: [:], additionalFiles: includesAdditionalFiles ? additionalFiles : [])
    }
}
