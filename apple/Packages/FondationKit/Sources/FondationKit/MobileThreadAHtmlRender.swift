// [ios-threads A] Rendu HTML de l'app iOS, copié de T3 apps/mobile HtmlRenderWebView.tsx
// (ThreadHtmlRender) : rangée d'action de 32 pt avec "Open <title>" en haut à droite, cadre
// WKWebView natif ; si le document ne se charge pas (après un nouvel essai), "Page unavailable",
// et l'appui sur la zone ("Reload <title>") recharge.
#if os(iOS)
import SwiftUI
import WebKit

struct MobileHtmlRenderBlock: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let html: String
    let height: CGFloat
    @State private var failed = false
    @State private var attempt = 0
    @State private var fullScreen = false

    private var unavailable: Bool { failed || html.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                if !unavailable {
                    Button { fullScreen = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(MT3.secondaryFg(scheme))
                            .frame(width: 28, height: 28)
                            .background(MT3.cardAlt(scheme).opacity(0.8), in: Circle())
                            .overlay(Circle().stroke(MT3.border(scheme).opacity(0.6), lineWidth: 1))
                            .contentShape(Circle())
                            .accessibilityLabel("Open \(title)") // sinon VoiceOver lit le nom du symbole
                    }
                    .buttonStyle(MT3PressStyle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Open \(title)")
                    .accessibilityAddTraits(.isButton)
                }
            }
            .frame(height: 32, alignment: .top)
            Group {
                if unavailable {
                    Button {
                        failed = false
                        attempt += 1
                    } label: {
                        Text("Page unavailable")
                            .font(.system(size: 14))
                            .foregroundStyle(MT3.secondaryFg(scheme))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MT3PressStyle())
                    .accessibilityLabel("Reload \(title)")
                } else {
                    MobileHtmlRenderWebView(html: html, onLoadError: { failed = true })
                        .id(attempt)
                        .accessibilityLabel(title)
                }
            }
            .frame(height: height)
            .frame(maxWidth: .infinity)
        }
        .padding(.bottom, 8)
        .fullScreenCover(isPresented: $fullScreen) {
            VStack(spacing: 0) {
                HStack {
                    Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Spacer()
                    Button { fullScreen = false } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left").font(.system(size: 14, weight: .medium))
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Exit full screen")
                }
                .padding(.horizontal, 12)
                Divider()
                MobileHtmlRenderWebView(html: html, onLoadError: {})
            }
        }
    }
}

/// WKWebView du rendu : un échec de chargement est réessayé une fois, puis signalé (T3 `onLoadError`).
struct MobileHtmlRenderWebView: UIViewRepresentable {
    let html: String
    let onLoadError: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(html: html, onLoadError: onLoadError) }

    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView(frame: .zero)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.navigationDelegate = context.coordinator
        wv.loadHTMLString(html, baseURL: nil)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let html: String
        let onLoadError: () -> Void
        private var retried = false
        init(html: String, onLoadError: @escaping () -> Void) {
            self.html = html
            self.onLoadError = onLoadError
        }
        private func fail(_ wv: WKWebView) {
            if retried { DispatchQueue.main.async { self.onLoadError() }; return }
            retried = true
            wv.loadHTMLString(html, baseURL: nil)
        }
        func webView(_ wv: WKWebView, didFail _: WKNavigation!, withError _: Error) { fail(wv) }
        func webView(_ wv: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError _: Error) { fail(wv) }
        func webViewWebContentProcessDidTerminate(_ wv: WKWebView) { fail(wv) }
    }
}
#endif
