import SwiftUI
import WebKit

// The web view that shows the page of an artifact (#30, #31). The page is untrusted: an agent wrote
// it, maybe from a text someone else wrote. Rules (docs/specs/2026-12-23-artifacts-and-media.md,
// "Isolation"): a store that keeps nothing, no user script, no navigation but anchors, and one
// message handler, in the viewer only, that can only fill a draft.

/// What a navigation of the page may do.
enum ArtifactNavigation {
    enum Decision: Equatable {
        case allow, cancel
        /// A link: the person decides, with the full address in front of them.
        case ask(URL)
    }

    /// `first`: the load of the string by the app, once per load.
    static func decide(_ url: URL?, first: Bool, link: Bool, mainFrame: Bool, download: Bool) -> Decision {
        guard let url, mainFrame, !download else { return .cancel }
        let address = url.absoluteString
        if first { return address == "about:blank" ? .allow : .cancel }
        if address.hasPrefix("about:blank#") { return .allow }
        guard link, let scheme = url.scheme?.lowercased() else { return .cancel }
        switch scheme {
        case "http", "https": return url.host()?.isEmpty == false ? .ask(url) : .cancel
        case "mailto": return .ask(url)
        default: return .cancel
        }
    }

    /// Title of the question: where the link goes.
    static func question(_ url: URL) -> String {
        if url.scheme?.lowercased() == "mailto" { return "Write to \(url.path(percentEncoded: false))?" }
        return "Open \(url.host() ?? url.absoluteString)?"
    }
}

/// The one message a page may send: the answers of a form. It becomes a draft, never a message.
struct ArtifactFormDraft: Equatable {
    static let handler = "fondationArtifact"
    static let maxFields = 40
    static let maxValue = 2_000
    static let maxText = 8_000

    let text: String

    init?(_ body: Any) {
        guard let d = body as? [String: Any], d["type"] as? String == "form",
              let values = d["values"] as? [String: Any], !values.isEmpty, values.count <= Self.maxFields else { return nil }
        var lines: [String] = []
        for key in values.keys.sorted() {
            let list: [String]
            switch values[key] {
            case let one as String: list = [one]
            case let many as [String]: list = many
            default: continue
            }
            let said = list.map { $0 == "on" ? "yes" : String($0.prefix(Self.maxValue)) }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !said.isEmpty else { continue }
            let name = key.prefix(80).split { $0 == "_" || $0 == "-" || $0.isWhitespace }.joined(separator: " ")
            lines.append("\(name.prefix(1).uppercased())\(name.dropFirst()): \(said.joined(separator: ", "))")
        }
        guard !lines.isEmpty else { return nil }
        text = String(lines.joined(separator: "\n").prefix(Self.maxText))
    }

    /// The draft with these answers: they take the place of the last ones when the person left them
    /// as they were, and follow what the person wrote otherwise.
    func merged(into draft: String, replacing last: ArtifactFormDraft?) -> String {
        if let last, let r = draft.range(of: last.text) { return draft.replacingCharacters(in: r, with: text) }
        let kept = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? text : kept + "\n\n" + text
    }
}

/// How pages look now: appearance, theme, accent and text size, as the script that tells a page.
/// The script is also what names a picture in the cache.
struct ArtifactLook: Hashable, Sendable {
    let dark: Bool
    let script: String
    /// The surface behind the page, which has a clear background.
    let page: UInt32

    @MainActor private static var last: (key: [String], look: ArtifactLook)?

    /// Reads the theme store: a view that calls this from its body follows theme and accent changes.
    @MainActor static func now(_ scheme: ColorScheme, textScale: Double) -> ArtifactLook {
        let themes = FondationThemeStore.shared
        let key = [scheme == .dark ? "d" : "l", themes.theme.rawValue, themes.claudeSerif ? "s" : "", "\(textScale)",
                   "\(FStyle.accentHex(.light))", "\(FStyle.accentHex(.dark))"]
        if let last, last.key == key { return last.look }
        let look = ArtifactLook(dark: scheme == .dark, script: ArtifactTokens.setThemeScript(scheme, textScale: textScale),
                                page: DataSurface.pageHex(scheme))
        last = (key, look)
        return look
    }
}

/// Text size of a page: 1 at the standard size.
struct ArtifactTextScale: DynamicProperty {
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var typeSize
    var value: Double {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        return Double(UIFontMetrics(forTextStyle: .body).scaledValue(for: 17, compatibleWith: traits) / 17)
    }
    #else
    @Environment(\.appFonts) private var fonts
    var value: Double { Double(fonts.textScale) }
    #endif
}

/// Owner of one web view: loads the page from its string and keeps the navigation rules.
@MainActor
final class ArtifactPageHost: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private(set) var webView: WKWebView!
    var onLoaded: () -> Void = {}
    var onFailed: () -> Void = {}
    /// Nil: links do nothing (a picture has nobody to ask).
    var onLink: ((URL) -> Void)?
    var onForm: ((ArtifactFormDraft) -> Void)?
    /// Color of the page itself, for the room around a page with its own look.
    var onGround: ((UInt32) -> Void)?
    private var look: ArtifactLook?
    private var html = ""
    private var firstLoad = false
    private var retried = false
    /// Ends the change of page of `replace`. Apart from `onLoaded`, which every update of the view sets again.
    private var replaced: (() -> Void)?
    private(set) var loaded = false
    private(set) var committed = false
    /// The page is on screen, once for each load: what stands in for it leaves.
    var onShown: () -> Void = {}
    private var loads = 0, shownLoad = 0
    var isShown: Bool { loads > 0 && shownLoad == loads }

    /// `forms`: the page may offer to use the answers of a form (its button shows only then).
    init(frame: CGRect = .zero, forms: Bool) {
        super.init()
        let web = ArtifactWebView(frame: frame, configuration: Self.configuration(forms ? self : nil))
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsLinkPreview = false // a preview would open the address without asking
        web.allowsBackForwardNavigationGestures = false
        #if os(iOS)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never // `inset(_:)` gives the room of the bars
        #else
        web.setValue(false, forKey: "drawsBackground")
        #endif
        webView = web
    }

    #if os(iOS)
    /// Room for the controls that float over the page. A page at its top stays at its top.
    func inset(_ insets: UIEdgeInsets) {
        let s = webView.scrollView
        guard s.contentInset != insets else { return }
        let atTop = s.contentOffset.y <= -s.contentInset.top + 1 && !s.isTracking
        s.contentInset = insets
        s.verticalScrollIndicatorInsets = insets
        if atTop || !loaded { s.contentOffset = CGPoint(x: 0, y: -insets.top) }
    }
    #endif

    /// Asked from the app's own script world, which the page cannot change.
    private func readGround() {
        guard onGround != nil else { return }
        let script = """
            const f = e => e && getComputedStyle(e).backgroundColor, clear = c => !c || c === 'rgba(0, 0, 0, 0)';
            const b = f(document.body); return clear(b) ? f(document.documentElement) : b;
            """
        webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { [weak self] answer in
            guard case .success(let value) = answer, let color = Self.solid(value as? String ?? "") else { return }
            self?.onGround?(color)
        }
    }

    /// `rgb(18, 53, 42)` as 0x12352A. Nil for a color one can see through, or in another form.
    nonisolated static func solid(_ css: String) -> UInt32? {
        guard css.hasPrefix("rgb("), css.hasSuffix(")") else { return nil }
        let parts = css.dropFirst(4).dropLast().split(separator: ",").compactMap { UInt32($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 3, parts.allSatisfy({ $0 < 256 }) else { return nil }
        return parts[0] << 16 | parts[1] << 8 | parts[2]
    }

    private static func configuration(_ handler: ArtifactPageHost?) -> WKWebViewConfiguration {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.mediaTypesRequiringUserActionForPlayback = .all
        c.preferences.javaScriptCanOpenWindowsAutomatically = false
        #if os(iOS)
        c.allowsInlineMediaPlayback = true
        c.dataDetectorTypes = []
        #endif
        if let handler {
            c.userContentController.add(ArtifactFormRelay(handler), name: ArtifactFormDraft.handler)
        }
        return c
    }

    func load(_ html: String, look: ArtifactLook) {
        self.html = html
        self.look = look
        retried = false
        start()
    }

    /// Theme, accent, appearance or text size changed while the page is open.
    func show(_ look: ArtifactLook) {
        guard look != self.look else { return }
        self.look = look
        guard loaded else { return }
        webView.evaluateJavaScript(look.script)
        readGround()
    }

    private func start() {
        loaded = false
        committed = false
        firstLoad = true
        loads += 1
        webView.loadHTMLString(html, baseURL: nil)
        uncover(loads, after: Self.longestCover)
    }

    /// A picture or a font that never answers keeps a load open for a minute, and the page can be used long before:
    /// what covers it leaves 3 s after the first paint, and 8 s after the start in any case.
    static let coverAfterPaint = Duration.seconds(3), longestCover = Duration.seconds(8)

    private func uncover(_ load: Int, painted: Bool = false, after wait: Duration = .zero) {
        Task { [weak self] in
            if painted { await self?.painted() }
            if wait > .zero { try? await Task.sleep(for: wait) }
            self?.shown(load)
        }
    }

    private func shown(_ load: Int) {
        guard load == loads, shownLoad != load else { return }
        shownLoad = load
        if !loaded, let look { // else the page has them since the end of its load
            webView.evaluateJavaScript(look.script)
            readGround()
        }
        onShown()
        endReplace()
    }

    private func endReplace() {
        let end = replaced
        replaced = nil
        end?()
    }

    private func fail() {
        if retried { endReplace(); onFailed(); return }
        retried = true
        start()
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let first = firstLoad
        firstLoad = false
        switch ArtifactNavigation.decide(action.request.url, first: first, link: action.navigationType == .linkActivated,
                                         mainFrame: action.targetFrame?.isMainFrame ?? true, download: action.shouldPerformDownload) {
        case .allow: decisionHandler(.allow)
        case .cancel: decisionHandler(.cancel)
        case .ask(let url):
            decisionHandler(.cancel)
            onLink?(url)
        }
    }

    func webView(_: WKWebView, didCommit _: WKNavigation!) {
        committed = true
        uncover(loads, painted: true, after: Self.coverAfterPaint)
    }

    func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
        loaded = true
        if let look { webView.evaluateJavaScript(look.script) }
        #if os(iOS)
        let s = webView.scrollView
        if !s.isTracking, s.contentOffset.y <= 0 { s.contentOffset = CGPoint(x: 0, y: -s.contentInset.top) }
        #endif
        readGround()
        onLoaded()
        #if os(macOS)
        endReplace() // the place of the reader, before the paint
        #endif
        uncover(loads, painted: true)
    }

    func webView(_: WKWebView, didFail _: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_: WKWebView) { fail() }

    /// A navigation this class refused, or a load a newer one replaced, is not a page that failed.
    private func failed(_ error: Error) {
        let e = error as NSError
        if e.domain == NSURLErrorDomain, e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain", e.code == 102 { return }
        fail()
    }

    // MARK: What a page may ask the app: nothing

    func webView(_: WKWebView, createWebViewWith _: WKWebViewConfiguration, for _: WKNavigationAction,
                 windowFeatures _: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_: WKWebView, requestMediaCapturePermissionFor _: WKSecurityOrigin, initiatedByFrame _: WKFrameInfo,
                 type _: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    // MARK: Form

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == ArtifactFormDraft.handler, message.frameInfo.isMainFrame,
              let draft = ArtifactFormDraft(message.body) else { return }
        onForm?(draft)
    }
}

/// The content controller keeps its handler: this one does not keep the host.
private final class ArtifactFormRelay: NSObject, WKScriptMessageHandler {
    private weak var host: ArtifactPageHost?
    init(_ host: ArtifactPageHost) { self.host = host }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        host?.userContentController(c, didReceive: message)
    }
}

private final class ArtifactWebView: WKWebView {
    #if os(macOS)
    /// The system menu can reload the page (it would become blank) or open a link without asking.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let kept: Set<String> = ["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierCopyLink", "WKMenuItemIdentifierCopyImage",
                                 "WKMenuItemIdentifierLookUp", "WKMenuItemIdentifierTranslate"]
        menu.items = menu.items.filter { kept.contains($0.identifier?.rawValue ?? "") }
    }
    #endif
}

/// The live page of the viewer.
struct ArtifactPageView {
    /// Changes when another page must load: artifact and version.
    let pageID: String
    let html: String
    let look: ArtifactLook
    let label: String
    /// Room of the bars over the page (iOS).
    var insets = EdgeInsets()
    /// The page is on screen.
    var onShown: () -> Void = {}
    var onFailed: () -> Void = {}
    var onLink: (URL) -> Void = { _ in }
    var onForm: ((ArtifactFormDraft) -> Void)?
    var onGround: ((UInt32) -> Void)?
    /// The web view on screen, for the gestures of the viewer.
    var onHost: (ArtifactPageHost) -> Void = { _ in }

    @MainActor
    final class Coordinator {
        var host: ArtifactPageHost?
        var pageID = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor private func make(_ c: Coordinator) -> WKWebView {
        let host = ArtifactPageHost(forms: onForm != nil)
        c.host = host
        c.pageID = pageID
        wire(host)
        host.load(html, look: look)
        onHost(host)
        return host.webView
    }

    @MainActor private func update(_ c: Coordinator) {
        guard let host = c.host else { return }
        wire(host)
        host.show(look)
        guard c.pageID != pageID else { return }
        c.pageID = pageID
        host.replace(html, look: look)
    }

    @MainActor private func wire(_ host: ArtifactPageHost) {
        #if os(iOS)
        host.inset(UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0))
        #endif
        host.onShown = onShown
        host.onFailed = onFailed
        host.onLink = onLink
        host.onForm = onForm
        host.onGround = onGround
        host.webView.setAccessibilityLabel(label)
    }
}

extension ArtifactPageHost {
    /// Waits until a page that is loaded is also painted: what stands in for it can leave. A busy device paints it
    /// well after the load. 1.5 s at most, for a page that never draws.
    func painted() async {
        let web = webView!
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var answered = false
            func answer() {
                guard !answered else { return }
                answered = true
                done.resume()
            }
            // The system takes this picture after the next frame of the page is on screen.
            let corner = WKSnapshotConfiguration()
            corner.rect = CGRect(x: 0, y: 0, width: 1, height: 1)
            web.takeSnapshot(with: corner) { _, _ in answer() }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1_500))
                answer()
            }
        }
    }

    /// A new version in the same place: the old page stays in view until the new one is drawn, and
    /// the reader keeps the place they had.
    func replace(_ html: String, look: ArtifactLook) {
        let web = webView!
        endReplace() // two versions close together: the first cover leaves
        #if os(iOS)
        let offset = web.scrollView.contentOffset
        let cover = web.snapshotView(afterScreenUpdates: false)
        if let cover {
            cover.frame = web.bounds
            cover.accessibilityElementsHidden = true // VoiceOver stays with the page
            web.addSubview(cover)
        }
        replaced = { // on screen: the content has its size, and the page its colors
            let s = web.scrollView
            let end = max(-s.adjustedContentInset.top, s.contentSize.height + s.adjustedContentInset.bottom - s.bounds.height)
            s.contentOffset = CGPoint(x: 0, y: min(offset.y, end))
            UIView.animate(withDuration: 0.18, animations: { cover?.alpha = 0 }, completion: { _ in cover?.removeFromSuperview() })
        }
        load(html, look: look)
        #else
        web.evaluateJavaScript("window.scrollY") { value, _ in
            let y = (value as? NSNumber)?.doubleValue ?? 0
            self.replaced = {
                if y > 0 { web.evaluateJavaScript("window.scrollTo(0,\(y))") }
            }
            self.load(html, look: look)
        }
        #endif
    }
}

#if os(iOS)
extension ArtifactPageView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { make(context.coordinator) }
    func updateUIView(_: WKWebView, context: Context) { update(context.coordinator) }
}

private extension WKWebView {
    func setAccessibilityLabel(_ s: String) { accessibilityLabel = s }
}
#else
extension ArtifactPageView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { make(context.coordinator) }
    func updateNSView(_: WKWebView, context: Context) { update(context.coordinator) }
}
#endif
