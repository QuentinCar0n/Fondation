import SwiftUI
import Testing
@testable import FondationKit

/// The previewer registry chooses what the Files panel's former `if` chain chose
/// (`FilesExplorerView.filePreview` before plan task 3.8), in rendered mode.
@MainActor
struct FilePreviewerRegistryTests {
    /// The old dispatch, copied from the code before the registry (file data loaded).
    static func legacy(_ path: String, binary: Bool) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        if ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tif", "tiff", "ico"].contains(ext) { return "image" }
        if path.lowercased().hasSuffix(".pdf") { return "pdf" }
        if DocumentPreviewKind.of(path) != nil { return "document" }
        if binary { return "hex" }
        switch ext {
        case "mmd", "mermaid": return "mermaid"
        case "html", "htm": return "html"
        case "csv", "tsv": return "csv"
        default: break
        }
        if ["md", "markdown", "mdx"].contains(ext) { return "markdown" }
        return "source"
    }

    static let samples: [(String, Bool)] = [
        ("a.png", true), ("b.pdf", true), ("c.mmd", false), ("d.csv", false), ("e.xlsx", true), ("f.ipynb", false),
        ("g.sqlite", true), ("h.bin", true), ("i.JPG", true), ("j.jpeg", true), ("k.gif", true), ("l.webp", true),
        ("m.heic", true), ("n.ico", true), ("o.tiff", true), ("p.docx", true), ("q.pptx", true), ("r.epub", true),
        ("s.zip", true), ("t.tar.gz", true), ("u.tgz", true), ("v.ttf", true), ("w.db", true), ("x.html", false),
        ("y.htm", false), ("z.tsv", false), ("aa.mermaid", false), ("ab.md", false), ("ac.MDX", false), ("ad.markdown", false),
        ("ae.swift", false), ("af.rs", false), ("ag.json", false), ("ah", false), ("ai.svg", false), ("aj.html", true),
        ("ak.csv", true), ("al.md", true), ("am.txt", false), ("an.otf", true), ("ao.jar", true), ("ap.Dockerfile", false),
    ]

    @Test func registryMatchesLegacyDispatch() {
        #expect(Self.samples.count >= 40)
        let r = FilePreviewerRegistry.shared
        for (path, binary) in Self.samples {
            let chosen = r.pick(FileRef(path: path, isBinary: binary))?.id
            #expect(chosen == Self.legacy(path, binary: binary), "\(path) binary=\(binary)")
        }
    }

    struct Fake: FilePreviewer {
        let id: String
        let value: Int
        func score(for file: FileRef) -> Int { file.ext == "usdz" ? value : 0 }
        func makeView(file: FileRef, mode: FilePreviewMode) -> AnyView? { AnyView(Text(id)) }
    }

    @Test func highestScoreWinsAndTiesKeepRegistrationOrder() {
        let r = FilePreviewerRegistry()
        BuiltinPreviewers.register(in: r)
        r.register(Fake(id: "first", value: 200))
        r.register(Fake(id: "second", value: 200))
        r.register(Fake(id: "first", value: 500)) // duplicate id ignored
        #expect(r.pick(FileRef(path: "scene.usdz", isBinary: true))?.id == "first")
        #expect(r.pick(FileRef(path: "a.png", isBinary: true))?.id == "image")
        #expect(r.pick(FileRef(path: "scene.usdz", isBinary: true))?.makeView(file: FileRef(path: "x", isBinary: true), mode: .rendered) != nil)
    }
}
