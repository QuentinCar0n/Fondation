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

    @Test func aMenuIsAsTallAsATextField() async throws {
        _ = NSApplication.shared
        let page = try ArtifactStillProofHelper.page("""
        <form class="fd-form"><label>City<input name="city" value="Lisbon"></label>\
        <label>Nights<select name="nights"><option>2</option></select></label></form>
        """)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 420, height: 300)), loaded = Loaded()
        web.navigationDelegate = loaded
        await withCheckedContinuation { loaded.done = $0; web.loadHTMLString(page, baseURL: nil) }
        let heights = try await web.evaluateJavaScript(
            "[...document.querySelectorAll('input,select')].map(e => e.getBoundingClientRect().height)") as? [Double]
        let found = try #require(heights)
        #expect(found.count == 2)
        #expect(found.allSatisfy { $0 >= 44 && $0 == found[0] }, "\(found)")
    }
}
#endif
