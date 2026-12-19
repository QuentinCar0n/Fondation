import SwiftUI

/// The Files panel's own previewers, with the same formats and the same precedence as before
/// the registry: image, PDF, documents (xlsx, docx, zip...), then for text files Mermaid, HTML
/// and CSV, Markdown, plain source; a binary file without a reader shows its bytes. The panel
/// draws each of them itself (`FilesExplorerView.filePreview`), keyed by `id`.
public enum BuiltinPreviewers {
    public static let image = "image", pdf = "pdf", document = "document", hex = "hex"
    public static let mermaid = "mermaid", html = "html", csv = "csv", markdown = "markdown", source = "source"

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tif", "tiff", "ico"]

    public static func isImage(_ path: String) -> Bool { imageExtensions.contains((path as NSString).pathExtension.lowercased()) }
    public static func isPDF(_ path: String) -> Bool { path.lowercased().hasSuffix(".pdf") }
    public static func isMarkdown(_ path: String) -> Bool { ["md", "markdown", "mdx"].contains((path as NSString).pathExtension.lowercased()) }

    /// Rendered kinds of a text file that also has a source view.
    public static func richId(_ path: String) -> String? {
        switch (path as NSString).pathExtension.lowercased() {
        case "mmd", "mermaid": mermaid
        case "html", "htm": html
        case "csv", "tsv": csv
        default: nil
        }
    }

    struct Rule: FilePreviewer {
        let id: String
        let rule: @Sendable (FileRef) -> Int
        func score(for file: FileRef) -> Int { rule(file) }
    }

    /// Scores keep the old `if` chain's order: a higher rule wins.
    @MainActor static func register(in r: FilePreviewerRegistry) {
        r.register(Rule(id: image) { isImage($0.path) ? 100 : 0 })
        r.register(Rule(id: pdf) { isPDF($0.path) ? 90 : 0 })
        r.register(Rule(id: document) { DocumentPreviewKind.of($0.path) != nil ? 80 : 0 })
        r.register(Rule(id: hex) { $0.isBinary ? 70 : 0 })
        r.register(Rule(id: mermaid) { richId($0.path) == mermaid ? 60 : 0 })
        r.register(Rule(id: html) { richId($0.path) == html ? 60 : 0 })
        r.register(Rule(id: csv) { richId($0.path) == csv ? 60 : 0 })
        r.register(Rule(id: markdown) { isMarkdown($0.path) ? 50 : 0 })
        r.register(Rule(id: source) { _ in 1 })
    }
}
