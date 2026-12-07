import Foundation

/// Interface language of the app. English is the default.
public enum AppLanguage: String, CaseIterable, Sendable, Identifiable {
    case en
    case ru

    public var id: String { rawValue }

    /// Always written in its own language, so it can be recognised whatever the current language is.
    public var displayName: String {
        switch self {
        case .en: return "English"
        case .ru: return "Русский"
        }
    }

    /// Locale for dates and numbers in this language.
    public var locale: Locale { Locale(identifier: rawValue) }

    /// UserDefaults key holding the raw value of the chosen language.
    public static let defaultsKey = "appLanguage"

    /// The language chosen by the user; English when nothing (or something unknown) is stored.
    public static var current: AppLanguage {
        from(UserDefaults.standard.string(forKey: defaultsKey))
    }

    /// Has the user picked a language yet (first-launch chooser)?
    public static var hasBeenChosen: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) != nil
    }

    /// Parses a stored raw value; anything missing or unknown becomes English.
    public static func from(_ raw: String?) -> AppLanguage {
        raw.flatMap(AppLanguage.init(rawValue:)) ?? .en
    }

    /// Stores the choice and points the system-provided parts of the UI (menus, app name in the
    /// menu bar) at the same language; those change after the next launch.
    public static func choose(_ language: AppLanguage) {
        let d = UserDefaults.standard
        d.set(language.rawValue, forKey: defaultsKey)
        d.set([language.rawValue], forKey: "AppleLanguages")
    }
}

/// The app's name as shown to the user.
public enum AppInfo {
    public static var name: String { loc("Cheapukvitsa", "Чипуквица") }
}

/// Picks the string for the current interface language.
public func loc(_ en: String, _ ru: String) -> String {
    loc(en, ru, AppLanguage.current)
}

/// Picks the string for an explicit language (for pure functions that tests pin to a language).
public func loc(_ en: String, _ ru: String, _ language: AppLanguage) -> String {
    switch language {
    case .en: return en
    case .ru: return ru
    }
}
