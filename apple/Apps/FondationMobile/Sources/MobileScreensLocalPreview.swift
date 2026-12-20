import FondationKit
import SwiftUI
import WebKit

// [ios-screens] Écran ThreadLocalPreview (features/browser/LocalPreviewRouteScreen.tsx + BrowserBar.tsx) :
// une vraie page web (localhost de l'environnement) dans un WKWebView natif, barre d'adresse
// ("Address", "Enter a URL", "Reload page", "Maximize page", pastille "Address <url>. Show the browser
// controls"), "Close browser", et états d'erreur ("Can't reach <host>", "Not connected to <env>", "Try again").
// Le localhost de l'environnement passe par l'hôte du démon (même rôle que le tunnel).

enum MobileLocalPreviewURL {
    /// http://localhost:5173/x -> http://<hôte du démon>:5173/x (le démon tourne sur la machine des serveurs).
    static func resolve(_ raw: String, daemon: URL) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard var comps = URLComponents(string: text) else { return nil }
        if let h = comps.host, ["localhost", "127.0.0.1", "0.0.0.0", "::1"].contains(h), let dh = daemon.host {
            comps.host = dh
        }
        return comps.url
    }

    static func isLocal(_ url: URL) -> Bool {
        guard let h = url.host else { return false }
        return ["localhost", "127.0.0.1", "0.0.0.0"].contains(h) && (url.scheme == "http" || url.scheme == "https")
    }

    static func host(_ s: String) -> String { URLComponents(string: s.contains("://") ? s : "http://" + s)?.host.map { h in
        let p = URLComponents(string: s.contains("://") ? s : "http://" + s)?.port
        return p.map { "\(h):\($0)" } ?? h
    } ?? s }

    static func port(_ s: String) -> String {
        let c = URLComponents(string: s.contains("://") ? s : "http://" + s)
        return c?.port.map(String.init) ?? (c?.scheme == "https" ? "443" : "80")
    }
}

@MainActor
@Observable
final class MobileLocalPreviewModel: NSObject, WKNavigationDelegate {
    let webView = WKWebView()
    var url: String
    var loading = false
    var failed = false
    var title = ""

    init(url: String) {
        self.url = url
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.accessibilityLabel = "Browser page"
    }

    func open(_ raw: String, daemon: URL) {
        guard let target = MobileLocalPreviewURL.resolve(raw, daemon: daemon) else { return }
        url = raw.contains("://") ? raw : "http://" + raw
        failed = false
        webView.load(URLRequest(url: target))
    }

    func reload(daemon: URL) {
        if webView.url == nil { open(url, daemon: daemon) } else { failed = false; webView.reload() }
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated { loading = true; failed = false }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { loading = false; title = webView.title ?? "" }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { loading = false; if (error as NSError).code != NSURLErrorCancelled { failed = true } }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { loading = false; if (error as NSError).code != NSURLErrorCancelled { failed = true } }
    }
}

private struct MobileWebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct MobileScreensLocalPreview: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: MobileLocalPreviewModel
    @State private var draft: String?
    @State private var compact = false
    @FocusState private var editing: Bool
    /// [ios-screens] Settings.enablePreviewTunnel (Fondation : réglage `enable_preview_tunnel` du démon).
    @State private var tunnelOff = false
    /// Démon trop ancien pour annoncer ce réglage : ses pages localhost ne sont pas garanties sur cet appareil.
    @State private var outdated = false
    private let initialURL: String
    private let daemon: URL
    private let envName: String
    private let connected: Bool

    init(url: String, daemon: URL, envName: String, connected: Bool) {
        initialURL = url
        self.daemon = daemon
        self.envName = envName
        self.connected = connected
        _model = State(initialValue: MobileLocalPreviewModel(url: url))
    }

    var body: some View {
        VStack(spacing: 0) {
            if compact {
                Button { withAnimation(MobileMotion.snappy) { compact = false } } label: {
                    Text(MobileLocalPreviewURL.host(model.url)).font(.scaled(12)).foregroundStyle(MStyle.fg).lineLimit(1)
                        .padding(.horizontal, 14).frame(height: 28)
                        .mobileScreensGlass(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Address \(model.url). Show the browser controls")
                .padding(.vertical, 6)
            } else {
                bar
            }
            ZStack {
                MobileWebViewHost(webView: model.webView)
                if tunnelOff {
                    VStack(spacing: 10) {
                        Text("\(envName) doesn't share its localhost")
                            .font(.scaled(18, weight: .bold)).foregroundStyle(MStyle.fg).multilineTextAlignment(.center)
                        Text("The preview tunnel is off there, so its local servers only open in the streamed browser.")
                            .font(.scaled(14)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MStyle.screen)
                } else if model.failed && outdated && connected {
                    VStack(spacing: 10) {
                        Text("Update Fondation on \(envName)")
                            .font(.scaled(18, weight: .bold)).foregroundStyle(MStyle.fg).multilineTextAlignment(.center)
                        Text("\(envName) runs a version of Fondation that can't open its localhost pages on this device. Update it there, then try again.")
                            .font(.scaled(14)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                        Button("Try again") { model.reload(daemon: daemon) }
                            .buttonStyle(.bordered).padding(.top, 6)
                    }
                    .padding(.horizontal, 32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MStyle.screen)
                } else if model.failed {
                    VStack(spacing: 10) {
                        Text(connected ? "Can't reach \(MobileLocalPreviewURL.host(model.url))" : "Not connected to \(envName)")
                            .font(.scaled(18, weight: .bold)).foregroundStyle(MStyle.fg).multilineTextAlignment(.center)
                        Text(connected
                             ? "Nothing is listening on port \(MobileLocalPreviewURL.port(model.url)) on \(envName). Start the server there, then try again."
                             : "Pages on \(envName)’s localhost load through its connection. Try again once it reconnects.")
                            .font(.scaled(14)).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                        Button("Try again") { model.reload(daemon: daemon) }
                            .buttonStyle(.bordered).padding(.top, 6)
                    }
                    .padding(.horizontal, 32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MStyle.screen)
                }
            }
        }
        .background(MStyle.screen.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { if model.webView.url == nil { model.open(initialURL, daemon: daemon) } }
        // Relu à chaque changement de connexion : à l'ouverture directe de l'écran, le store n'est pas
        // encore connecté et une seule lecture gardée par `connected` ne partait jamais (bandeau absent).
        .task(id: connected) { await readTunnelSetting() }
    }

    private func readTunnelSetting() async {
        guard let (d, r) = try? await DaemonClient.shared.data(from: daemon.appendingPathComponent("api/settings")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        if let on = obj["enable_preview_tunnel"] as? Bool { tunnelOff = !on; outdated = false } else { outdated = true }
    }

    private var bar: some View {
        HStack(spacing: 8) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.scaled(15, weight: .semibold)).foregroundStyle(MStyle.fg)
                    .frame(width: 44, height: 44).mobileScreensGlass(Circle(), interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close browser")
            HStack(spacing: 0) {
                TextField("Enter a URL", text: Binding(get: { draft ?? MobileLocalPreviewURL.host(model.url) }, set: { draft = $0 }))
                    .focused($editing)
                    .font(.scaled(15)).foregroundStyle(MStyle.fg)
                    .multilineTextAlignment(draft == nil ? .center : .leading)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.URL).submitLabel(.go)
                    .padding(.leading, 12)
                    .onChange(of: editing) { _, on in draft = on ? model.url : nil }
                    .onSubmit { let v = draft ?? model.url; draft = nil; model.open(v, daemon: daemon) }
                    .accessibilityLabel("Address")
                Button { model.reload(daemon: daemon) } label: {
                    Image(systemName: "arrow.clockwise").font(.scaled(16)).foregroundStyle(MStyle.fg.opacity(0.85))
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reload page")
            }
            .frame(height: 44)
            .mobileScreensGlass(Capsule())
            Button { withAnimation(MobileMotion.snappy) { compact = true } } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.scaled(15)).foregroundStyle(MStyle.fg)
                    .frame(width: 44, height: 44).mobileScreensGlass(Circle(), interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Maximize page")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}

