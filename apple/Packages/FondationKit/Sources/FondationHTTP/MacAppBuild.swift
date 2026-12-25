import Foundation

/// Which build of the Mac app runs. Application Support, Caches and the login Keychain are shared by all the apps of the
/// user, so each build of the Mac app keeps its own things there: the installed app has the plain names, every other
/// build adds its bundle id.
public enum MacAppBuild {
    public static let installed = "com.ultra.fondation.mac"

    /// What this build adds to a shared name: nil for the installed app, and on iPhone and iPad, where each app is on
    /// its own already.
    public static func mark(_ bundleId: String?) -> String? {
        #if os(macOS)
        bundleId == installed ? nil : bundleId ?? "fondation"
        #else
        nil
        #endif
    }
}
