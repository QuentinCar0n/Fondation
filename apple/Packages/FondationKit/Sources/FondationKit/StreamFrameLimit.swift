import Foundation

/// Size limit of the `/ws-json` event stream. `URLSessionWebSocketTask` refuses any message over
/// `maximumMessageSize` (1 MiB by default): a large `shell` frame (many threads) or a large item then
/// made `receive()` fail on every reconnect, and the store stayed in "Reconnecting" for good.
enum StreamFrameLimit {
    /// Same ceiling as `PreviewStream`.
    static let maxBytes = 16 << 20

    /// Whether `error` (or the close code of the task) says a frame was over the limit.
    static func isMessageTooLarge(_ error: Error, closeCode: URLSessionWebSocketTask.CloseCode) -> Bool {
        if closeCode == .messageTooBig { return true }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(EMSGSIZE) { return true }
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           under.domain == NSPOSIXErrorDomain && under.code == Int(EMSGSIZE) { return true }
        return false
    }

    /// The message logged when it happens (once per launch, see `reported`).
    static func message(_ error: Error) -> String {
        "Event stream frame over \(maxBytes >> 20) MiB refused by the WebSocket (\((error as NSError).domain) \((error as NSError).code)); the stream reconnects but this frame cannot be received."
    }

    /// Logged already: a frame that is always too large would otherwise log on every reconnect.
    @MainActor static var reported = false
}
