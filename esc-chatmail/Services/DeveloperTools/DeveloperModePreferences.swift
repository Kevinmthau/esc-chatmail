import Foundation

/// Developer Mode: when on, each message's context menu gains a Developer Tools submenu
/// (`MessageDeveloperToolsMenu`); when off, the menu is exactly as before.
///
/// iOS has no in-app settings screen, so the switch lives in `Resources/Settings.bundle`
/// (Settings → MushMail → Developer Mode), which writes the app's own defaults domain; the key
/// must match the bundle's `Root.plist` (`SettingsAppPreferencesTests`). Views read it with
/// `@AppStorage(DeveloperModePreferences.enabledKey)`, which follows a change made in the
/// Settings app when the app returns. It persists like any default, and a sign-out leaves it,
/// since it is the device's preference, not the account's. Off unless turned on (an absent
/// key reads `false`, the switch's `DefaultValue`).
enum DeveloperModePreferences {
    static let enabledKey = "settingsApp.developerMode"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }
}
