import Foundation

/// Settings ▸ General ▸ Appearance (6.2 (10)): the app's look. Dark stays the
/// default, so nobody who updates sees anything change until they pick.
/// This Mac only (`SheepTermSync.localOnlySettings`): a screen preference,
/// and the other platforms do not know the key yet.
nonisolated enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case dark, light, system

    static let key = "appAppearance"
    var id: String { rawValue }

    /// What is stored; anything unknown (a newer build's value) reads as Dark.
    static func stored(_ raw: String?) -> AppAppearance {
        raw.flatMap(AppAppearance.init(rawValue:)) ?? .dark
    }

    /// Light or dark on screen now: System asks the system.
    func isDark(systemIsDark: Bool) -> Bool {
        switch self {
        case .dark: return true
        case .light: return false
        case .system: return systemIsDark
        }
    }
}

/// What a double-click on the empty top bar does (6.2 (10), a user report:
/// it did nothing). The system's own choice — System Settings ▸ Desktop &
/// Dock ▸ "Double-click a window's title bar to" — read from the global
/// domain: `AppleActionOnDoubleClick` ("Maximize", "Fill", "Minimize",
/// "None"), or the older `AppleMiniaturizeOnDoubleClick` boolean when that
/// key was never written. No key at all = Zoom, the system's default.
nonisolated enum TitleBarDoubleClick: Equatable, Sendable {
    case zoom, minimize, none

    static func action(actionOnDoubleClick: String?, miniaturizeOnDoubleClick: Bool?) -> TitleBarDoubleClick {
        switch actionOnDoubleClick?.lowercased() {
        case "maximize", "fill", "zoom": return .zoom
        case "minimize": return .minimize
        case "none": return .none
        default: return miniaturizeOnDoubleClick == true ? .minimize : .zoom
        }
    }

    /// The real setting, from the global domain.
    static func current(_ global: [String: Any]? = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain))
        -> TitleBarDoubleClick {
        action(actionOnDoubleClick: global?["AppleActionOnDoubleClick"] as? String,
               miniaturizeOnDoubleClick: global?["AppleMiniaturizeOnDoubleClick"] as? Bool)
    }
}

/// The account button while signed out (6.2 (10), a user report: "Sign In"
/// read as if something were wrong for someone who only uses this Mac).
/// The card offers Use Locally; chosen, the button says Local and still opens
/// the card, so signing in later is one click away. This Mac only.
nonisolated enum SyncLocalChoice {
    static let key = "syncUseLocally"

    enum Label: Equatable { case signIn, local, account }

    /// What the bottom-left button shows.
    static func label(signedIn: Bool, useLocally: Bool) -> Label {
        if signedIn { return .account }
        return useLocally ? .local : .signIn
    }
}
