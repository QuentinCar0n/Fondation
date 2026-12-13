import SwiftUI
import WebKit

// Cartes MCP de la timeline, libellés repris de T3 (ReadOnlyThreadTimeline, McpServerIcon) :
// - McpSignInCard : "Sign in to <server>", résumé, "Sign in", "The agent needs this sign-in…",
//   plus "Don't ask again" et "Turn off <server>" ; une fois connecté "Signed in to <server>" ;
// - McpSignInSheet : "Approve access in your browser…", "Starting the sign-in…", Open sign-in page,
//   Copy link, "Address of the page your browser opened", Cancel, Finish sign-in / Try again ;
// - McpAppFrame : document d'app MCP (WKWebView + pont JSON-RPC ui/*), plein écran avec
//   "Exit full screen", "The <server> app was closed" + "Show app", confirmations
//   "Allow <server> to run <tool>?" et "Send this message from <server>?".

private struct TimelineStoreKey: EnvironmentKey { static let defaultValue: FondationStoreViewModel? = nil }
public extension EnvironmentValues {
    /// Store de l'app pour les cartes qui parlent au daemon (MCP).
    var timelineStore: FondationStoreViewModel? {
        get { self[TimelineStoreKey.self] }
        set { self[TimelineStoreKey.self] = newValue }
    }
}

public extension TurnItem {
    /// Cartes MCP affichées hors du pli "Worked for" : carte de connexion et cadre d'app.
    var isMcpCard: Bool {
        (kind.type == "system_notice" && kind.level == "mcp_sign_in") || (kind.type == "dynamic_tool" && kind.appHtml != nil)
    }
}

// MARK: - Sign-in

struct McpSignInCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    let server: String
    let summary: String?
    @AppStorage("fondation.mcp.signin.muted") private var mutedRaw = ""
    @AppStorage("fondation.mcp.signin.done") private var doneRaw = ""
    @State private var signingIn = false
    @State private var turnedOff = false

    private var muted: Bool { mutedRaw.split(separator: "\n").contains(Substring(server)) }
    private var signedIn: Bool { doneRaw.split(separator: "\n").contains(Substring(server)) }

    var body: some View {
        if signedIn || muted || turnedOff {
            HStack(spacing: 6) {
                Image(systemName: "server.rack").font(.system(size: 11)).foregroundStyle(.secondary)
                Text(signedIn ? "Signed in to \(server)" : turnedOff ? "\(server) is turned off" : "\(server) needs a sign-in in Fondation")
                    .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                if signedIn { Image(systemName: "checkmark").font(.system(size: 11)).foregroundStyle(.green) }
            }
            .padding(.vertical, 3)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 16))
                        .frame(width: 36, height: 36)
                        .background(RoundedRectangle(cornerRadius: 8).fill(FondationPalette.surfaceCard(scheme)))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(FondationPalette.hairline(scheme)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sign in to \(server)").font(.system(size: 13, weight: .medium)).lineLimit(1)
                        if let summary, !summary.isEmpty {
                            Text(summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Button("Sign in") { signingIn = true }
                        .controlSize(.small)
                        .accessibilityLabel("Sign in to \(server)")
                }
                Text("The agent needs this sign-in to use the server. You'll finish it in your browser.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("Don't ask again") { mutedRaw = (mutedRaw.isEmpty ? "" : mutedRaw + "\n") + server }
                        .buttonStyle(.borderless).font(.system(size: 12))
                    Button("Turn off \(server)") {
                        Task { await store?.turnOffMcpServer(server); turnedOff = true }
                    }
                    .buttonStyle(.borderless).font(.system(size: 12))
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12).fill(FondationPalette.surfaceCard(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(FondationPalette.hairline(scheme)))
            // FONDATION_MCP_SIGNIN_OPEN=<serveur> : ouvre la feuille au démarrage (preuves, sans presser Sign in).
            .onAppear { if ProcessInfo.processInfo.environment["FONDATION_MCP_SIGNIN_OPEN"] == server { signingIn = true } }
            .sheet(isPresented: $signingIn) {
                McpSignInSheet(server: server) {
                    doneRaw = (doneRaw.isEmpty ? "" : doneRaw + "\n") + server
                }
            }
        }
    }
}

public struct McpSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.timelineStore) private var store
    let server: String
    let onSignedIn: () -> Void

    /// Feuille partagée : carte « Sign in to » du fil et bouton « Sign in » de Settings > Tools.
    public init(server: String, onSignedIn: @escaping () -> Void) {
        self.server = server
        self.onSignedIn = onSignedIn
    }
    private enum Phase { case starting, ready(McpSignInPending), finishing(McpSignInPending), failed(McpSignInPending?, String) }
    @State private var phase: Phase = .starting
    @State private var address = ""
    @State private var copied = false

    private var pending: McpSignInPending? {
        switch phase {
        case .ready(let p), .finishing(let p): return p
        case .failed(let p, _): return p
        case .starting: return nil
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sign in to \(server)").font(.system(size: 15, weight: .semibold))
            Text("Approve access in your browser. It then opens a page that may not load: copy that page's address and paste it here.")
                .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if case .starting = phase {
                Text("Starting the sign-in…").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            if let p = pending {
                HStack(spacing: 8) {
                    Button { open(p.authorizationURL) } label: { Label("Open sign-in page", systemImage: "globe") }
                        .controlSize(.small)
                    Button { copy(p.authorizationURL.absoluteString) } label: {
                        Label("Copy link", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderless).controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Address of the page your browser opened").font(.system(size: 13))
                    TextField("", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Address of the page your browser opened")
                        .disabled({ if case .finishing = phase { return true }; return false }())
                        .onSubmit { finish() }
                }
            }
            if case .failed(_, let message) = phase {
                Text(message).font(.system(size: 13)).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if case .failed(nil, _) = phase {
                    Button("Try again") { Task { await start() } }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Finish sign-in") { finish() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(pending == nil || address.trimmingCharacters(in: .whitespaces).isEmpty
                                  || { if case .finishing = phase { return true }; return false }())
                }
            }
        }
        .padding(20)
        .frame(minWidth: 460, maxWidth: 520)
        .task { await start() }
    }

    private func start() async {
        phase = .starting
        address = ""
        guard let store else { phase = .failed(nil, "Not connected."); return }
        switch await store.mcpSignInStart(server: server) {
        case .success(let p): phase = .ready(p)
        case .failure(let e): phase = .failed(nil, e.localizedDescription)
        }
    }

    private func finish() {
        guard let store, let p = pending, !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        phase = .finishing(p)
        Task {
            switch await store.mcpSignInComplete(p, callback: address) {
            case .success: onSignedIn(); dismiss()
            case .failure(let e): phase = .failed(p, e.localizedDescription)
            }
        }
    }

    private func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    private func copy(_ s: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #else
        UIPasteboard.general.string = s
        #endif
        copied = true
    }
}

// MARK: - App frame

@MainActor
final class McpAppBridge: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?
    var server = ""
    var displayMode = "inline"
    var onConfirm: ((String, @escaping (Bool) -> Void) -> Void)?
    var onDisplayMode: ((String) -> Void)?
    var onTeardown: (() -> Void)?
    var onHeight: ((CGFloat) -> Void)?
    var onMessage: ((String) -> Void)?

    static let shim = """
    (function(){
      const send = (m) => window.webkit.messageHandlers.mcpHost.postMessage(JSON.stringify(m));
      const orig = window.postMessage.bind(window);
      const hook = function(m, o){ if (m && m.jsonrpc === '2.0' && (m.method || false) && !m.__fromHost) { send(m); return; } return orig(m, o || '*'); };
      try { window.parent.postMessage = hook; } catch(e) {}
      window.postMessage = hook;
      window.__mcpHostReply = function(m){ window.dispatchEvent(new MessageEvent('message', { data: m, source: window.parent })); };
    })();
    """

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let s = message.body as? String, let d = s.data(using: .utf8),
              let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let method = m["method"] as? String else { return }
        let id = m["id"]
        let params = m["params"] as? [String: Any] ?? [:]
        switch method {
        case "ui/initialize":
            reply(id, result: [
                "protocolVersion": params["protocolVersion"] as? String ?? "2026-01-26",
                "hostInfo": ["name": "fondation", "version": "1"],
                "hostCapabilities": ["serverTools": [:], "message": ["text": [:]], "openLinks": [:]],
                "hostContext": ["displayMode": displayMode, "availableDisplayModes": ["inline", "fullscreen"]],
            ])
        case "ping": reply(id, result: [:])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = (try? JSONSerialization.data(withJSONObject: params["arguments"] ?? [:], options: [.prettyPrinted]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            onConfirm?("Allow \(server) to run \(name)?\n\(args)") { [weak self] ok in
                if ok { self?.reply(id, error: "The agent runs this tool. Ask it in the conversation.") }
                else { self?.reply(id, error: "Declined by the user.") }
            }
        case "ui/message":
            let parts = (params["content"] as? [[String: Any]]) ?? [params["content"] as? [String: Any]].compactMap { $0 }
            let text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            onConfirm?("Send this message from \(server)?\n\(text)") { [weak self] ok in
                if ok { self?.onMessage?(text); self?.reply(id, result: [:]) }
                else { self?.reply(id, error: "Declined by the user.") }
            }
        case "ui/request-display-mode":
            let mode = params["mode"] as? String ?? displayMode
            if mode == "inline" || mode == "fullscreen" { displayMode = mode; onDisplayMode?(mode) }
            reply(id, result: ["mode": displayMode])
        case "ui/notifications/request-teardown": onTeardown?()
        case "ui/notifications/size-changed":
            if let h = params["height"] as? Double { onHeight?(CGFloat(h)) }
        default:
            if id != nil { reply(id, error: "Method not found: \(method)", code: -32601) }
        }
    }

    private func reply(_ id: Any?, result: [String: Any]) { send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result, "__fromHost": true]) }
    private func reply(_ id: Any?, error: String, code: Int = -32000) {
        send(["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": error], "__fromHost": true])
    }
    private func send(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("window.__mcpHostReply(\(s))")
    }
}

#if os(macOS)
struct McpAppWebView: NSViewRepresentable {
    let html: String
    let bridge: McpAppBridge
    func makeNSView(context: Context) -> WKWebView { McpAppWebView.make(html, bridge) }
    func updateNSView(_ v: WKWebView, context: Context) {}
}
#else
struct McpAppWebView: UIViewRepresentable {
    let html: String
    let bridge: McpAppBridge
    func makeUIView(context: Context) -> WKWebView { McpAppWebView.make(html, bridge) }
    func updateUIView(_ v: WKWebView, context: Context) {}
}
#endif

extension McpAppWebView {
    @MainActor static func make(_ html: String, _ bridge: McpAppBridge) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.add(bridge, name: "mcpHost")
        ucc.addUserScript(WKUserScript(source: McpAppBridge.shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController = ucc
        cfg.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        bridge.webView = wv
        wv.loadHTMLString(html, baseURL: nil)
        return wv
    }
}

struct McpAppFrame: View {
    @Environment(\.colorScheme) private var scheme
    let server: String
    let html: String
    /// T3 : un `ui/message` accepté part comme message du thread ; sans hôte, il va dans le composer.
    var onSend: (@MainActor (String) -> Void)? = nil
    @State private var bridge = McpAppBridge()
    @State private var closed = false
    @State private var fullScreen = false
    @State private var height: CGFloat = 320
    @State private var prompt: String?
    @State private var answer: ((Bool) -> Void)?
    @State private var webID = UUID()

    var body: some View {
        Group {
            if closed {
                HStack {
                    Text("The \(server) app was closed").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Show app") { closed = false; webID = UUID() }
                        .buttonStyle(.borderless).font(.system(size: 11))
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FondationPalette.hairline(scheme)))
            } else if fullScreen {
                Text("\(server) app is open in full screen").font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                McpAppWebView(html: html, bridge: bridge)
                    .id(webID)
                    .frame(height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(FondationPalette.hairline(scheme)))
                    .accessibilityLabel("\(server) app")
            }
        }
        .onAppear { wire() }
        #if os(macOS)
        .sheet(isPresented: $fullScreen, onDismiss: { bridge.displayMode = "inline" }) { fullScreenView.frame(minWidth: 1000, minHeight: 700) }
        #else
        .fullScreenCover(isPresented: $fullScreen, onDismiss: { bridge.displayMode = "inline" }) { fullScreenView }
        #endif
        .alert(prompt?.components(separatedBy: "\n").first ?? "", isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            Button("Don't allow", role: .cancel) { answer?(false); answer = nil }
            Button("Allow") { answer?(true); answer = nil }
        } message: {
            Text(prompt?.components(separatedBy: "\n").dropFirst().joined(separator: "\n") ?? "")
        }
    }

    private var fullScreenView: some View {
        VStack(spacing: 0) {
            HStack {
                Text(server).font(.system(size: 13)).lineLimit(1)
                Spacer()
                Button { fullScreen = false } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Exit full screen")
                .accessibilityLabel("Exit full screen")
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 12).frame(height: 40)
            Divider()
            McpAppWebView(html: html, bridge: bridge)
        }
    }

    private func wire() {
        bridge.server = server
        bridge.onConfirm = { text, done in prompt = text; answer = done }
        bridge.onDisplayMode = { mode in fullScreen = mode == "fullscreen" }
        bridge.onTeardown = { if fullScreen { fullScreen = false } else { closed = true } }
        bridge.onHeight = { h in height = min(max(h, 80), 900) }
        bridge.onMessage = { [onSend] text in
            if let onSend { onSend(text) } else { NotificationCenter.default.post(name: .fondationAddToChat, object: text) }
        }
    }
}
