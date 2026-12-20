import FondationKit
import SwiftUI
import UIKit

/// Réglages du sélecteur de modèle iOS (Settings › Chat › Model picker), comme le Mac
/// (`Pref.modelPickerStyle`, `Pref.modelChipLabel`).
enum MobileModelPickerPrefs {
    /// "full" | "minimal"
    static let style = "fondation.mobile.modelPicker"
    /// "full" | "compact" | "icon" ; vide = défaut de l'appareil.
    static let chipLabel = "fondation.mobile.modelChipLabel"

    /// Défaut de la puce : complète sur iPad, compacte sur iPhone (place réduite sous le pouce).
    static var deviceDefaultChipLabel: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "full" : "compact"
    }

    static func resolvedChipLabel(_ raw: String) -> String { raw.isEmpty ? deviceDefaultChipLabel : raw }
}

/// Petit point d'effort de la puce "Icon only" : plus l'effort est haut, plus il est plein.
struct MobileEffortDot: View {
    let effort: String
    var size: CGFloat = 7

    private var level: Double {
        switch effort {
        case "low": 0.3
        case "high": 0.7
        case "xhigh": 0.85
        case "max": 1
        default: 0.5
        }
    }

    var body: some View {
        Circle()
            .fill(FStyle.hex(0x346BF1).opacity(level))
            .frame(width: size, height: size)
            .overlay(Circle().stroke(MStyle.screen, lineWidth: 1.5))
            .accessibilityHidden(true)
    }
}
