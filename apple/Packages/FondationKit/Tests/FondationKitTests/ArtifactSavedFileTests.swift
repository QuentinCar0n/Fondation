#if os(macOS)
import AppKit
import PDFKit
import Testing
@testable import FondationKit

/// "Save as PDF" (#31) without the save panel: the file it writes is the PDF of the page, whole.
@MainActor
struct ArtifactSavedFileTests {
    @Test func theSavedFileIsThePageAsAPDF() async throws {
        _ = NSApplication.shared
        let html = try ArtifactStillProofHelper.page("<section class=\"fd-card\"><h2>Focus time</h2><p>3 h 20 min today</p></section>" + ArtifactStillProofHelper.chart)
        let made = try #require(await ArtifactExport.pdf(html))
        let folder = FileManager.default.temporaryDirectory.appending(path: "artifact-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A new file, and one that the person chose to replace.
        for (name, before) in [("New", nil), ("Old", Data(repeating: 9, count: 500_000))] {
            let place = folder.appending(path: ArtifactExport.fileName(name) + ".pdf")
            try before?.write(to: place)
            try ArtifactPDFDocument(data: made).file.write(to: place, options: .atomic, originalContentsURL: nil)
            #expect(try Data(contentsOf: place) == made)
            let read = try #require(PDFDocument(url: place))
            #expect(read.pageCount == 1)
            let words = read.string ?? ""
            for text in ["Focus time", "3 h 20 min today", "Runs", "4:12"] { #expect(words.contains(text), "\(text)") }
        }
    }
}
#endif
