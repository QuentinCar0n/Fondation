import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// The sheet the daemon puts in artifact pages is made of the app's tokens. To write it again
/// after a change of FStyle or DataPalette:
/// `FONDATION_RECORD_FIXTURES=1 swift test --filter ArtifactTokens`
@Suite("Artifact tokens", .serialized)
@MainActor
struct ArtifactTokensTests {
    private static let repo = URL(filePath: #filePath)
        .deletingLastPathComponent().appending(path: "../../../../..").standardizedFileURL
    private static let sheetURL = repo.appending(path: "crates/fondation-remote/src/artifacts/web/tokens.css")

    /// The sheet carries the phone's values; the Mac pushes its own (`setThemeScript`). On the Mac,
    /// these are the tokens that differ, checked against the source of the phone's branch below.
    private static let phoneOnly = [
        "page": "light-dark(#F2F2F7,#000000)", "code": "light-dark(#F2F2F2,#191919)",
        "radius": "16px", "base": "17px",
    ]

    private func inTheme<T>(_ theme: FondationThemeID, _ body: () throws -> T) rethrows -> T {
        let store = FondationThemeStore.shared
        let before = (store.theme, store.claudeSerif, store.codexGreen)
        // The options of a theme are saved settings: another test, or an earlier run, may have changed them.
        (store.theme, store.claudeSerif, store.codexGreen) = (theme, true, false)
        defer { (store.theme, store.claudeSerif, store.codexGreen) = before }
        return try body()
    }

    private func values(_ theme: FondationThemeID) -> [(name: String, css: String)] {
        inTheme(theme) {
            ArtifactTokens.values().map { v in
                #if os(macOS)
                let color = v.css.contains("#")
                if !color || theme == .fondation, let phone = Self.phoneOnly[v.name] { return (v.name, phone) }
                #endif
                return v
            }
        }
    }

    private func sheet() -> String {
        let base = values(.fondation)
        var out = "/* Made from FStyle and DataPalette by ArtifactTokensTests.swift. Do not edit. */\n:root{\n"
        out += "--fd-text-scale:1;\n--fd-font:-apple-system,system-ui,sans-serif;\n"
        out += "--fd-number:ui-rounded,\"SF Pro Rounded\",system-ui,sans-serif;\n--fd-mono:ui-monospace,Menlo,monospace;\n"
        for v in base { out += "--fd-\(v.name):\(v.css);\n" }
        out += "}\n"
        for theme in FondationThemeID.allCases where theme != .fondation {
            out += ":root[data-fd-theme=\(theme.rawValue)]{\n"
            for (v, b) in zip(values(theme), base) where v.css != b.css { out += "--fd-\(v.name):\(v.css);\n" }
            out += "}\n"
        }
        return out
    }

    @Test func theSheetOfTheDaemonIsTheAppsOwnTokens() throws {
        let want = sheet()
        if ProcessInfo.processInfo.environment["FONDATION_RECORD_FIXTURES"] == "1" {
            try want.write(to: Self.sheetURL, atomically: true, encoding: .utf8)
        }
        let have = try String(contentsOf: Self.sheetURL, encoding: .utf8)
        #expect(have == want, "tokens.css and FStyle or DataPalette differ: record it again")
    }

    #if os(macOS)
    /// The phone's branch does not compile here: its source must still say what the sheet says.
    @Test func thePhoneValuesOfTheSheetAreThoseOfTheSource() throws {
        let kit = Self.repo.appending(path: "apple/Packages/FondationKit/Sources/FondationKit")
        func source(_ path: String) throws -> String { try String(contentsOf: kit.appending(path: path), encoding: .utf8) }
        #expect(try source("DataVisuals/DataPalette.swift").contains("return s == .dark ? 0x000000 : 0xF2F2F7"))
        #expect(try source("FStyle.swift").contains("static let code: UInt32 = 0x191919"))
        #expect(try source("DataVisuals/DataStyle.swift").contains("static let cardRadius: CGFloat = 16"))
        #expect(try source("ArtifactTokens.swift").contains("static let baseTextSize = 17"))
    }
    #endif

    @Test func textAndMarksReadInEveryTheme() {
        for theme in FondationThemeID.allCases {
            inTheme(theme) {
                for s in [ColorScheme.light, .dark] {
                    let card = DataSurface.cardHex(s), page = DataSurface.pageHex(s), inset = DataSurface.insetHex(s)
                    for ground in [card, page, inset] {
                        #expect(AccentMath.contrast(ArtifactTokens.linkHex(s), ground) >= 4.5, "link \(theme) \(s)")
                        #expect(AccentMath.contrast(ArtifactTokens.secondaryHex(s), ground) >= 4.5, "ink-2 \(theme) \(s)")
                    }
                    for hue in ArtifactTokens.hues {
                        #expect(AccentMath.contrast(hue.markHex(s), card) >= 3, "\(hue) \(theme) \(s)")
                        #expect(AccentMath.contrast(hue.inkHex(s), card) >= 4.5, "\(hue) ink \(theme) \(s)")
                    }
                }
            }
        }
    }

    @Test func anOpenPageReceivesTheAppearanceThemeAndTextSize() {
        let js = inTheme(.claude) { ArtifactTokens.setThemeScript(.dark, textScale: 1.35) }
        #expect(js.hasPrefix("window.fondation&&window.fondation.setTheme({"))
        #expect(js.contains("\"mode\":\"dark\"") && js.contains("\"theme\":\"claude\"") && js.contains("\"textScale\":1.35"))
        #expect(js.contains("\"--fd-page\":\"light-dark("))
    }
}
