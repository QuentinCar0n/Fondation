import Foundation
import SystemConfiguration

/// Readable interface names ("Wi-Fi", "Ethernet", "Thunderbolt Bridge") by BSD name ("en0"), from
/// SystemConfiguration. The table is cached and read again only when a BSD name it lacks shows up.
public final class InterfaceNames: @unchecked Sendable {
    public static let shared = InterfaceNames(load: InterfaceNames.loadLive)

    private let load: () -> [String: String]
    private let lock = NSLock()
    private var table: [String: String]?
    private var misses: Set<String> = []

    public init(load: @escaping () -> [String: String]) { self.load = load }

    /// The readable name of `bsd`, or nil when the system has none (utun, bridge members, and so on).
    public func label(for bsd: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if table == nil { table = load() }
        if let name = table?[bsd] { return name }
        // A new adapter (a dock, a phone tether) gets one reload; a name still unknown after it stays unknown.
        guard !misses.contains(bsd) else { return nil }
        misses.insert(bsd)
        table = load()
        return table?[bsd]
    }

    static func loadLive() -> [String: String] {
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var out: [String: String] = [:]
        for i in all {
            guard let bsd = SCNetworkInterfaceGetBSDName(i) as String?,
                  let name = SCNetworkInterfaceGetLocalizedDisplayName(i) as String? else { continue }
            out[bsd] = name
        }
        return out
    }
}
