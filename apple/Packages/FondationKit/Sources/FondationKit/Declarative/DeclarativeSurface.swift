import Observation
import SwiftUI

/// Loads a tier B extension's UI (`GET /ext/{id}/ui/{contribution}`) and sends its actions
/// (`POST /ext/{id}/actions/{action}` with `{"values": {...}}`). After an action the surface is
/// rendered again from the answer when it carries a node, otherwise reloaded.
@MainActor
@Observable
public final class DeclarativeSurfaceModel {
    public enum Phase: Equatable { case loading, ready(UINode), failed(String) }

    public let extensionId: String
    public let contributionId: String
    public private(set) var phase: Phase = .loading
    public private(set) var busy = false

    weak var store: FondationStoreViewModel?
    /// Test seam: replaces the store's authenticated transport.
    var send: ((URLRequest) async throws -> (Data, URLResponse))?

    public init(store: FondationStoreViewModel?, extensionId: String, contributionId: String) {
        self.store = store
        self.extensionId = extensionId
        self.contributionId = contributionId
    }

    private func url(_ path: String) -> URL? {
        if let store { return store.baseURL.appendingPathComponent(path) }
        return send != nil ? URL(string: "http://127.0.0.1")!.appendingPathComponent(path) : nil
    }

    private func perform(_ req: URLRequest) async -> (Int, Data) {
        do {
            let (data, resp): (Data, URLResponse)
            if let send { (data, resp) = try await send(req) } else if let store { (data, resp) = try await store.daemonData(for: req) } else { return (0, Data()) }
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch {
            return (0, Data())
        }
    }

    static func message(_ code: Int) -> String {
        switch code {
        case 0: "The Mac is not reachable."
        case 404: "This extension is turned off."
        default: "The extension did not answer (\(code))."
        }
    }

    public func load() async {
        guard let url = url("ext/\(extensionId)/ui/\(contributionId)") else { return }
        #if os(macOS)
        let platform = UIPlatform.macos.rawValue
        #else
        let platform = UIPlatform.current.rawValue
        #endif
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "platform", value: platform)]
        var req = URLRequest(url: comps?.url ?? url)
        req.timeoutInterval = 10
        let (code, data) = await perform(req)
        phase = code == 200 ? .ready(UINode.decode(data)) : .failed(Self.message(code))
    }

    /// Sends an action; the answer may carry the new tree (`{"ui": node}`).
    public func invoke(_ actionId: String, values: [String: String]) async {
        guard let url = url("ext/\(extensionId)/actions/\(actionId)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["values": values, "contribution_id": contributionId])
        busy = true
        defer { busy = false }
        let (code, data) = await perform(req)
        guard (200..<300).contains(code) else { phase = .failed(Self.message(code)); return }
        struct Answer: Decodable { let ui: UINode? }
        if let ui = (try? JSONDecoder().decode(Answer.self, from: data))?.ui { phase = .ready(ui) } else { await load() }
    }
}

/// A tier B extension's surface, drawn natively from its declarative UI.
public struct DeclarativeSurface: View {
    @State private var model: DeclarativeSurfaceModel

    public init(store: FondationStoreViewModel?, extensionId: String, contributionId: String) {
        _model = State(initialValue: DeclarativeSurfaceModel(store: store, extensionId: extensionId, contributionId: contributionId))
    }

    public var body: some View {
        ScrollView {
            Group {
                switch model.phase {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                case let .ready(node):
                    DeclarativeView(node: node) { id, values in Task { await model.invoke(id, values: values) } }
                        .disabled(model.busy)
                case let .failed(text):
                    VStack(spacing: 12) {
                        Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Try again") { Task { await model.load() } }.buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, minHeight: 120)
                    .accessibilityIdentifier("fd.declarative.error")
                }
            }
            .padding(16)
        }
        .accessibilityIdentifier("fd.declarative.surface.\(model.extensionId).\(model.contributionId)")
        .task { await model.load() }
    }
}
