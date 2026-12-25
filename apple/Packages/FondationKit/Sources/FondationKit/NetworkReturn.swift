import Network
import Observation

/// The network of this device is back after a cut. The link of the Mac app to its own service stays up during
/// such a cut, so `isConnected` says nothing about it: what waits for the Internet watches `count` (#18).
@MainActor @Observable
public final class NetworkReturn {
    public static let shared = NetworkReturn(watching: true)
    /// Grows by one at each return. The network found at the start is not a return.
    public private(set) var count = 0
    @ObservationIgnored private var available: Bool?
    @ObservationIgnored private var monitor: NWPathMonitor?

    init(watching: Bool) {
        guard watching else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in self?.path(ok) }
        }
        m.start(queue: DispatchQueue(label: "fondation.network-return"))
        monitor = m
    }

    func path(_ ok: Bool) {
        if ok, available == false { count += 1 }
        available = ok
    }
}
