import AppKit
import PDFKit
import WebKit

// fondation-report-pdf <in.html> <out.pdf>
// Loads the report in an offscreen WKWebView 595 pt wide (A4), cuts it into 842 pt pages with
// `createPDF(configuration:)` and writes them as one PDF. Exit 0 on success, 1 on a render
// error, 2 on bad arguments, 3 after 60 s.

let pageWidth: CGFloat = 595
let pageHeight: CGFloat = 842

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: fondation-report-pdf <in.html> <out.pdf>\n".utf8))
    exit(2)
}
let input = URL(fileURLWithPath: args[1]).standardizedFileURL
let output = URL(fileURLWithPath: args[2]).standardizedFileURL

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

@MainActor
final class Renderer: NSObject, WKNavigationDelegate {
    let web: WKWebView
    let document = PDFDocument()

    override init() {
        let config = WKWebViewConfiguration()
        config.suppressesIncrementalRendering = true
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: pageWidth, height: pageHeight), configuration: config)
        super.init()
        web.navigationDelegate = self
    }

    func start() {
        web.loadFileURL(input, allowingReadAccessTo: input.deletingLastPathComponent())
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { self.measure() }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail("load failed: \(error.localizedDescription)")
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail("load failed: \(error.localizedDescription)")
    }

    func measure() {
        web.evaluateJavaScript("Math.ceil(document.documentElement.scrollHeight)") { value, _ in
            MainActor.assumeIsolated {
                let height = max(pageHeight, CGFloat((value as? NSNumber)?.doubleValue ?? Double(pageHeight)))
                self.web.frame = NSRect(x: 0, y: 0, width: pageWidth, height: height)
                let pages = max(1, Int((height / pageHeight).rounded(.up)))
                // Let the resized view lay out before printing.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    MainActor.assumeIsolated { self.render(page: 0, of: pages) }
                }
            }
        }
    }

    func render(page: Int, of pages: Int) {
        if page == pages {
            guard document.write(to: output) else { fail("could not write \(output.path)") }
            exit(0)
        }
        let config = WKPDFConfiguration()
        config.rect = CGRect(x: 0, y: CGFloat(page) * pageHeight, width: pageWidth, height: pageHeight)
        web.createPDF(configuration: config) { result in
            MainActor.assumeIsolated {
                switch result {
                case .success(let data):
                    if let pdf = PDFDocument(data: data), let p = pdf.page(at: 0) {
                        self.document.insert(p, at: self.document.pageCount)
                    }
                    self.render(page: page + 1, of: pages)
                case .failure(let error):
                    fail("createPDF failed: \(error.localizedDescription)")
                }
            }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let renderer = MainActor.assumeIsolated { Renderer() }
MainActor.assumeIsolated { renderer.start() }
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { fail("timed out", code: 3) }
app.run()
