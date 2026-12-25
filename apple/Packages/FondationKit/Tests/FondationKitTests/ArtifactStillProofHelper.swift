#if os(macOS)
import AppKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FondationKit

/// Draws pages with the app's own renderer, for the eye. Off unless FONDATION_ARTIFACT_PROOF names a
/// folder: it needs a window server and WebKit.
@MainActor
struct ArtifactStillProofHelper {
    nonisolated private static let folder = ProcessInfo.processInfo.environment["FONDATION_ARTIFACT_PROOF"]
    private static let web: URL = {
        var u = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { u.deleteLastPathComponent() }
        return u.appendingPathComponent("crates/fondation-remote/src/artifacts/web")
    }()

    /// As `compose.rs` dresses a page.
    static func page(_ body: String) throws -> String {
        func file(_ n: String) throws -> String { try String(contentsOf: web.appendingPathComponent(n), encoding: .utf8) }
        return try "<!doctype html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1,viewport-fit=cover\">"
            + "<style>" + file("tokens.css") + file("base.css") + file("blocks.css") + "</style><script>" + file("runtime.js") + file("blocks.js") + "</script>" + body
    }

    static let chart = """
    <figure class="fd-chart" data-type="bar" data-labels="Mon,Tue,Wed,Thu,Fri,Sat,Sun" data-values="42,38,51,0,64,20,33" data-unit="min" data-goal="45"><figcaption>Focus per day</figcaption></figure>
    <table class="fd-table"><caption>Runs</caption><thead><tr><th>Branch</th><th class="fd-num">Time</th></tr></thead><tbody><tr><td>main</td><td class="fd-num">4:12</td></tr></tbody></table>
    """

    private func save(_ image: CGImage, _ name: String) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        try #require(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: Self.folder!).appendingPathComponent(name))
    }

    @Test(.enabled(if: folder != nil)) func pagesDrawOutOfSight() async throws {
        _ = NSApplication.shared
        let html = try Self.page(Self.chart)
        for (scheme, scale) in [(ColorScheme.light, 1.0), (.dark, 1.0), (.light, 3.1)] {
            let look = ArtifactLook.now(scheme, textScale: scale)
            let start = Date()
            let image = try #require(await ArtifactStill.draw(ArtifactPictureRequest(artifact: "art_1", version: 1, html: html,
                size: CGSize(width: 361, height: 217), scale: 3, look: look)))
            print("drawn in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
            try save(image, "still-\(scheme)-\(scale).png")
        }
        let pdf = try #require(await ArtifactExport.pdf(html))
        try pdf.write(to: URL(fileURLWithPath: Self.folder!).appendingPathComponent("export.pdf"))
        try save(try #require(await ArtifactExport.picture(html, look: .now(.dark, textScale: 1), width: 390, scale: 2)), "export-dark.png")
    }
}
#endif
