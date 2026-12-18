import SwiftUI

/// Settings rows whose behavior is not built yet (UI audit 2026-12-17, item 7). A row that changed
/// nothing told the user a setting applied when it did not, so it stays out of the page until a
/// consumer exists. The stored value is kept: the `@AppStorage` property and the key stay, and
/// showing the row again is removing the modifier. `SettingsKeyReaderTests` (FondationKit tests)
/// lists the same keys with the reason each one waits.
struct UnwiredSetting: ViewModifier {
    func body(content: Content) -> some View { EmptyView() }
}

extension View {
    /// Hides a settings row, section or control whose preference no part of the app reads yet.
    /// `reason` says what is missing (a daemon setting, a renderer feature...); it is not shown.
    func unwiredSetting(_ reason: String) -> some View { modifier(UnwiredSetting()) }
}
