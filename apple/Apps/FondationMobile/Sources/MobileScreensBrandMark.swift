import SwiftUI
import UIKit

// [ios-screens] T3 iOS components/BrandMark.tsx : icône de l'app (rayon 10 compact, 14 sinon), nom en gras,
// pastille d'étape (ex. BETA), et en mode non compact la ligne "Mobile control surface for your live coding
// environments". T3 l'affiche compact sur l'écran de chargement (LoadingScreen.tsx) et en entier dans son
// catalogue de composants (ComponentCatalogScreen) ; Fondation montre la forme entière sur la route
// FONDATION_SCREEN=brandmark (MobileScreensRouter.swift).

struct MobileScreensBrandMark: View {
    var compact = false
    var stageLabel: String? = MobileScreensBrandMark.defaultStage

    /// T3 : libellé d'étape tiré du canal de l'app (Debug = "Dev").
    static var defaultStage: String? {
        #if DEBUG
        return "Dev"
        #else
        return nil
        #endif
    }

    private static let appIcon: UIImage? = {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String], let name = files.last else { return nil }
        return UIImage(named: name)
    }()

    var body: some View {
        let size: CGFloat = compact ? 40 : 52
        HStack(spacing: 12) {
            Group {
                if let icon = Self.appIcon {
                    Image(uiImage: icon).resizable().scaledToFill()
                } else {
                    Image(systemName: "building.columns.fill").font(.system(size: size * 0.45)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(T3M.primary)
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: compact ? 10 : 14, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Fondation").font(.system(size: 18, weight: .bold)).tracking(-0.4).foregroundStyle(T3M.fg)
                    if let stageLabel {
                        Text(stageLabel.uppercased()).font(.system(size: 9, weight: .bold)).tracking(1.1)
                            .foregroundStyle(T3M.muted)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(T3M.fg.opacity(0.08), in: Capsule())
                    }
                }
                if !compact {
                    Text("Mobile control surface for your live coding environments")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(T3M.muted)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Catalogue (T3 ComponentCatalogScreen, section BrandMark) : formes entière et compacte.
struct MobileScreensBrandMarkCatalog: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                MobileScreensBrandMark()
                MobileScreensBrandMark(compact: true)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(T3M.screen.ignoresSafeArea())
        .navigationTitle("Brand mark")
        .navigationBarTitleDisplayMode(.inline)
    }
}
