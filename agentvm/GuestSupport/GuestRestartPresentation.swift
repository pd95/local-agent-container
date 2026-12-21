import Foundation

struct GuestRestartPresentation {
    private struct Preference: Codable, Equatable {
        let planID: UUID
        let baseline: UUID
        var deferred = false
    }

    private static let key = "guestRestartPresentation"
    private static let refreshKey = "guestRefreshPresentation"
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
    }

    private var saved: Preference? {
        preference(for: Self.key)
    }

    private func preference(for key: String) -> Preference? {
        guard let data = preferences.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Preference.self, from: data)
    }

    func suppressWelcome(guestBoot: UUID?) -> Bool {
        guard let saved else { return false }
        return saved.deferred || saved.baseline != guestBoot
    }

    func update(_ plan: GuestSetupPlan) {
        guard let baseline = plan.restart?.baselineGuestBoot else { return }
        if plan.restart?.verified == true {
            let quiet = Preference(planID: plan.id, baseline: baseline, deferred: true)
            if saved != quiet { save(quiet) }
        } else if saved?.planID != plan.id || saved?.baseline != baseline {
            save(.init(planID: plan.id, baseline: baseline))
        }
    }

    func deferRestart(for plan: GuestSetupPlan, guestBoot: UUID?) {
        guard let baseline = plan.restart?.baselineGuestBoot, baseline == guestBoot else { return }
        save(.init(planID: plan.id, baseline: baseline, deferred: true))
    }

    func shouldOpenSetup(_ plan: GuestSetupPlan, guestBoot: UUID?, consoleUser: UInt32? = nil) -> Bool {
        if plan.refresh != nil {
            guard let guestBoot else { return true }
            let deferred = Preference(planID: plan.id, baseline: guestBoot, deferred: true)
            return preference(for: Self.refreshKey) != deferred
        }
        if !plan.setupStepsComplete || plan.unattendedUse == .pending { return true }
        guard let restart = plan.restart, !restart.verified else { return false }
        if let expected = restart.baselineConsoleUser, let consoleUser, expected != consoleUser { return true }
        guard let baseline = restart.baselineGuestBoot else { return false }
        guard baseline == guestBoot else { return false }
        return saved?.planID != plan.id || saved?.baseline != baseline || saved?.deferred != true
    }

    func deferRefresh(for plan: GuestSetupPlan, guestBoot: UUID?) {
        guard plan.refresh != nil, let guestBoot else { return }
        save(.init(planID: plan.id, baseline: guestBoot, deferred: true), key: Self.refreshKey)
    }

    private func save(_ preference: Preference, key: String = Self.key) {
        if let data = try? JSONEncoder().encode(preference) { preferences.set(data, forKey: key) }
    }
}
