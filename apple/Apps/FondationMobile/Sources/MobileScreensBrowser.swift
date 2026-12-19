import FondationKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

// [ios-screens] Navigateur et appareils d'un fil, parité T3 iOS :
// - features/browser/BrowserPreviewRouteScreen.tsx, BrowserTabMenu.tsx, PreviewStreamWebView.tsx,
//   ThreadBrowserFloat.tsx, browser-preview-button.tsx.
// - features/devices/DevicePreviewRouteScreen.tsx, DeviceStreamWebView.tsx, device-preview-button.tsx.
// T3 diffuse la page d'un navigateur distant dans une WebView. Fondation : les onglets ouverts par l'agent
// (registre /api/preview du démon) s'affichent dans un WKWebView natif qui charge l'adresse de l'onglet
// via l'hôte du démon (même chemin que Local preview). L'écran d'un simulateur est l'image PNG lue
// sur /api/devices/{id}/screenshot, rafraîchie en continu ; les commandes passent par /api/devices/{id}/action.

// MARK: - Registre des onglets et appareils

@MainActor
@Observable
final class MobileScreensPreviewRegistry {
    static let shared = MobileScreensPreviewRegistry()
    var tabs: [PreviewTabInfo] = []
    var loaded = false
    /// Onglet affiché en mini-fenêtre flottante dans le fil (ThreadBrowserFloat), nil = fermé.
    var floatingTabId: String?
    var floatDismissed: Set<String> = []

    func refresh(base: URL) async {
        guard let (d, r) = try? await DaemonClient.shared.data(from: base.appendingPathComponent("api/preview")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode([PreviewTabInfo].self, from: d) else { return }
        if list != tabs { tabs = list }
        loaded = true
        if let f = floatingTabId, !list.contains(where: { $0.tabId == f }) { floatingTabId = nil }
        if floatingTabId == nil, let last = list.last, !floatDismissed.contains(last.tabId) { floatingTabId = last.tabId }
    }

    func close(_ tabId: String, base: URL) async {
        var req = URLRequest(url: base.appendingPathComponent("api/preview/\(tabId)"))
        req.httpMethod = "DELETE"
        _ = try? await DaemonClient.shared.data(for: req)
        await refresh(base: base)
    }

    func update(_ tab: PreviewTabInfo, appearance: String? = nil, width: UInt32? = nil, height: UInt32? = nil, base: URL) async {
        let body: [String: Any] = ["tab_id": tab.tabId, "url": tab.url, "title": tab.title,
                                   "width": width ?? tab.width, "height": height ?? tab.height,
                                   "appearance": appearance ?? tab.appearance]
        var req = URLRequest(url: base.appendingPathComponent("api/preview"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await DaemonClient.shared.data(for: req)
        await refresh(base: base)
    }
}

private func mobileTabTitle(_ t: PreviewTabInfo) -> String {
    !t.title.isEmpty ? t.title : (URLComponents(string: t.url)?.host ?? t.url)
}

// MARK: - Pastilles du fil (floating-working-control.tsx 236-248) et flottant (ThreadBrowserFloat.tsx)

struct MobileScreensThreadPreviewControls: View {
    @Bindable var store: FondationStoreViewModel
    let threadId: String
    /// Calm bottom stack: "Model unavailable" joins the same pill, so one quiet capsule sits over the composer.
    var modelUnavailable = false
    var onModel: () -> Void = {}
    /// `true`: devices and browser tabs as quiet glyphs inside the composer's accessory row (iPhone feedback
    /// 2026-12-17: the floating "2 devices" pill covered the messages). `false`: the bottom stack keeps only
    /// the floating browser preview and "Model unavailable", and refreshes both lists.
    var inline = false
    private let registry = MobileScreensPreviewRegistry.shared
    @Environment(\.mobileBotChrome) private var botChrome

    private var bootedDevices: [DeviceInfo] { store.devices.filter { $0.state == "Booted" } }

    var body: some View {
        if inline { inlineBody } else { stackBody }
    }

    /// Glyph and count of each open surface, sized like the other 44 pt accessory controls.
    @ViewBuilder private var inlineBody: some View {
        let tabs = registry.tabs
        // [bots] simulators booted on the Mac say nothing about a bot's conversation.
        let devices = botChrome == nil ? bootedDevices : []
        HStack(spacing: 0) {
            if !devices.isEmpty {
                // fg at 75 %: muted nearly failed the contrast audit on the composer (E2E G3).
                segment(icon: "iphone", tint: T3M.fg.opacity(0.75), text: "\(devices.count)",
                        label: devices.count == 1 ? "View device" : "View \(devices.count) devices",
                        hint: "Watch and control devices open in this thread", height: 44) {
                    if let d = devices.first { MobileScreens.push(.device(deviceId: d.id)) }
                }
            }
            if !tabs.isEmpty {
                segment(icon: "globe", tint: T3M.muted, text: "\(tabs.count)",
                        label: tabs.count == 1 ? "View browser" : "View \(tabs.count) browser tabs",
                        hint: "Watch and control browser tabs open in this thread", height: 44) {
                    MobileScreens.push(.browser(tabId: nil))
                }
            }
        }
        .animation(MobileMotion.snappy, value: devices.count + tabs.count)
    }

    @ViewBuilder private var stackBody: some View {
        let tabs = registry.tabs
        VStack(spacing: 8) {
            if let fid = registry.floatingTabId, let tab = tabs.first(where: { $0.tabId == fid }) {
                MobileScreensBrowserFloat(tab: tab, daemon: store.baseURL,
                                          onOpen: { MobileScreens.push(.browser(tabId: tab.tabId)) },
                                          onClose: {
                                              registry.floatDismissed.insert(tab.tabId)
                                              registry.floatingTabId = nil
                                          })
            }
            if modelUnavailable {
                HStack(spacing: 0) {
                    segment(icon: "exclamationmark.circle", tint: T3M.warning, text: "Model unavailable",
                            label: "Model unavailable", hint: "Opens the model picker", action: onModel)
                }
                .padding(.horizontal, 4)
                .frame(height: 32)
                // Même Liquid Glass que le composer, capsule basse : la pilule reste secondaire.
                .mobileComposerGlass(Capsule(), fallback: T3M.groupedCard.opacity(0.9), border: T3M.border)
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(MobileMotion.snappy, value: modelUnavailable)
        .task(id: store.baseURL) {
            while !Task.isCancelled {
                await registry.refresh(base: store.baseURL)
                if store.devices.isEmpty || Int(Date().timeIntervalSince1970) % 15 == 0 { await store.refreshDevices() }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func segment(icon: String, tint: Color, text: String, label: String, hint: String, height: CGFloat = 32,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.scaled(12, weight: .medium))
                Text(text).font(.scaled(12, weight: .medium)).monospacedDigit()
            }
            // Large text sizes squeezed the count to a clipped sliver (E2E G1, AX5): the segment
            // keeps its width and the model name beside it truncates instead.
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(tint)
            .padding(.horizontal, 10).frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(height: height)
        .layoutPriority(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .accessibilityAddTraits(.isButton)
    }
}

struct MobileScreensBrowserFloat: View {
    let tab: PreviewTabInfo
    let daemon: URL
    let onOpen: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            ZStack(alignment: .topTrailing) {
                Button(action: onOpen) {
                    VStack(alignment: .leading, spacing: 0) {
                        MobileScreensStaticWeb(url: MobileLocalPreviewURL.resolve(tab.url, daemon: daemon))
                            .frame(width: 168, height: 104)
                            .allowsHitTesting(false)
                        Text(mobileTabTitle(tab)).font(.scaled(11, weight: .medium)).foregroundStyle(T3M.fg)
                            .lineLimit(1).padding(.horizontal, 8).frame(width: 168, height: 24, alignment: .leading)
                    }
                    .background(T3M.groupedCard)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(T3M.border))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open browser, \(mobileTabTitle(tab))")
                .accessibilityHint("Opens the browser tab full screen")
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.scaled(10, weight: .bold)).foregroundStyle(T3M.fg)
                        .frame(width: 22, height: 22).background(.regularMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .padding(5)
                .accessibilityLabel("Close floating preview")
            }
        }
        .padding(.trailing, 12)
    }
}

/// Aperçu non interactif d'une page (flottant du fil).
private struct MobileScreensStaticWeb: UIViewRepresentable {
    let url: URL?
    func makeUIView(context: Context) -> WKWebView {
        let w = WKWebView()
        w.isUserInteractionEnabled = false
        w.isOpaque = false
        w.scrollView.isScrollEnabled = false
        if let url { w.load(URLRequest(url: url)) }
        return w
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Écran Browser (BrowserPreviewRouteScreen.tsx)

@MainActor
@Observable
final class MobileScreensBrowserModel: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    /// PreviewStreamWebView.tsx fileChooser : la page demande un ou des fichiers (panneau natif).
    var fileChooser: FileChooser?
    var fileChooserBusy = false
    /// PreviewStreamWebView.tsx selectMenu : liste d'options d'un <select> (feuille "Choose an option").
    var selectMenu: SelectMenu?
    struct FileChooser: Equatable { let multiple: Bool }
    struct SelectMenu: Identifiable, Equatable {
        struct Option: Equatable { let label: String; let disabled: Bool }
        let id = UUID()
        let options: [Option]
        let selectedIndex: Int
    }
    var status: Status = .connecting
    var title = ""
    var canGoBack = false
    var zoom: CGFloat = 1
    /// A page dialog waiting for an answer. Replaced or dismissed without one (a second dialog, a
    /// swipe down), the old one is answered "cancel": WebKit requires every handler to be called.
    var dialog: Dialog? {
        didSet { if let old = oldValue, old.id != dialog?.id { old.complete(false, "", "") } }
    }
    var options: [String]?
    enum Status: Equatable { case connecting, streaming, error(String) }

    struct Dialog: Identifiable {
        enum Kind { case alert, confirm, prompt, auth }
        let id = UUID()
        let kind: Kind
        let message: String
        let defaultText: String
        private let handler: Handler

        init(kind: Kind, message: String, defaultText: String, complete: @escaping (Bool, String, String) -> Void) {
            self.kind = kind
            self.message = message
            self.defaultText = defaultText
            handler = Handler(complete)
        }

        /// Answers the page once; later calls do nothing.
        func complete(_ ok: Bool, _ text: String, _ password: String) { handler.call(ok, text, password) }

        private final class Handler {
            private var fn: ((Bool, String, String) -> Void)?
            init(_ fn: @escaping (Bool, String, String) -> Void) { self.fn = fn }
            func call(_ ok: Bool, _ a: String, _ b: String) { fn?(ok, a, b); fn = nil }
        }
    }

    override init() {
        let cfg = WKWebViewConfiguration()
        let bridge = MobileScreensBrowserBridge()
        cfg.userContentController.add(bridge, name: "fondation")
        cfg.userContentController.addUserScript(WKUserScript(source: Self.pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.allowsInlineMediaPlayback = true
        cfg.allowsPictureInPictureMediaPlayback = true
        webView = WKWebView(frame: .zero, configuration: cfg)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.accessibilityLabel = "Browser page"
        webView.accessibilityHint = "Browser page input"
        bridge.target = self
    }

    /// Script de page : intercepte le choix de fichier et les listes <select> pour les servir en natif,
    /// comme la diffusion T3 renvoie fileChooser et selectMenu à l'app.
    static let pageScript = #"""
    (function(){
      function post(m){ try { window.webkit.messageHandlers.fondation.postMessage(m); } catch(e){} }
      document.addEventListener('click', function(e){
        var el = e.target && e.target.closest && e.target.closest('input[type=file]');
        if (!el) return;
        e.preventDefault(); e.stopPropagation();
        window.__fondationFile = el;
        post({type:'fileChooser', multiple: !!el.multiple});
      }, true);
      var last = 0;
      function selectFrom(e){
        var el = e.target && e.target.closest && e.target.closest('select');
        if (!el || el.disabled) return;
        e.preventDefault(); e.stopPropagation(); el.blur();
        if (Date.now() - last < 600) return;
        last = Date.now();
        window.__fondationSelect = el;
        post({type:'selectMenu', selectedIndex: el.selectedIndex,
              options: Array.prototype.map.call(el.options, function(o){ return {label: o.label || o.text, disabled: o.disabled}; })});
      }
      document.addEventListener('touchstart', selectFrom, {capture:true, passive:false});
      document.addEventListener('mousedown', selectFrom, true);
      document.addEventListener('focusin', selectFrom, true);
    })();
    """#

    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            switch type {
            case "fileChooser":
                fileChooser = FileChooser(multiple: body["multiple"] as? Bool ?? false)
            case "selectMenu":
                let raw = body["options"] as? [[String: Any]] ?? []
                selectMenu = SelectMenu(options: raw.map { .init(label: $0["label"] as? String ?? "", disabled: $0["disabled"] as? Bool ?? false) },
                                        selectedIndex: body["selectedIndex"] as? Int ?? -1)
            default: break
            }
        }
    }

    /// Répond au choix de fichier : fichiers lus en natif puis posés sur l'input (DataTransfer), ou annulation.
    func answerFileChooser(_ urls: [URL]?) {
        guard let urls, !urls.isEmpty else {
            fileChooser = nil
            webView.evaluateJavaScript("window.__fondationFile && window.__fondationFile.dispatchEvent(new Event('cancel')); true")
            return
        }
        fileChooserBusy = true
        var files: [[String: String]] = []
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            if let d = try? Data(contentsOf: u) { files.append(["name": u.lastPathComponent, "data": d.base64EncodedString()]) }
        }
        let json = (try? JSONSerialization.data(withJSONObject: files)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let js = """
        (function(list){ var el = window.__fondationFile; if (!el) return;
          var dt = new DataTransfer();
          list.forEach(function(f){ var b = atob(f.data), a = new Uint8Array(b.length); for (var i = 0; i < b.length; i++) a[i] = b.charCodeAt(i); dt.items.add(new File([a], f.name)); });
          el.files = dt.files; el.dispatchEvent(new Event('input', {bubbles:true})); el.dispatchEvent(new Event('change', {bubbles:true}));
        })(\(json)); true
        """
        webView.evaluateJavaScript(js) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.fileChooserBusy = false; self?.fileChooser = nil }
        }
    }

    func chooseOption(_ index: Int) {
        selectMenu = nil
        webView.evaluateJavaScript("(function(){ var el = window.__fondationSelect; if (!el) return; el.selectedIndex = \(index); el.dispatchEvent(new Event('input', {bubbles:true})); el.dispatchEvent(new Event('change', {bubbles:true})); })(); true")
    }

    func load(_ url: URL?) {
        guard let url else { status = .error("Enter an http or https URL."); return }
        status = .connecting
        webView.load(URLRequest(url: url))
    }

    func hardReload() {
        status = .connecting
        if let u = webView.url {
            webView.load(URLRequest(url: u, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData))
        } else {
            webView.reloadFromOrigin()
        }
    }

    func setZoom(_ z: CGFloat) {
        zoom = min(3, max(0.25, z))
        webView.pageZoom = zoom
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated { if status != .streaming { status = .connecting } }
    }
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { status = .streaming; title = webView.title ?? ""; canGoBack = webView.canGoBack }
    }
    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            if (error as NSError).code != NSURLErrorCancelled { status = .error("Browser viewer stopped unexpectedly. \(FondationErrorText.describe(error))") }
        }
    }
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated { status = .error("Browser viewer stopped unexpectedly.") }
    }

    // Boîtes de dialogue de la page (PreviewStreamWebView.tsx 520-600).
    nonisolated func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        MainActor.assumeIsolated { dialog = Dialog(kind: .alert, message: message, defaultText: "") { _, _, _ in completionHandler() } }
    }
    nonisolated func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        MainActor.assumeIsolated { dialog = Dialog(kind: .confirm, message: message, defaultText: "") { ok, _, _ in completionHandler(ok) } }
    }
    nonisolated func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        MainActor.assumeIsolated { dialog = Dialog(kind: .prompt, message: prompt, defaultText: defaultText ?? "") { ok, t, _ in completionHandler(ok ? t : nil) } }
    }
    nonisolated func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest else {
            MainActor.assumeIsolated { completionHandler(.performDefaultHandling, nil) }
            return
        }
        let host = challenge.protectionSpace.host
        MainActor.assumeIsolated {
            dialog = Dialog(kind: .auth, message: "\(host) asks you to sign in.", defaultText: "") { ok, user, pass in
                if ok { completionHandler(.useCredential, URLCredential(user: user, password: pass, persistence: .forSession)) }
                else { completionHandler(.cancelAuthenticationChallenge, nil) }
            }
        }
    }
}

/// Relais faible : WKUserContentController retient son gestionnaire, le modèle ne doit pas être retenu.
private final class MobileScreensBrowserBridge: NSObject, WKScriptMessageHandler {
    weak var target: MobileScreensBrowserModel?
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { target?.userContentController(c, didReceive: message) }
    }
}

private struct MobileBrowserWebHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct MobileScreensBrowserScreen: View {
    @Bindable var store: FondationStoreViewModel
    let initialTabId: String?
    @Environment(\.dismiss) private var dismiss
    @State private var model = MobileScreensBrowserModel()
    @State private var selectedTabId: String?
    @State private var loadedTabId: String?
    @State private var draft: String?
    @State private var dialogText = ""
    @State private var dialogPassword = ""
    @State private var badAddress = false
    @FocusState private var editing: Bool
    private let registry = MobileScreensPreviewRegistry.shared
    /// [ios-screens] Image dans l'image (AVKit) et contrôle de l'onglet (MobileScreensPiP.swift).
    @State private var pip = MobilePictureInPicture()
    @State private var control: MobileScreensPreviewControl?
    @State private var picking = false
    /// Échec de lecture des onglets avant le premier chargement (T3 : accès refusé, Retry).
    @State private var tabsFailed: String?
    /// [ios-screens] IOS-0180 : navigateur d'aperçu absent sur l'hôte (commande à copier).
    @State private var hostSetup: MobileScreensPreviewHost?
    /// [chat-ui] Flux de l'onglet du démon (navigateur headless, page ouverte par l'agent) : la barre d'adresse,
    /// précédent / suivant et recharger pilotent la page distante.
    @State private var remote = PreviewStreamRemote()
    private var isRemote: Bool { tab?.headless == true }

    private var tab: PreviewTabInfo? {
        registry.tabs.first(where: { $0.tabId == selectedTabId }) ?? registry.tabs.last
    }

    var body: some View {
        VStack(spacing: 0) {
            bar
            if let t = tab, t.headless == true {
                // [browser] Onglet du navigateur du démon : flux T3 /api/preview-stream (PreviewStream.swift).
                // [browser] Page à la taille du téléphone (viewport CSS, échelle Retina), zoom au pincement,
                // barre de pilotage en verre en bas (PreviewStreamMobile.swift).
                PreviewStreamView(base: store.baseURL, threadId: t.threadId ?? "", tabId: t.tabId, remote: remote,
                                  pageURL: t.url, fillsPane: true, mobileChrome: true)
                    .id(t.tabId)
            } else {
                ZStack {
                    if tab != nil {
                        MobileBrowserWebHost(webView: model.webView)
                            .accessibilityLabel("Browser page")
                    }
                    overlay
                    if let fc = model.fileChooser { fileChooserPanel(fc) }
                }
                .overlay(alignment: .bottom) {
                    if tab != nil {
                        MobileScreensPreviewControlRow(control: control, onTake: { send("take") }, onGiveBack: { send("release") })
                    }
                }
            }
        }
        .background(T3M.screen.ignoresSafeArea())
        // [w4] T3 BrowserUnavailableScreen : sans environnement, l'écran garde seulement « Browser » et sa fermeture.
        .overlay { if store.shell == nil && !store.isConnected { W4BrowserUnavailable { dismiss() } } }
        .modifier(W4BrowserDownloadOffer(remote: remote)) // [w4] « Downloaded <nom> »
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: model.fileChooser?.multiple ?? false) { result in
            model.answerFileChooser(try? result.get())
        }
        .sheet(item: $model.selectMenu) { menu in selectSheet(menu).presentationDetents([.medium, .large]) }
        .toolbar(.hidden, for: .navigationBar)
        // The bar is hidden: the edge swipe leaves the browser, unless the page can go back (web back swipe).
        .mobileKeepsSwipeBack { !model.canGoBack }
        .task {
            selectedTabId = initialTabId
            while !Task.isCancelled {
                await registry.refresh(base: store.baseURL)
                if !registry.loaded {
                    tabsFailed = "Could not load browser tabs. Check that the environment is online."
                    try? await Task.sleep(for: .seconds(3))
                    continue
                }
                tabsFailed = nil
                if registry.loaded && registry.tabs.isEmpty { dismiss(); return }
                if let t = tab, t.tabId != loadedTabId, t.headless != true { open(t) }
                if let t = tab { control = await MobileScreensPreviewControl.fetch(store.baseURL, tab: t.tabId) }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .alert("Could not open this address", isPresented: $badAddress) { Button("OK", role: .cancel) {} } message: {
            Text("Enter an http or https URL.")
        }
        .alert(pip.error ?? "", isPresented: Binding(get: { pip.error != nil }, set: { if !$0 { pip.error = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .onAppear {
            let web = model.webView
            pip.frameProvider = { done in
                guard web.bounds.width > 0, web.url != nil else { done(nil); return }
                web.takeSnapshot(with: nil) { image, _ in done(image) }
            }
        }
        .onDisappear { pip.stop() }
        .sheet(item: $model.dialog) { d in dialogSheet(d).presentationDetents([.height(d.kind == .auth ? 330 : 240)]) }
    }

    /// Contrôle de l'onglet local (REST /api/preview/{tab}/control) : "take" ou "release".
    private func send(_ action: String) {
        guard let id = tab?.tabId else { return }
        Task { control = await MobileScreensPreviewControl.send(store.baseURL, tab: id, action: action) ?? control }
    }

    private func open(_ t: PreviewTabInfo) {
        loadedTabId = t.tabId
        model.webView.overrideUserInterfaceStyle = t.appearance == "dark" ? .dark : t.appearance == "light" ? .light : .unspecified
        model.status = .connecting
        Task {
            if let host = await MobileScreensPreviewHost.fetch(store.baseURL), !host.ready, host.command != nil {
                hostSetup = host
                model.status = .error(host.message ?? "This server's host has no browser for previews. Run this once on the host, then try again:")
                return
            }
            hostSetup = nil
            model.load(MobileLocalPreviewURL.resolve(t.url, daemon: store.baseURL))
        }
    }

    /// PreviewStreamWebView.tsx 150-175 : attente de l'accès, puis erreur sélectionnable + Retry.
    private var accessOverlay: some View {
        VStack(spacing: 14) {
            if let failure = tabsFailed {
                Text(failure).font(.scaled(14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                    .textSelection(.enabled)
                Button("Retry") { retryTabs() }.buttonStyle(.bordered)
            } else {
                ProgressView().tint(T3M.muted)
                Text("Connecting to browser...").font(.scaled(14)).foregroundStyle(T3M.muted)
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(T3M.screen)
    }

    private func retryTabs() {
        tabsFailed = nil
        Task {
            await registry.refresh(base: store.baseURL)
            if !registry.loaded { tabsFailed = "Could not load browser tabs. Check that the environment is online." }
        }
    }

    /// PreviewStreamWebView.tsx 486-506 : "The page asks for a file." + Cancel / Choose file.
    private func fileChooserPanel(_ fc: MobileScreensBrowserModel.FileChooser) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(fc.multiple ? "The page asks for files." : "The page asks for a file.")
                .font(.scaled(14)).foregroundStyle(T3M.fg)
            HStack(spacing: 12) {
                Spacer()
                Button("Cancel") { model.answerFileChooser(nil) }.disabled(model.fileChooserBusy)
                Button(fc.multiple ? "Choose files" : "Choose file") { picking = true }
                    .buttonStyle(.bordered).disabled(model.fileChooserBusy)
            }
        }
        .padding(16)
        .background(T3M.groupedCard, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(T3M.mutedDecor.opacity(0.25)))
        .padding(.horizontal, 12).padding(.top, 16)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// PreviewStreamWebView.tsx 507-535 : feuille "Choose an option", une ligne par option, coche sur l'actuelle.
    private func selectSheet(_ menu: MobileScreensBrowserModel.SelectMenu) -> some View {
        NavigationStack {
            List {
                ForEach(Array(menu.options.enumerated()), id: \.offset) { i, o in
                    Button { model.chooseOption(i) } label: {
                        HStack {
                            Text(o.label).foregroundStyle(o.disabled ? T3M.muted : T3M.fg)
                            Spacer()
                            if i == menu.selectedIndex { Image(systemName: "checkmark").foregroundStyle(T3M.fg) }
                        }
                    }
                    .disabled(o.disabled)
                    .accessibilityAddTraits(i == menu.selectedIndex ? .isSelected : [])
                }
            }
            .navigationTitle("Choose an option")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private var overlay: some View {
        if tab == nil { accessOverlay } else { streamOverlay }
    }

    @ViewBuilder
    private var streamOverlay: some View {
        switch model.status {
        case .streaming: EmptyView()
        case .connecting:
            VStack(spacing: 14) {
                ProgressView().tint(T3M.muted)
                Text("Connecting to browser...").font(.scaled(14)).foregroundStyle(T3M.muted)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(T3M.screen)
        case .error(let e):
            VStack(spacing: 14) {
                Text(e).font(.scaled(14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                if let command = hostSetup?.command { MobileScreensHostSetupRow(command: command) }
                Button(hostSetup != nil ? "Try again" : "Reconnect") { if let t = tab { open(t) } }.buttonStyle(.bordered)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(T3M.screen)
        }
    }

    /// Précédent actif : historique local de la WKWebView, ou onglet distant dont on peut prendre la main.
    private var canBack: Bool {
        isRemote ? (remote.client?.control?.canOperate == true && remote.client?.control?.controller != "another-viewer") : model.canGoBack
    }

    private var bar: some View {
        HStack(spacing: 8) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.scaled(15, weight: .semibold)).foregroundStyle(T3M.fg)
                    .frame(width: 44, height: 44).mobileScreensGlass(Circle(), interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close browser")
            HStack(spacing: 0) {
                Button { if isRemote { remote.client?.goBack() } else { model.webView.goBack() } } label: {
                    Image(systemName: "chevron.left").font(.scaled(15)).foregroundStyle(T3M.fg.opacity(canBack ? 0.85 : 0.3))
                        .frame(width: 32, height: 44)
                }
                .buttonStyle(.plain).disabled(!canBack)
                .accessibilityLabel("Back")
                if isRemote {
                    Button { remote.client?.goForward() } label: {
                        Image(systemName: "chevron.right").font(.scaled(15)).foregroundStyle(T3M.fg.opacity(canBack ? 0.85 : 0.3))
                            .frame(width: 28, height: 44)
                    }
                    .buttonStyle(.plain).disabled(!canBack)
                    .accessibilityLabel("Forward")
                }
                TextField("Enter a URL", text: Binding(get: { draft ?? (tab.map { MobileLocalPreviewURL.host($0.url) } ?? "") }, set: { draft = $0 }))
                    .focused($editing)
                    .font(.scaled(15)).foregroundStyle(T3M.fg)
                    .multilineTextAlignment(draft == nil ? .center : .leading)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.URL).submitLabel(.go)
                    .onChange(of: editing) { _, on in draft = on ? ((isRemote ? nil : model.webView.url?.absoluteString) ?? tab?.url ?? "") : nil }
                    .onSubmit {
                        let v = draft ?? ""
                        draft = nil
                        if isRemote {
                            // Page du Mac : l'adresse est ouverte par le navigateur du démon (prend la main si besoin).
                            let raw = v.trimmingCharacters(in: .whitespaces)
                            guard !raw.isEmpty else { return }
                            remote.client?.navigate(raw.contains("://") ? raw : "https://" + raw)
                            return
                        }
                        guard let u = MobileLocalPreviewURL.resolve(v, daemon: store.baseURL), ["http", "https"].contains(u.scheme ?? "") else { badAddress = true; return }
                        model.load(u)
                    }
                    .accessibilityLabel("Address")
                Button { if isRemote { remote.client?.reload() } else { model.webView.reload() } } label: {
                    Image(systemName: "arrow.clockwise").font(.scaled(16)).foregroundStyle(T3M.fg.opacity(0.85))
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reload page")
            }
            .frame(height: 44)
            .mobileScreensGlass(Capsule())
            if tab != nil { MobilePictureInPictureButton(pip: pip) }
            if registry.tabs.count > 1 {
                Menu {
                    ForEach(registry.tabs) { t in
                        Button { selectedTabId = t.tabId } label: {
                            if t.tabId == tab?.tabId {
                                Label { Text(mobileTabTitle(t)); Text(t.url) } icon: { Image(systemName: "checkmark") }
                            } else {
                                Text(mobileTabTitle(t)); Text(t.url)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "square.on.square").font(.scaled(15)).foregroundStyle(T3M.fg)
                        .frame(width: 44, height: 44).mobileScreensGlass(Circle(), interactive: true)
                }
                .accessibilityLabel("Tabs")
            }
            if let tab { tabMenu(tab) }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    /// BrowserTabMenu.tsx : Close tab, Open on this device, Paste, Hard reload, Appearance, Zoom, Viewport, Site data.
    private func tabMenu(_ t: PreviewTabInfo) -> some View {
        Menu {
            Button(role: .destructive) { Task { await registry.close(t.tabId, base: store.baseURL) } } label: {
                Label("Close tab", systemImage: "xmark")
            }
            Button { MobileScreens.push(.localPreview(url: model.webView.url?.absoluteString ?? t.url)) } label: {
                Label("Open on this device", systemImage: "iphone")
            }
            if UIPasteboard.general.hasStrings {
                Button {
                    if let s = UIPasteboard.general.string, let data = try? JSONSerialization.data(withJSONObject: [s]),
                       let js = String(data: data, encoding: .utf8) {
                        model.webView.evaluateJavaScript("document.execCommand('insertText', false, \(js)[0])")
                    }
                } label: { Label("Paste", systemImage: "doc.on.clipboard") }
            }
            if control?.mine == true {
                Button {
                    Task { control = await MobileScreensPreviewControl.send(store.baseURL, tab: t.tabId, action: "release") ?? control }
                } label: { Label("Release control", systemImage: "hand.raised") }
            }
            Button { model.hardReload() } label: { Label("Hard reload", systemImage: "arrow.clockwise.circle") }
            Menu {
                ForEach([("system", "System"), ("light", "Light"), ("dark", "Dark")], id: \.0) { value, title in
                    Button {
                        model.webView.overrideUserInterfaceStyle = value == "dark" ? .dark : value == "light" ? .light : .unspecified
                        Task { await registry.update(t, appearance: value, base: store.baseURL) }
                    } label: {
                        if t.appearance == value { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            } label: { Label("Appearance", systemImage: "circle.lefthalf.filled") }
            Menu {
                Button { model.setZoom(model.zoom + 0.1) } label: { Label("Zoom in", systemImage: "plus.magnifyingglass") }
                Button { model.setZoom(model.zoom - 0.1) } label: { Label("Zoom out", systemImage: "minus.magnifyingglass") }
                Button { model.setZoom(1) } label: { Label("Actual size", systemImage: "1.magnifyingglass") }
            } label: { Label("Zoom (\(Int((model.zoom * 100).rounded()))%)", systemImage: "magnifyingglass") }
            Menu {
                ForEach([("Desktop", UInt32(1280), UInt32(800)), ("Tablet", UInt32(820), UInt32(1180)), ("Phone", UInt32(390), UInt32(844))], id: \.0) { name, w, h in
                    Button { Task { await registry.update(t, width: w, height: h, base: store.baseURL) } } label: {
                        if t.width == w { Label("\(name) (\(w)×\(h))", systemImage: "checkmark") } else { Text("\(name) (\(w)×\(h))") }
                    }
                }
            } label: { Label("Viewport", systemImage: "rectangle.dashed") }
            Menu {
                Button(role: .destructive) {
                    WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeCookies], modifiedSince: .distantPast) {}
                } label: { Text("Clear cookies") }
                Button(role: .destructive) {
                    WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
                } label: { Text("Clear cache") }
            } label: { Label("Site data", systemImage: "externaldrive") }
        } label: {
            Image(systemName: "ellipsis").font(.scaled(15, weight: .semibold)).foregroundStyle(T3M.fg)
                .frame(width: 44, height: 44).mobileScreensGlass(Circle(), interactive: true)
        }
        .accessibilityLabel("Browser tab options")
    }

    private func dialogSheet(_ d: MobileScreensBrowserModel.Dialog) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(d.message).font(.scaled(15)).foregroundStyle(T3M.fg).fixedSize(horizontal: false, vertical: true)
            if d.kind == .prompt {
                TextField("", text: $dialogText).textFieldStyle(.roundedBorder).accessibilityLabel("Dialog response")
            }
            if d.kind == .auth {
                TextField("Username", text: $dialogText).textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityLabel("Username")
                MobileScreensSecretField(placeholder: "Password", text: $dialogPassword) // [ios-screens] SecretTextInput
                    .padding(.leading, 8).background(T3M.overlay.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack(spacing: 10) {
                if d.kind != .alert {
                    Button("Dismiss") { finish(d, false) }.buttonStyle(.bordered).frame(maxWidth: .infinity)
                }
                Button("Accept") { finish(d, true) }.fAccentProminentButton(glass: false).frame(maxWidth: .infinity)
            }
        }
        .padding(20)
        .presentationBackground(T3M.groupedCard)
        .interactiveDismissDisabled()
        .onAppear { dialogText = d.defaultText; dialogPassword = "" }
        .mobileColorScheme()
    }

    private func finish(_ d: MobileScreensBrowserModel.Dialog, _ ok: Bool) {
        d.complete(ok, dialogText, dialogPassword)
        model.dialog = nil
    }
}

// MARK: - Écran Device (DevicePreviewRouteScreen.tsx + DeviceStreamWebView.tsx)

struct MobileScreensDeviceScreen: View {
    @Bindable var store: FondationStoreViewModel
    let deviceId: String
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    /// Flux H.264 en direct ; les frames JPEG restent le repli (démon ancien, Android, erreur).
    @State private var video: DeviceVideoStream?
    @State private var failures = 0
    @State private var attempt = 0
    @State private var controlsHidden = false
    @State private var maximized = false
    @State private var shuttingDown = false
    @State private var confirmShutdown = false
    @State private var actionError: String?
    @State private var toolsInfo = false
    @State private var selected: String?
    /// Entrée envoyée dans l'ordre (texte puis Retour, tap puis swipe), une à la fois.
    @State private var queue = DeviceInputQueue()

    private var device: DeviceInfo? { store.devices.first { $0.id == (selected ?? deviceId) } }
    private var videoLive: Bool { video?.state == .live }
    private var connected: Bool { (image != nil || videoLive) && failures == 0 }
    private var isAndroid: Bool { device?.platform == "android" }

    var body: some View {
        ZStack {
            (maximized ? Color.black : T3M.screen).ignoresSafeArea()
            if maximized {
                // Plein écran : le flux prend tout l'écran du téléphone, chrome réduit à deux boutons verre.
                screen.ignoresSafeArea()
                floatingControls(exitTitle: "Exit full screen", exitIcon: "arrow.down.right.and.arrow.up.left") {
                    withAnimation(MobileMotion.snappy) { maximized = false }
                }
            } else {
                VStack(spacing: 8) {
                    if !controlsHidden { header }
                    screen
                    if !controlsHidden && connected { bottomBar }
                }
                .padding(.bottom, controlsHidden ? 0 : 4)
                if controlsHidden {
                    floatingControls(exitTitle: "Show device controls", exitIcon: "slider.horizontal.3") {
                        withAnimation(MobileMotion.snappy) { controlsHidden = false }
                    }
                }
            }
        }
        .statusBarHidden(maximized)
        .persistentSystemOverlays(maximized ? .hidden : .automatic)
        .toolbar(.hidden, for: .navigationBar)
        .mobileKeepsSwipeBack { !maximized }
        .task(id: "\(selected ?? deviceId)|\(attempt)") { await stream() }
        .task { await store.refreshDevices() }
        .confirmationDialog("Shut down \(device?.name ?? "device")?", isPresented: $confirmShutdown, titleVisibility: .visible) {
            Button("Shut down device", role: .destructive) { Task { await shutdown() } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Could not shut down device", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(actionError ?? "") }
        .alert("Device tool versions", isPresented: $toolsInfo) { Button("OK", role: .cancel) {} } message: {
            Text("Fondation drives simulators with xcrun simctl from Xcode on the host. Update Xcode there to update the device tools.\n\nsimctl: \(device?.runtime ?? "unknown runtime")")
        }
    }

    /// Fermer (ou quitter le plein écran) en haut à gauche, Home en haut à droite : rien d'autre sur le flux.
    private func floatingControls(exitTitle: String, exitIcon: String, exit: @escaping () -> Void) -> some View {
        VStack {
            HStack {
                glassButton(exitIcon, label: exitTitle, size: 40, action: exit)
                Spacer()
                if connected { glassButton("house", label: "Home", size: 40) { input(["type": "key", "key": "home"]) } }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.top, maximized ? 6 : 0)
        .opacity(maximized ? 0.75 : 1)
    }

    private func glassButton(_ icon: String, label: String, size: CGFloat = 44, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.scaled(14, weight: .semibold)).foregroundStyle(T3M.fg)
                .frame(width: size, height: size).mobileScreensGlass(Circle(), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var header: some View {
        HStack(spacing: 8) {
            glassButton("xmark", label: "Close device preview") { dismiss() }
            VStack(alignment: .leading, spacing: 1) {
                Text(device?.name ?? "Device").font(.scaled(16, weight: .bold)).foregroundStyle(T3M.fg).lineLimit(1)
                Text(device?.runtime ?? "").font(.scaled(12)).foregroundStyle(T3M.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            GlassEffectContainerIfAvailable {
                HStack(spacing: 8) {
                    glassButton("eye.slash", label: "Hide device controls", size: 40) {
                        withAnimation(MobileMotion.snappy) { controlsHidden = true }
                    }
                    glassButton("arrow.up.left.and.arrow.down.right", label: "Maximize device", size: 40) {
                        withAnimation(MobileMotion.snappy) { maximized = true }
                    }
                    optionsMenu
                }
            }
        }
        .padding(.horizontal, 12).padding(.top, 2)
    }

    private var optionsMenu: some View {
        Menu {
            if store.devices.filter({ $0.state == "Booted" }).count > 1 {
                Section("Devices") {
                    ForEach(store.devices.filter { $0.state == "Booted" }) { d in
                        Button { selected = d.id } label: {
                            if d.id == device?.id { Label { Text(d.name); Text(d.runtime) } icon: { Image(systemName: "checkmark") } }
                            else { Text(d.name); Text(d.runtime) }
                        }
                    }
                }
            }
            Button { Task { await store.refreshDevices(); attempt += 1 } } label: {
                Label("Check device tool versions", systemImage: "arrow.clockwise")
            }
            Button { toolsInfo = true } label: { Label("Device tool versions", systemImage: "info.circle") }
            Button { image = nil; attempt += 1 } label: { Label("Reload stream", systemImage: "arrow.clockwise") }
                .disabled(device == nil || shuttingDown)
            if isAndroid {
                // T3 : « Back » (bouton retour Android). Sur iOS, glisser depuis le bord gauche du flux.
                Button { input(["type": "key", "key": "back"]) } label: { Label("Back", systemImage: "chevron.backward") }
                    .disabled(!connected)
            }
            Button { input(["type": "key", "key": "appSwitcher"]) } label: {
                Label("App switcher", systemImage: "square.on.square")
            }
            .disabled(!connected)
            Button { input(["type": "key", "key": "rotate"]) } label: { Label("Rotate device", systemImage: "rotate.right") }
                .disabled(!connected)
            Button(role: .destructive) { confirmShutdown = true } label: {
                Label(shuttingDown ? "Shutting down…" : "Shut down device", systemImage: "power")
            }
            .disabled(device == nil || shuttingDown)
        } label: {
            Image(systemName: "ellipsis").font(.scaled(15, weight: .semibold)).foregroundStyle(T3M.fg)
                .frame(width: 44, height: 44).mobileScreensGlass(Circle(), interactive: true)
        }
        .accessibilityLabel("Device options")
    }

    /// Home, saisie et Retour sur une seule rangée de verre : le flux garde toute la hauteur restante.
    private var bottomBar: some View {
        HStack(spacing: 8) {
            glassButton("house", label: "Home", size: 40) { input(["type": "key", "key": "home"]) }
            DeviceTypeBar { input($0) }
            if isAndroid {
                glassButton("chevron.backward", label: "Back", size: 40) { input(["type": "key", "key": "back"]) }
            }
        }
        .padding(.horizontal, 12)
    }

    @ViewBuilder
    private var screen: some View {
        ZStack {
            if image != nil || videoLive {
                // Doigt : en direct sur le flux vidéo (port HID du simulateur), sinon tap, appui long,
                // swipe ou pan envoyés à l'appareil par l'entrée HTTP.
                DeviceTouchScreen(image: image, live: video, cornerRadius: maximized ? 0 : 24) { body in input(body) }
                    .accessibilityLabel(isAndroid ? "Android Emulator screen" : "iOS Simulator screen")
                    .padding(.horizontal, maximized ? 0 : 8)
            }
            if image == nil && !videoLive && failures > 0 && device == nil {
                // [ios-screens] DevicePreviewRouteScreen.tsx 305-312 : erreur d'ouverture sélectionnable + Retry.
                VStack(spacing: 16) {
                    Text("This device isn't available. It may have shut down.")
                        .font(.scaled(14)).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    Button("Retry") { Task { await store.refreshDevices(); failures = 0; attempt += 1 } }.buttonStyle(.bordered)
                }
                .padding(.horizontal, 24)
            } else if (image == nil && !videoLive) || failures > 0 {
                VStack(spacing: 12) {
                    if failures < 3 { ProgressView().tint(T3M.muted) }
                    Text(failures >= 3 ? "Device viewer stopped unexpectedly."
                         : image != nil ? "Reconnecting device controls..." : "Connecting to device...")
                        .font(.scaled(14)).foregroundStyle(T3M.muted)
                    if failures >= 3 {
                        Button("Reconnect") { failures = 0; attempt += 1 }.buttonStyle(.bordered)
                    }
                }
                .padding(16)
                .background(image == nil ? Color.clear : T3M.screen.opacity(0.75), in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Flux long-pollé : le démon ne renvoie une frame que quand l'écran a changé. Le JPEG est
    /// décodé hors du thread principal, une seule fois par frame.
    private func stream() async {
        let id = selected ?? deviceId
        var tag: String?
        // Vidéo d'abord (simulateurs iOS) ; tant qu'elle n'est pas en direct, les frames JPEG
        // donnent une première image, puis s'arrêtent dès que la vidéo tourne.
        let live: DeviceVideoStream? = isAndroid ? nil : store.deviceVideoStream(id)
        video?.stop()
        video = live
        live?.start()
        defer { live?.stop() }
        while !Task.isCancelled {
            if live?.state == .live {
                failures = 0
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }
            let wait = live?.state == .connecting ? 400 : 1500
            switch await store.fetchDeviceFrame(id, since: tag, waitMs: wait) {
            case .frame(let d, let t):
                let decoded = await Task.detached(priority: .userInitiated) { DeviceFrameDecoder.decode(d) }.value
                if let decoded {
                    var tx = Transaction(); tx.disablesAnimations = true
                    withTransaction(tx) { image = decoded }
                    tag = t
                }
                failures = 0
            case .unchanged:
                failures = 0
            case .failed:
                failures += 1
                if failures >= 3 { return }
                try? await Task.sleep(for: .milliseconds(900))
            }
        }
    }

    private func input(_ body: [String: Any]) {
        let id = selected ?? deviceId
        queue.send(body) { b in
            if let e = await store.deviceInput(id, b) { MobileScreensDeviceToast.show(e) }
        }
    }

    private func shutdown() async {
        shuttingDown = true
        let err = await store.shutdownDevice(selected ?? deviceId)
        shuttingDown = false
        if let err { actionError = err } else { dismiss() }
    }
}

/// Regroupe les boutons verre de l'en-tête (morphing Liquid Glass) quand le système l'a.
private struct GlassEffectContainerIfAvailable<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        if #available(iOS 26.0, *) { GlassEffectContainer(spacing: 8) { content } } else { content }
    }
}

/// Retour bref d'une commande refusée par l'hôte (simctl ne sait pas tout faire).
enum MobileScreensDeviceToast {
    @MainActor static func show(_ text: String) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.keyWindow?.rootViewController else { return }
        var top = root
        while let p = top.presentedViewController { top = p }
        let a = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .cancel))
        top.present(a, animated: true)
    }
}

// MARK: - Surface « Devices » (liste des simulateurs de l'hôte, démarrage, ouverture)

/// Simulateurs et émulateurs de la machine qui fait tourner le démon (aussi à travers le relais).
struct MobileDevicesSurface: View {
    @Bindable var store: FondationStoreViewModel
    @State private var busy: Set<String> = []
    @State private var toolchain: DeviceToolchainStatus?
    @State private var error: String?
    @State private var installing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let t = toolchain, !t.input {
                    notice(icon: "hand.tap", text: t.agentDevice.reason ?? "Touch input needs agent-device on the host.",
                           action: installing ? "Installing…" : "Install") {
                        installing = true
                        Task {
                            if let e = await store.installDeviceToolchain() { error = e }
                            toolchain = await store.deviceToolchain()
                            installing = false
                        }
                    }
                }
                if let e = error { notice(icon: "exclamationmark.circle", text: e, action: nil) {} }
                if store.devices.isEmpty {
                    Text("No simulators or emulators were found on this environment.")
                        .font(.scaled(14)).foregroundStyle(T3M.muted)
                        .frame(maxWidth: .infinity).padding(.top, 40)
                } else {
                    // Mur en direct : vignettes à faible cadence (8 i/s via le relais), un toucher ouvre.
                    let live = DeviceWall.live(store.devices)
                    if !live.isEmpty {
                        DeviceWallView(store: store, devices: live) { MobileScreens.push(.device(deviceId: $0.id)) }
                            .padding(.bottom, 6)
                    }
                    VStack(spacing: 0) {
                        ForEach(Array(store.devices.enumerated()), id: \.element.id) { i, d in
                            if i > 0 { Rectangle().fill(T3M.border).frame(height: 1).padding(.leading, 56) }
                            row(d)
                        }
                    }
                    .background(T3M.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                if let a = toolchain?.android, !a.available {
                    Text(a.reason ?? "Android is unavailable on this host.")
                        .font(.scaled(12)).foregroundStyle(T3M.tertiary)
                }
            }
            .padding(16)
        }
        .refreshable { await reload() }
        .task { await reload() }
    }

    private func reload() async {
        await store.refreshDevices()
        toolchain = await store.deviceToolchain()
    }

    private func row(_ d: DeviceInfo) -> some View {
        let booted = d.state == "Booted"
        return HStack(spacing: 12) {
            Image(systemName: d.platform == "android" ? "candybarphone" : "iphone")
                .font(.scaled(16)).foregroundStyle(T3M.fg)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(d.name).font(.scaled(15, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1)
                Text("\(d.runtime) · \(booted ? "Running" : "Stopped")").font(.scaled(12)).foregroundStyle(T3M.muted)
            }
            Spacer(minLength: 8)
            if busy.contains(d.id) {
                ProgressView().tint(T3M.muted)
            } else {
                Button(booted ? "Open" : "Start") {
                    if booted { MobileScreens.push(.device(deviceId: d.id)); return }
                    busy.insert(d.id)
                    Task {
                        if let e = await store.bootDevice(d.id) { error = e } else { MobileScreens.push(.device(deviceId: d.id)) }
                        busy.remove(d.id)
                    }
                }
                .font(.scaled(14, weight: .semibold)).foregroundStyle(T3M.fg)
                .padding(.horizontal, 14).frame(height: 34)
                .mobileScreensGlass(Capsule(), interactive: true)
                .buttonStyle(.plain)
                .accessibilityLabel("\(booted ? "Open" : "Start") \(d.name)")
            }
        }
        .padding(.horizontal, 12).frame(minHeight: 60)
    }

    private func notice(icon: String, text: String, action: String?, run: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).font(.scaled(13)).foregroundStyle(T3M.muted).padding(.top, 2)
            Text(text).font(.scaled(13)).foregroundStyle(T3M.muted).frame(maxWidth: .infinity, alignment: .leading)
            if let action {
                Button(action, action: run).font(.scaled(13, weight: .semibold)).foregroundStyle(T3M.fg).buttonStyle(.plain)
                    .disabled(installing)
            }
        }
        .padding(12)
        .mobileScreensGlass(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
