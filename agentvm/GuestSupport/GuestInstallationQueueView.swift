import SwiftUI

struct XcodeAgreementNotice: View {
    var body: some View {
        Text(
            """
            By installing Xcode, you agree to the [Xcode and Apple SDKs Agreement](https://www.apple.com/legal/sla/docs/xcode.pdf). \
            AgentVM will accept it in this VM and complete required first-launch setup.
            """
        )
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension GuestInstallationQueue {
    struct Display {
        var active: [Job] = []
        var attention: [Job] = []
        var waiting: [Job] = []
        var history: [Job] = []

        var jobs: [Job] { active + attention + waiting + history }
        var title: String {
            let counts = [
                (active.count, "active"),
                (attention.count, attention.count == 1 ? "needs attention" : "need attention"),
                (waiting.count, "waiting"), (history.count, "past"),
            ]
            let summary = counts.compactMap { count, label in count > 0 ? "\(count) \(label)" : nil }
            return (["Installation Queue"] + summary).joined(separator: " · ")
        }
    }

    var display: Display {
        var result = Display()
        for job in visibleJobs {
            switch job.state {
            case .running where job.progress?.phase == .attention && job.progress?.preparingXcode != true:
                result.attention.append(job)
            case .running, .checking, .downloading:
                result.active.append(job)
            case .waiting:
                result.waiting.append(job)
            case .verified where job.needsFirstLaunch != true && job.superseded != true,
                .manual where job.manualConfirmed == true,
                .canceled where job.update == nil || job.updateStarted == false:
                result.history.append(job)
            default:
                result.attention.append(job)
            }
        }
        return result
    }
}

struct GuestInstallationQueueView: View {
    let queue: GuestInstallationQueue
    var stopped = false
    var openSoftwareUpdate: (() -> Void)?
    var replace: ((GuestInstallationQueue.Job) -> Void)?
    let edit: (GuestInstallationQueue.Edit) -> Void
    @State private var retryUnverified: GuestInstallationQueue.Job?
    @State private var expanded = false

    var body: some View {
        let display = queue.display
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                if queue.paused {
                    Text(queue.running == nil ? "Paused" : "Pausing after the current job")
                        .foregroundStyle(.secondary)
                }
                if queue.visibleJobs.isEmpty { Text("No installations queued.").foregroundStyle(.secondary) }
                ForEach(display.jobs) { job in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(job.target.title)
                        if let update = job.update {
                            Text(update.summary).foregroundStyle(.secondary)
                            if job.state == .canceled && job.updateStarted != false {
                                Text("Canceled · Check for changes in Guest before reviewing again.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if queue.setupJobs?.contains(job.id) == true {
                            Text("Required for setup").foregroundStyle(.secondary)
                        }
                        Text(status(job)).foregroundStyle(.secondary)
                        if let item = job.media, item.kind == .homebrew {
                            Text("Package: \(item.name)").foregroundStyle(.secondary)
                            if job.state == .waiting {
                                Text(GuestInstallerItem.homebrewNotice).foregroundStyle(.secondary)
                            }
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack { controls(job) }.fixedSize()
                            VStack(alignment: .leading) { controls(job) }
                        }
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { queueControls }.fixedSize()
                    VStack(alignment: .leading) { queueControls }
                }
            }
            .padding(.top, 6)
        } label: {
            Text(display.title).fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: queue.vm, initial: true) {
            expanded = queue.hasUnfinishedWork
        }
        .onChange(of: queue.hasUnfinishedWork) { _, pending in
            if pending { expanded = true }
        }
        .onChange(of: queue.jobs.map(\.id)) { previous, current in
            if current.contains(where: { !previous.contains($0) }) { expanded = true }
        }
        .alert(
            "Retry an unverified installation?",
            isPresented: Binding(get: { retryUnverified != nil }, set: { if !$0 { retryUnverified = nil } })
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Retry Anyway") {
                if let job = retryUnverified { edit(.retryUnverified(job.id)) }
            }
        } message: {
            Text("Check Guest first. The previous attempt may already have installed this software.")
        }
    }

    @ViewBuilder private var queueControls: some View {
        Button(queue.paused ? "Resume" : "Pause") { edit(.pause(!queue.paused)) }
        Button(stopped ? "Check First Launch on Next Startup" : "Check First Launch") { edit(.checkXcode) }
            .help("Check the installed Xcode in Guest without an installer.")
            .disabled(xcodeCheckPending)
        if queue.firstLaunchJob != nil {
            Button(stopped ? "Open Xcode on Next Startup" : "Open Xcode for Setup") {
                edit(.openXcodeForSetup)
            }
            .help("Finish setup in Guest, then check first launch.")
            .disabled(xcodeCheckPending)
        }
        Button("Clear Completed") { edit(.clearCompleted) }
            .disabled(!queue.jobs.contains { $0.state == .verified || $0.state == .canceled })
    }

    private var xcodeCheckPending: Bool {
        queue.waiting.contains(where: \.firstLaunchCheck) || queue.running?.target.tool == .xcode
    }

    private func status(_ job: GuestInstallationQueue.Job) -> String {
        if job.state == .waiting, let blocker = queue.blocker(for: job) {
            if blocker.dismissed == true { return "Requires \(blocker.target.title) · Dismissed" }
            return "Requires \(blocker.target.title) · \(blocker.title)"
        }
        return job.title
    }

    @ViewBuilder private func controls(_ job: GuestInstallationQueue.Job) -> some View {
        switch job.state {
        case .canceled where job.update != nil:
            if job.session != nil, job.update?.instructions != nil {
                Button("Check Again") { edit(.check(job.id)) }.disabled(stopped || queue.running != nil)
            } else if job.canRecheckUpdate {
                Button("Check Installation") { edit(.check(job.id)) }.disabled(stopped || queue.running != nil)
            } else {
                Button("Retry") { edit(.retry(job.id)) }.disabled(stopped || queue.running != nil)
            }
        case .awaitingApproval:
            if let openSoftwareUpdate, let source = job.update?.source {
                switch source {
                case .macOS, .tool(.commandLineTools, _):
                    Button("Open Software Update…", action: openSoftwareUpdate)
                default: EmptyView()
                }
            }
            Button("Check Again") { edit(.check(job.id)) }.disabled(stopped)
            Button("Cancel") { edit(.cancel(job.id)) }
        case .waiting:
            Button("Move Earlier", systemImage: "arrow.up") { edit(.move(job.id, earlier: true)) }
                .disabled(queue.waiting.first?.id == job.id)
            Button("Move Later", systemImage: "arrow.down") { edit(.move(job.id, earlier: false)) }
                .disabled(queue.waiting.last?.id == job.id)
            if queue.setupJobs?.contains(job.id) != true {
                Button("Cancel") { edit(.cancel(job.id)) }
            }
        case .downloading:
            if queue.setupJobs?.contains(job.id) != true { Button("Cancel Download") { edit(.cancel(job.id)) } }
        case .running where job.package != nil:
            Button("Cancel") { edit(.cancel(job.id)) }
                .disabled(job.cancelRequested == true || stopped)
        case .interrupted:
            Button(job.xcodeAgreement == nil ? "Check Installation" : "Check First Launch") { edit(.check(job.id)) }
                .disabled(queue.running != nil || stopped)
            if job.checkInconclusive == true, job.xcodeAgreement == nil {
                Button("Retry…") { retryUnverified = job }
            }
            if job.checkInconclusive == true, job.media != nil, job.offer == nil {
                replacementAction(job)
            }
            if queue.setupJobs?.contains(job.id) != true, job.update == nil {
                Button("Dismiss") { edit(.discard(job.id)) }
            }
            if job.update != nil { Button("Cancel") { edit(.cancel(job.id)) } }
        case .failed:
            if job.canRecheckUpdate {
                Button("Check Installation") { edit(.check(job.id)) }.disabled(stopped || queue.running != nil)
            }
            if let installed = job.expectedXcode, job.superseded != true, job.xcodeAgreement != nil {
                Button("Check First Launch") { edit(.check(job.id)) }
                    .disabled(queue.running != nil || stopped)
                Button(stopped ? "Finish Setup on Next Startup" : "Finish Setup") { edit(.finishXcode(job.id)) }
                    .help("Verify Xcode \(installed.version) (\(installed.build)) and finish setup in Guest.")
            } else if job.progress?.mediaFailure != nil, job.offer == nil, job.update == nil, replace != nil {
                replacementAction(job)
            } else if job.needsDownloadApproval != true && job.expectedXcode == nil {
                Button("Retry") { edit(.retry(job.id)) }
            }
            if queue.setupJobs?.contains(job.id) != true, job.update == nil {
                Button("Dismiss") { edit(.discard(job.id)) }
            }
            if job.update != nil { Button("Cancel") { edit(.cancel(job.id)) } }
        case .manual:
            if job.manualConfirmed != true {
                Button("Mark Done") { edit(.confirmManual(job.id)) }
            }
            if queue.setupJobs?.contains(job.id) != true { Button("Dismiss") { edit(.discard(job.id)) } }
        case .verified:
            if job.needsFirstLaunch == true || job.superseded == true, queue.setupJobs?.contains(job.id) != true {
                Button("Dismiss") { edit(.discard(job.id)) }
            }
        default: EmptyView()
        }
    }
    @ViewBuilder private func replacementAction(_ job: GuestInstallationQueue.Job) -> some View {
        if let replace, let item = job.media, queue.canReplace(job, with: item) {
            Button("Choose Replacement…") { replace(job) }
        } else {
            Text("Choose an installer in Install Software and select this job to retry.")
                .foregroundStyle(.secondary)
        }
    }
}

struct GuestInstallationPrerequisitePicker: View {
    let queue: GuestInstallationQueue
    @Binding var selected: UUID?

    var body: some View {
        if !queue.jobs.isEmpty {
            Picker("Requires", selection: $selected) {
                Text("None").tag(nil as UUID?)
                ForEach(queue.jobs.filter { $0.state != .canceled }) { job in
                    Text(job.target.title).tag(Optional(job.id))
                }
            }
        }
    }
}
