import SwiftUI
import WebKit

// The web views of the browser tab, and the WebKit stores of the Mac's browser profiles.

/// [browser] Web view with Safari's full user agent. WKWebView's default agent has no
/// "Version/x Safari/605.1.15" part, so sites such as Google treat it as an unknown browser and
/// send a fixed-width legacy page (horizontal scrollbar, cut-off content, small bitmaps).
@MainActor
enum BrowserWebViews {
    static let safariSuffix: String = {
        #if os(macOS)
        let v = Bundle(path: "/Applications/Safari.app").flatMap { $0.infoDictionary?["CFBundleShortVersionString"] as? String }
        #else
        let v = UIDevice.current.systemVersion
        #endif
        let major = (v ?? "26.0").split(separator: ".").prefix(2).joined(separator: ".")
        #if os(macOS)
        return "Version/\(major) Safari/605.1.15"
        #else
        return "Version/\(major) Mobile/15E148 Safari/604.1"
        #endif
    }()

    /// `store`: the store of the tab's profile, nil for the app's own.
    static func make(_ store: WKWebsiteDataStore? = nil) -> WKWebView {
        let config = WKWebViewConfiguration()
        if let store { config.websiteDataStore = store }
        config.applicationNameForUserAgent = safariSuffix
        return WKWebView(frame: .zero, configuration: config)
    }

    /// The store a new browser tab opens in: on the Mac, the one of the default profile.
    static func tabStore() async -> WKWebsiteDataStore {
        #if os(macOS)
        await BrowserProfiles.shared.ready()
        return WebKitProfileStores.shared.store(BrowserProfiles.shared.defaultProfile)
        #else
        return .default()
        #endif
    }
}

#if os(macOS)
/// One WebKit store per profile, named by the id of the profile.
@MainActor
public final class WebKitProfileStores: BrowserProfileStores {
    static let shared = WebKitProfileStores()
    /// Held while the app runs, so WebKit finishes what it writes.
    private var open: [UUID: WKWebsiteDataStore] = [:]

    func store(_ profile: BrowserProfile) -> WKWebsiteDataStore {
        if profile.usesFirstStore { return .default() }
        if let store = open[profile.id] { return store }
        let store = WKWebsiteDataStore(forIdentifier: profile.id)
        open[profile.id] = store
        return store
    }

    public func jar(_ profile: BrowserProfile) -> any BrowserCookieJar { store(profile).httpCookieStore }

    public func clear(_ profile: BrowserProfile) async {
        await store(profile).removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    public func remove(_ id: UUID) async throws {
        open[id] = nil
        guard await WKWebsiteDataStore.allDataStoreIdentifiers.contains(id) else { return }
        try await WKWebsiteDataStore.remove(forIdentifier: id)
    }
}

extension BrowserProfiles {
    public static let shared = BrowserProfiles(defaults: .standard, earlierFiles: earlierFolder(), stores: WebKitProfileStores.shared)

    /// Where an earlier version of the app kept the data of its profiles. A test build shares the data
    /// folder of the app, so it has none, or the folder that `FONDATION_BROWSER_PROFILES` names.
    nonisolated static func earlierFolder(bundleId: String? = Bundle.main.bundleIdentifier,
                                          environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard bundleId == "com.ultra.fondation.mac" else {
            return environment["FONDATION_BROWSER_PROFILES"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FondationUltra/BrowserProfiles", isDirectory: true)
    }
}
#endif
