import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
@testable import FondationKit

@Suite struct ProjectIconsTests {
    @Test func generatedStyleIsStableForAName() {
        let a = ProjectIconStyle(name: "fondation-ultra")
        #expect(a == ProjectIconStyle(name: "fondation-ultra"))
        // FNV-1a 64 bits, valeur de référence : identique d'un lancement et d'une machine à l'autre.
        #expect(ProjectIconStyle.fnv1a("") == 0xcbf2_9ce4_8422_2325)
        #expect(ProjectIconStyle.fnv1a("a") == 0xaf63_dc4c_8601_ec8c)
        #expect(ProjectIconStyle.gradients.indices.contains(a.paletteIndex))
        // Douze noms ordinaires : au moins huit teintes différentes.
        let names = ["Project_Ultra", "Longevity Salon", "Soma Food", "Karla", "OnePass", "Posture", "Augura", "Jumpspace", "ViaForm", "MultiClaude", "Larkpost", "Temple"]
        #expect(Set(names.map { ProjectIconStyle(name: $0).paletteIndex }).count >= 8)
    }

    @Test func keywordsPickAFittingSymbol() {
        #expect(ProjectIconStyle.keywordSymbol("Longevity Salon") == nil)
        #expect(ProjectIconStyle.keywordSymbol("HealthCoach") == "heart.fill")
        #expect(ProjectIconStyle.keywordSymbol("my-web-site") == "globe")
        #expect(ProjectIconStyle.keywordSymbol("FondationMac") == "macwindow")
        // Mots courts comparés en entier : « apple » ne vaut pas « app », « air » ne vaut pas « ai ».
        #expect(ProjectIconStyle.keywordSymbol("airline") == nil)
        #expect(ProjectIconStyle.words("FondationMac api_server") == ["fondation", "mac", "api", "server"])
    }

    @Test func fallbackSymbolComesFromTheList() {
        let s = ProjectIconStyle(name: "Longevity Salon")
        #expect(ProjectIconStyle.fallbackSymbols.contains(s.symbol))
    }

    @Test func transparentMarginsAreTrimmed() throws {
        // 100×100 transparent, carré opaque de 60×60 au centre.
        let ctx = try #require(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 20, y: 20, width: 60, height: 60))
        let img = try #require(ctx.makeImage())
        let out = ProjectIconStore.trimTransparentMargins(img)
        #expect(out.width == 60 && out.height == 60)
        // Image pleine : inchangée.
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        let full = try #require(ctx.makeImage())
        #expect(ProjectIconStore.trimTransparentMargins(full).width == 100)
    }
}

/// Planche de contrôle (FONDATION_ICON_PROOF_DIR=<dossier>) : icônes générées à 16, 32 et 64 pt,
/// rendues à l'échelle 2 (Retina) sur fond clair et sombre. Sans la variable, le test ne fait rien.
@Suite struct ProjectIconsProofSheet {
    @MainActor @Test func writesGeneratedIconSheet() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_ICON_PROOF_DIR"] else { return }
        let names = ["Project_Ultra", "Longevity Salon", "Soma Food", "Karla", "OnePass", "Posture",
                     "HealthCoach", "my-web-site", "api-server", "MultiClaude", "Larkpost", "Temple"]
        for (label, scheme, bg) in [("dark", ColorScheme.dark, Color.black), ("light", ColorScheme.light, Color.white)] {
            let sheet = VStack(alignment: .leading, spacing: 10) {
                ForEach(names, id: \.self) { n in
                    HStack(spacing: 12) {
                        GeneratedProjectIcon(name: n, size: 16)
                        GeneratedProjectIcon(name: n, size: 32)
                        GeneratedProjectIcon(name: n, size: 64)
                        Text(n).font(.system(size: 14)).foregroundStyle(scheme == .dark ? .white : .black)
                    }
                }
            }
            .padding(16)
            .background(bg)
            .environment(\.colorScheme, scheme)
            let r = ImageRenderer(content: sheet)
            r.scale = 2
            let img = try #require(r.cgImage)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("generated-icons-\(label)@2x.png")
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, img, nil)
            #expect(CGImageDestinationFinalize(dest))
        }
    }
}
