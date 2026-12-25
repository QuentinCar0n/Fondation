import Foundation

/// The extension's side of the JSON-RPC link: one JSON object per line. The host's methods are
/// `initialize`, `ui.render`, `state`, `event`, `action.invoke` and `shutdown`
/// (crates/fondation-runtime/src/ext_host/rpc.rs). The screen is read-only, so there is no action.
public struct Server {
    private let render: () -> JSON

    public init(render: @escaping () -> JSON) { self.render = render }

    /// The answer to one line, and whether the program must end after it. A line that is not a
    /// request, or a notification (no id), gets no answer.
    public func answer(_ line: String) -> (reply: String?, stop: Bool) {
        guard let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let method = msg["method"] as? String else { return (nil, false) }
        let id: JSON? = switch msg["id"] {
        case let n as NSNumber: .number(n.doubleValue)
        case let s as String: .string(s)
        default: nil
        }
        var body: [String: JSON] = ["jsonrpc": .string("2.0")]
        switch method {
        case "initialize": body["result"] = .object(["name": .string("Vitals")])
        case "ui.render": body["result"] = id == nil ? .null : render()
        case "state", "event", "shutdown": body["result"] = .null
        default: body["error"] = .object(["code": .number(-32601), "message": .string("unknown method")])
        }
        guard let id else { return (nil, method == "shutdown") }
        body["id"] = id
        return (JSON.object(body).line, method == "shutdown")
    }
}
