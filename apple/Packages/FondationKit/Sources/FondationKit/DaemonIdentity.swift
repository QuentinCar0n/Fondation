import Foundation

/// Which daemon a base URL points at, for caches and for "is this another environment".
///
/// The Mac's own daemon can come back on another port after a crash or a relaunch
/// (`DaemonSupervisor`): same daemon, same data. Keyed by the full URL, the app took that for a new
/// environment, dropped the open conversation and read a shell cache that did not exist for the new
/// port, so a short reconnect turned every screen into skeletons (issue #8). On the Mac, the
/// loopback host is its own daemon whatever the port. On iPhone and iPad the port is kept: there
/// each Fondation Connect machine has its own loopback port (`AccountRelayTunnel.preferredPort`).
/// Every other URL stays exact.
public enum DaemonIdentity {
    public static func key(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString.lowercased()
        }
        #if os(macOS)
        if let host = c.host?.lowercased(), ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) {
            c.host = "127.0.0.1"
            c.port = nil
        }
        #endif
        // Lowercased and otherwise as written, so the cache keys of remote daemons stay what they were.
        return (c.string ?? url.absoluteString).lowercased()
    }

    /// `key` as a part of a file name in the caches folder. On the Mac every app of the user shares that folder, and
    /// the port does not tell two daemons apart: each build of the app keeps its own cache. The installed app has the
    /// plain name, every other build adds its bundle id. A new cache named after a daemon must use this, and be added
    /// to the list of `DaemonIdentityTests`.
    static func cacheKey(_ url: URL, bundleId: String? = Bundle.main.bundleIdentifier) -> String {
        let name = String(key(url).map { $0.isLetter || $0.isNumber ? $0 : "_" })
        #if os(macOS)
        return bundleId == "com.ultra.fondation.mac" ? name : name + "_" + (bundleId ?? "fondation")
        #else
        return name
        #endif
    }

    public static func same(_ a: URL, _ b: URL) -> Bool { key(a) == key(b) }

    /// `stored` is a base URL written in a cache entry.
    public static func same(_ stored: String, _ b: URL) -> Bool {
        URL(string: stored).map { same($0, b) } ?? false
    }
}
