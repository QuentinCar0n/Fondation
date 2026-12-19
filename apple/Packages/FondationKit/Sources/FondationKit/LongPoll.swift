import Foundation

/// Watches a small daemon list (browser tabs, device approval requests, browser interventions)
/// with long polling instead of a request every few seconds.
///
/// The first `next()` answers at once. Each later one sends the list's `ETag` in `If-None-Match`
/// with `?wait=25`: the daemon (`long_poll.rs`) holds the request until the list changes, or
/// answers `304` after 25 s and the loop asks again. An idle window makes about 2 requests a
/// minute per list instead of 15 to 40, and a change arrives within 200 ms.
///
/// An older daemon sends no `ETag` and ignores `wait`; the loop then falls back to plain polling
/// every `fallback`. Errors also wait `fallback` before the next try. Requests go through their
/// own session with no URL cache, so nothing is written to disk.
public struct LongPoll: Sendable {
    /// No cache, connections of their own (long polls must not hold the shared session's
    /// per-host slots), a timeout above the daemon's 30 s cap.
    public static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 45
        c.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: c)
    }()

    /// Seconds the daemon holds a request whose list has not changed.
    public static let waitSeconds = 25

    public let url: URL
    private let fallback: Duration
    private var etag: String?
    private var answered = false
    private var longPolling = false

    public init(_ url: URL, fallback: Duration) {
        self.url = url
        self.fallback = fallback
    }

    /// The list's body: at once on the first call, then each time it changes. `nil` once the
    /// task is cancelled.
    public mutating func next() async -> Data? {
        while !Task.isCancelled {
            // Older daemon (no ETag): poll at the old pace.
            if answered && !longPolling { try? await Task.sleep(for: fallback) }
            guard !Task.isCancelled else { return nil }
            let started = ContinuousClock.now
            guard let (data, resp) = try? await DaemonClient.shared.data(for: request(), via: Self.session),
                  let http = resp as? HTTPURLResponse else {
                try? await Task.sleep(for: fallback)
                continue
            }
            let tag = http.value(forHTTPHeaderField: "ETag")
            switch http.statusCode {
            case 200:
                answered = true
                longPolling = tag != nil
                etag = tag
                return data
            case 304:
                // The daemon held the request and nothing changed: ask again. A 304 that comes
                // back at once means something does not hold it; do not spin.
                if ContinuousClock.now - started < .seconds(1) { try? await Task.sleep(for: fallback) }
            default:
                try? await Task.sleep(for: fallback)
            }
        }
        return nil
    }

    private func request() -> URLRequest {
        guard let etag, longPolling,
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            var req = URLRequest(url: url)
            LocalDaemonAuth.shared.authorize(&req)
            return req
        }
        comps.queryItems = (comps.queryItems ?? []) + [URLQueryItem(name: "wait", value: "\(Self.waitSeconds)")]
        // Above the daemon's hold (`waitSeconds`): DaemonClient's 15 s default would cut it.
        var req = URLRequest(url: comps.url ?? url, timeoutInterval: 45)
        req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        // The local daemon's token (only to the registered daemon, see `LocalDaemonAuth`).
        LocalDaemonAuth.shared.authorize(&req)
        return req
    }
}
