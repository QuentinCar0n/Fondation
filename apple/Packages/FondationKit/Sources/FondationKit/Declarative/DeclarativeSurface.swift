import Observation
import SwiftUI

/// Loads a tier B extension's UI (`GET /ext/{id}/ui/{contribution}`) and sends its actions
/// (`POST /ext/{id}/actions/{action}` with `{"values": {...}}`). After an action the surface is
/// rendered again from the answer when it carries a node, otherwise reloaded. A surface with a
/// refresh period is rendered again while it is visible (`run`).
@MainActor
@Observable
public final class DeclarativeSurfaceModel {
    public enum Phase: Equatable { case loading, ready(UINode), failed(String) }

    public let extensionId: String
    public let contributionId: String
    public private(set) var phase: Phase = .loading
    public private(set) var busy = false
    /// Why the content on screen is no longer refreshed; nil while it is current.
    public private(set) var stale: String?
    /// Moves when an action starts and ends: a render asked before it is older than its result.
    @ObservationIgnored private var epoch = 0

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
        case 404, 409: "This extension is turned off."
        case 503: "This extension stopped after repeated crashes. Turn it off and on in Settings to restart it."
        default: "The extension did not answer (\(code))."
        }
    }

    /// Off, gone or stopped after crashes: asking again changes nothing until its state changes.
    static func isFinal(_ code: Int) -> Bool { code == 404 || code == 409 || code == 503 }

    /// The last content stays on screen, except when the extension is gone for good.
    private func fail(_ code: Int) {
        if case .ready = phase, !Self.isFinal(code) { stale = Self.message(code) } else {
            stale = nil
            phase = .failed(Self.message(code))
        }
    }

    enum Outcome: Equatable { case loaded, failed, final, ignored }

    @discardableResult
    func load() async -> Outcome {
        guard let url = url("ext/\(extensionId)/ui/\(contributionId)") else { return .ignored }
        #if os(macOS)
        let platform = UIPlatform.macos.rawValue
        #else
        let platform = UIPlatform.current.rawValue
        #endif
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "platform", value: platform)]
        var req = URLRequest(url: comps?.url ?? url)
        req.timeoutInterval = 10
        let asked = epoch
        let (code, data) = await perform(req)
        guard asked == epoch, !Task.isCancelled else { return .ignored }
        guard code == 200 else {
            fail(code)
            return Self.isFinal(code) ? .final : .failed
        }
        let next = Phase.ready(UINode.decode(data))
        if phase != next { phase = next }
        if stale != nil { stale = nil }
        return .loaded
    }

    // MARK: Refresh

    /// Wait before the next render: the period, doubled after each failure, 30 s at most.
    static func delay(base: Int, failures: Int) -> Duration {
        let base = max(1, base)
        return .seconds(max(base, min(30, base << min(max(0, failures), 5))))
    }

    /// Renders now, then every `seconds` until the task is cancelled or the extension is gone. The
    /// wait starts after the answer, so two renders never overlap. nil: once.
    func run(every seconds: Int?, sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async {
        var failures = 0
        while !Task.isCancelled {
            switch await load() {
            case .final: return
            case .failed: failures += 1
            case .loaded: failures = 0
            case .ignored: break
            }
            guard let seconds else { return }
            do { try await sleep(Self.delay(base: seconds, failures: failures)) } catch { return }
        }
    }

    /// `run`, then, once the extension is off or stopped, looks every 30 s whether it is back: the
    /// daemon does not announce that another device turned it on or off. `gone` runs each time
    /// (the app reloads its list of extensions).
    func runWhileShown(every seconds: Int, sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                       gone: () async -> Void) async {
        while !Task.isCancelled {
            await run(every: seconds, sleep: sleep)
            guard !Task.isCancelled else { return }
            await gone()
            do { try await sleep(.seconds(30)) } catch { return }
        }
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
        epoch += 1
        defer { busy = false }
        let (code, data) = await perform(req)
        epoch += 1
        guard (200..<300).contains(code) else { fail(code); return }
        struct Answer: Decodable { let ui: UINode? }
        if let ui = (try? JSONDecoder().decode(Answer.self, from: data))?.ui { phase = .ready(ui) } else { await load() }
    }
}

/// A tier B extension's surface, drawn natively from its declarative UI. With `refreshSeconds`, it
/// is rendered again while it is on screen: the app is active (iPhone, iPad) or its window can be
/// seen (Mac).
public struct DeclarativeSurface: View {
    @State private var model: DeclarativeSurfaceModel
    @State private var attempt = 0
    @State private var windowVisible = true
    private let refreshSeconds: Int?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme

    /// Widest column: past it, a value sits too far from its label.
    private static let column: CGFloat = 640

    public init(store: FondationStoreViewModel?, extensionId: String, contributionId: String, refreshSeconds: Int? = nil) {
        _model = State(initialValue: DeclarativeSurfaceModel(store: store, extensionId: extensionId, contributionId: contributionId))
        self.refreshSeconds = refreshSeconds
    }

    private var visible: Bool {
        #if os(macOS)
        windowVisible
        #else
        scenePhase == .active
        #endif
    }

    /// What restarts the refresh: visibility, Try again, and the extension turned on or restarted.
    private struct RunKey: Equatable { let visible: Bool, attempt: Int, enabled: Bool?, state: String? }
    private var runKey: RunKey {
        let e = ExtensionCatalog.shared.info(model.extensionId)
        return RunKey(visible: visible, attempt: attempt, enabled: e?.enabled, state: e?.state)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DataMetrics.gridSpacing) {
                if let stale = model.stale {
                    Label(stale, systemImage: "wifi.exclamationmark")
                        .textFont(DataType.caption)
                        .foregroundStyle(DataSurface.secondary(scheme))
                        .accessibilityIdentifier("fd.declarative.stale")
                }
                switch model.phase {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                case let .ready(node):
                    DeclarativeView(node: node) { id, values in Task { await model.invoke(id, values: values) } }
                        .disabled(model.busy)
                case let .failed(text):
                    VStack(spacing: 12) {
                        Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Try again") { attempt += 1 }.buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, minHeight: 120)
                    .accessibilityIdentifier("fd.declarative.error")
                }
            }
            .padding(16)
            .frame(maxWidth: Self.column)
            .frame(maxWidth: .infinity)
        }
        .background(DataSurface.page(scheme))
        .accessibilityIdentifier("fd.declarative.surface.\(model.extensionId).\(model.contributionId)")
        #if os(macOS)
        .background(WindowVisibility(visible: $windowVisible))
        #endif
        .task(id: runKey) {
            // Out of sight: the content stays as it is. A first render still runs, so that the
            // surface is there when it comes back.
            if !visible, case .ready = model.phase { return }
            guard visible, let refreshSeconds else { return await model.run(every: nil) }
            await model.runWhileShown(every: refreshSeconds) { await ExtensionCatalog.shared.reload() }
        }
    }
}

#if os(macOS)
/// Whether any part of the window can be seen (not minimised, not fully covered, not on another Space).
private struct WindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    func makeNSView(context: Context) -> Probe { Probe { visible = $0 } }
    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        private let report: (Bool) -> Void

        init(report: @escaping (Bool) -> Void) {
            self.report = report
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(changed),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }

        @objc private func changed() {
            if let window { report(window.occlusionState.contains(.visible)) }
        }
    }
}
#endif
