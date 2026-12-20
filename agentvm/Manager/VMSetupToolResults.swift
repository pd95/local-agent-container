import SwiftUI

struct VMSetupToolResults: View {
    let plan: GuestSetupPlan
    let isExpanded: Binding<Bool>

    var body: some View {
        let results = GuestDeveloperTool.installationOrder.compactMap { tool -> (GuestDeveloperTool, String)? in
            guard let step = plan[.init(tool)], step.status == .complete, let version = step.version else { return nil }
            return (tool, step.build.map { "\(version) (\($0))" } ?? version)
        }
        if !results.isEmpty {
            VMStatusSection(
                title: "Developer Tools Setup", status: "Installed during setup", marker: .complete,
                isExpanded: isExpanded
            ) {
                ForEach(results, id: \.0) { tool, version in
                    SetupStatusRow(
                        marker: .complete, title: tool.title, value: version, spokenValue: "Done, \(version)")
                }
            }
        }
    }
}
