#if os(macOS)
import AppKit
import Testing
import WebKit
@testable import FondationKit

/// The fields of a form in a page have one height (#32). WebKit on the Mac gives its own select 25 pt,
/// whatever the style sheet asks for, and the menu looked like a line cut under the text field.
@MainActor
struct ArtifactFormFieldTests {
    private final class Loaded: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_: WKWebView, didFinish _: WKNavigation!) { done?.resume(); done = nil }
    }

    /// `width` is the one of the page, `scale` its text size (1 is the standard one).
    private func form(width: CGFloat, scale: Double = 1) async throws -> WKWebView {
        _ = NSApplication.shared
        // The button shows only where the app can take the answers.
        let page = try ArtifactStillProofHelper.page("""
        <script>window.fondationArtifact={postMessage(){}}</script>\
        <form class="fd-form"><label>City<input name="city" value="Lisbon"></label>\
        <label>Nights<select name="nights"><option>2</option></select></label>\
        <button>Use these answers</button></form>
        """)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 800)), loaded = Loaded()
        web.navigationDelegate = loaded
        await withCheckedContinuation { loaded.done = $0; web.loadHTMLString(page, baseURL: nil) }
        // The sheet of the daemon has the size of the phone's text: only the scale changes here.
        _ = try await web.evaluateJavaScript("window.fondation.setTheme({textScale:\(scale)});0")
        return web
    }

    @Test func aMenuIsAsTallAsATextField() async throws {
        let web = try await form(width: 420)
        let heights = try await web.evaluateJavaScript(
            "[...document.querySelectorAll('input,select')].map(e => e.getBoundingClientRect().height)") as? [Double]
        let found = try #require(heights)
        #expect(found.count == 2)
        #expect(found.allSatisfy { $0 >= 44 && $0 == found[0] }, "\(found)")
    }

    /// 53 pt is the largest text of an iPhone, 320 pt its narrowest page.
    @Test func aFormStaysInThePageAtTheLargestText() async throws {
        let web = try await form(width: 320, scale: 53 / 17)
        let found = try await web.evaluateJavaScript("""
        [document.querySelector('button').getBoundingClientRect().height, document.body.scrollWidth,
         parseFloat(getComputedStyle(document.querySelector('select')).backgroundSize)]
        """) as? [Double]
        let (button, width, arrow) = try #require(found.flatMap { $0.count == 3 ? ($0[0], $0[1], $0[2]) : nil })
        #expect(button > 44, "the button shows")
        #expect(width <= 320, "\(width)")
        #expect(arrow > 15, "the arrow of the menu grows with the text: \(arrow)")
    }
}
#endif
