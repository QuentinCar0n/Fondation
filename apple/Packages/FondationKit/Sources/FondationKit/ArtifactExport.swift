import SwiftUI
import UniformTypeIdentifiers
import WebKit

// What leaves the app from the viewer (#31): a PDF to share or save, a picture to copy. Both hold the
// whole page, drawn out of sight at a reading width.

/// The PDF of a version, made when the share sheet asks for it. Light, at the standard text size:
/// it is read outside the app.
struct ArtifactPDF: Transferable {
    let title: String
    let html: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .pdf) { try await $0.data() }
            .suggestedFileName { ArtifactExport.fileName($0.title) + ".pdf" }
    }

    func data() async throws -> Data {
        guard let data = await ArtifactExport.pdf(html) else { throw CocoaError(.fileWriteUnknown) }
        return data
    }
}

struct ArtifactPDFDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf]
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { file }
    /// What the system writes at the place the person chose.
    var file: FileWrapper { FileWrapper(regularFileWithContents: data) }
}

@MainActor
enum ArtifactExport {
    /// The tallest PDF page (200 inches), and a picture that stays easy to paste.
    private static let maxPDF: CGFloat = 14_400
    private static let maxPicture: CGFloat = 5_000

    nonisolated static func fileName(_ title: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters).union(.newlines)
        let name = title.components(separatedBy: bad).joined(separator: " ").split(separator: " ").joined(separator: " ")
        let short = String(name.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return short.isEmpty ? "Artifact" : short
    }

    static func pdf(_ html: String) async -> Data? {
        let look = ArtifactLook.now(.light, textScale: 1)
        guard let page = await tall(html, look: look, width: 600, limit: maxPDF) else { return nil }
        defer { page.webView.removeFromSuperview() }
        // The clear background of the page would be the white of the paper: its cards need their surface.
        _ = try? await page.webView.evaluateJavaScript("document.documentElement.style.background='var(--fd-page)';0")
        let c = WKPDFConfiguration()
        c.rect = page.webView.bounds
        return try? await page.webView.pdf(configuration: c)
    }

    static func picture(_ html: String, look: ArtifactLook, width: CGFloat, scale: CGFloat) async -> CGImage? {
        guard let page = await tall(html, look: look, width: width, limit: maxPicture) else { return nil }
        defer { page.webView.removeFromSuperview() }
        return await ArtifactStill.still(page, size: page.webView.bounds.size, pixelsPerPoint: scale, ground: look.page)
    }

    /// The page in a view as tall as its content.
    private static func tall(_ html: String, look: ArtifactLook, width: CGFloat, limit: CGFloat) async -> ArtifactPageHost? {
        guard let page = await ArtifactStill.open(html, look: look, size: CGSize(width: width, height: 800)) else { return nil }
        let value = try? await page.webView.evaluateJavaScript("Math.ceil(document.documentElement.getBoundingClientRect().height)")
        let height = min(max(CGFloat((value as? NSNumber)?.doubleValue ?? 800), 80), limit)
        page.webView.frame.size.height = height
        try? await Task.sleep(for: .milliseconds(200))
        return page
    }

    static func copy(_ image: CGImage) {
        #if os(iOS)
        UIPasteboard.general.image = UIImage(cgImage: image)
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([NSImage(cgImage: image, size: .zero)])
        #endif
    }
}
