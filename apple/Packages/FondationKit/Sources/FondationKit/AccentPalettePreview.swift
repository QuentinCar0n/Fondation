import SwiftUI

/// Miniature nette de l'app avec une palette d'accent : barre latérale avec une ligne sélectionnée,
/// bulle de message, réponse, composer et bouton d'envoi en accent. Partagée par le Mac et l'iPhone.
/// `split` montre le clair à gauche et le sombre à droite, côte à côte.
public struct AccentPalettePreview: View {
    let light: UInt32
    let dark: UInt32
    var split: Bool = true

    public init(light: UInt32, dark: UInt32, split: Bool = true) {
        self.light = light; self.dark = dark; self.split = split
    }

    public var body: some View {
        HStack(spacing: 0) {
            AccentMiniWindow(accent: light, dark: false)
            if split { AccentMiniWindow(accent: dark, dark: true) }
        }
        .accessibilityHidden(true)
    }
}

/// Une moitié de l'aperçu (une apparence).
struct AccentMiniWindow: View {
    let accent: UInt32
    let dark: Bool

    private var canvas: UInt32 { dark ? 0x0E0E10 : 0xFFFFFF }
    private var sidebar: UInt32 { dark ? 0x161618 : 0xF5F5F6 }
    private var line: UInt32 { dark ? 0x3A3A3E : 0xDCDCE0 }
    private var lineSoft: UInt32 { dark ? 0x2A2A2E : 0xE9E9EC }
    private var border: UInt32 { dark ? 0x2C2C30 : 0xE2E2E6 }

    var body: some View {
        let selection = AccentMath.mix(dark ? 0x161618 : 0xFFFFFF, accent, dark ? 0.24 : 0.14)
        let bubble = AccentMath.mix(dark ? 0x1E1E21 : 0xF1F1F3, accent, dark ? 0.10 : 0.07)
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            let side = max(18, w * 0.27)
            HStack(spacing: 0) {
                // Barre latérale : trois fils, le deuxième sélectionné.
                VStack(alignment: .leading, spacing: 4) {
                    bar(lineSoft, width: side * 0.45, height: 3).padding(.bottom, 2)
                    row(selected: false, width: side - 8)
                    row(selected: true, width: side - 8, fill: selection)
                    row(selected: false, width: side - 8)
                    Spacer(minLength: 0)
                }
                .padding(.top, 8).padding(.horizontal, 4)
                .frame(width: side, height: h, alignment: .topLeading)
                .background(FStyle.hex(sidebar))
                .overlay(alignment: .trailing) { Rectangle().fill(FStyle.hex(border)).frame(width: 1) }

                // Contenu : bulle utilisateur, réponse, composer.
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Spacer(minLength: 0)
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(FStyle.hex(bubble))
                            .frame(width: (w - side) * 0.46, height: 10)
                    }
                    bar(line, width: (w - side) * 0.70, height: 3)
                    bar(line, width: (w - side) * 0.52, height: 3)
                    HStack(spacing: 3) {
                        // Lien et pastille d'accent dans la réponse.
                        bar(accent, width: (w - side) * 0.22, height: 3)
                        bar(line, width: (w - side) * 0.28, height: 3)
                    }
                    Spacer(minLength: 0)
                    composer(width: w - side - 12)
                }
                .padding(.horizontal, 6).padding(.top, 8).padding(.bottom, 6)
                .frame(width: w - side, height: h, alignment: .topLeading)
                .background(FStyle.hex(canvas))
            }
        }
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    private func bar(_ c: UInt32, width: CGFloat, height: CGFloat) -> some View {
        Capsule().fill(FStyle.hex(c)).frame(width: max(2, width), height: height)
    }

    private func row(selected: Bool, width: CGFloat, fill: UInt32 = 0) -> some View {
        HStack(spacing: 3) {
            Circle().fill(FStyle.hex(selected ? accent : line)).frame(width: 3, height: 3)
            bar(selected ? (dark ? 0xE6E6EA : 0x2A2A2E) : line, width: width * 0.62, height: 2.5)
        }
        .padding(.horizontal, 3)
        .frame(width: width, height: 9, alignment: .leading)
        .background(selected ? RoundedRectangle(cornerRadius: 3, style: .continuous).fill(FStyle.hex(fill)) : nil)
    }

    private func composer(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            bar(lineSoft, width: width * 0.40, height: 3)
            Spacer(minLength: 0)
            Circle().fill(FStyle.hex(accent)).frame(width: 9, height: 9)
                .overlay(
                    Image(systemName: "arrow.up").font(.system(size: 5.5, weight: .bold))
                        .foregroundStyle(FStyle.hex(AccentMath.bestOn(accent)))
                )
        }
        .padding(.leading, 5).padding(.trailing, 3)
        .frame(width: width, height: 15)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(FStyle.hex(dark ? 0x18181B : 0xFFFFFF)))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(FStyle.hex(border), lineWidth: 1))
    }
}
