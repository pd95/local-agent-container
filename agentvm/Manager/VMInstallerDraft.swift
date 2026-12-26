import Foundation

struct VMInstallerDraft {
    var selectedTools: Set<GuestDeveloperTool>
    var installers: [GuestDeveloperTool: URL]
    var localTools: Set<GuestDeveloperTool>
    var includesAdditionalFiles: Bool
    var additionalFiles: [URL]
    var xcodeAgreement: VMSetupPlan.Source?

    init(_ selection: VMInstallerSelection? = nil) {
        installers = selection?.tools ?? [:]
        xcodeAgreement = selection?.xcodeAgreement
        selectedTools = selection?.selectedTools ?? []
        localTools = Set(installers.keys)
        additionalFiles = selection?.additionalFiles ?? []
        includesAdditionalFiles = !additionalFiles.isEmpty
    }

    var isComplete: Bool {
        selectedTools.allSatisfy { !usesLocalInstaller($0) || installers[$0] != nil }
            && (!selectedTools.contains(.xcode) || xcodeAgreement != nil)
    }

    func usesLocalInstaller(_ tool: GuestDeveloperTool) -> Bool {
        !tool.supportsOnlineInstallation || localTools.contains(tool)
    }

    var selection: VMInstallerSelection {
        let tools = installers.filter { selectedTools.contains($0.key) && usesLocalInstaller($0.key) }
        let onlineTools = selectedTools.filter { !usesLocalInstaller($0) }
        return .init(
            tools: tools, additionalFiles: includesAdditionalFiles ? additionalFiles : [],
            onlineTools: onlineTools.isEmpty ? nil : onlineTools,
            xcodeAgreement: tools[.xcode] == nil ? nil : xcodeAgreement)
    }
}
