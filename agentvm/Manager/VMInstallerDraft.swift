import Foundation

struct VMInstallerDraft {
    var selectedTools: Set<GuestDeveloperTool>
    var installers: [GuestDeveloperTool: URL]
    var includesAdditionalFiles: Bool
    var additionalFiles: [URL]

    init(_ selection: VMInstallerSelection? = nil) {
        installers = selection?.tools ?? [:]
        selectedTools = Set(installers.keys)
        additionalFiles = selection?.additionalFiles ?? []
        includesAdditionalFiles = !additionalFiles.isEmpty
    }

    var isComplete: Bool { selectedTools.allSatisfy { installers[$0] != nil } }

    var selection: VMInstallerSelection {
        let tools = installers.filter { selectedTools.contains($0.key) }
        return .init(tools: tools, additionalFiles: includesAdditionalFiles ? additionalFiles : [])
    }
}
