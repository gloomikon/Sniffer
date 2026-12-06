import Foundation
import Observation

/// Window-to-window state: which rule the Rules window shows, whether onboarding was finished or skipped.
@Observable
final class AppRouter {
    /// The rule selected in the Rules window. Set it before opening the window to jump to a rule.
    var selectedRuleID: String?
    /// The rule whose editor has unsaved changes (shown with a dot in the sidebar).
    var editedRuleID: String?
    /// Folders that "Turn Off All Rules" switched off, so they can be turned back on.
    var foldersTurnedOff: [String] = []

    private static let onboardingSeenKey = "onboardingSeen"

    /// Set by "Install & Start" or "Not Now" in the Welcome window. Until then the window opens at launch;
    /// afterwards a missing helper (after a rebuild) shows only the main window's banner.
    var onboardingSeen: Bool = UserDefaults.standard.bool(forKey: AppRouter.onboardingSeenKey) {
        didSet { UserDefaults.standard.set(onboardingSeen, forKey: Self.onboardingSeenKey) }
    }

    /// The "helper missing" banner was closed for this session.
    var helperBannerDismissed = false
}

/// Domains pinned to the top of the sidebar, kept in UserDefaults.
@Observable
final class PinStore {
    private(set) var hosts: [String]
    private static let key = "pinnedDomains"

    init() {
        hosts = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
    }

    func isPinned(_ host: String) -> Bool {
        hosts.contains { $0.caseInsensitiveCompare(host) == .orderedSame }
    }

    func pin(_ host: String) {
        let host = host.lowercased().trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !isPinned(host) else { return }
        hosts.append(host)
        save()
    }

    func unpin(_ host: String) {
        hosts.removeAll { $0.caseInsensitiveCompare(host) == .orderedSame }
        save()
    }

    func toggle(_ host: String) {
        isPinned(host) ? unpin(host) : pin(host)
    }

    private func save() {
        UserDefaults.standard.set(hosts, forKey: Self.key)
    }
}
