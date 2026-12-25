import SwiftUI

/// A symbol in the wash of its hue: a circle, or a tile when `cornerRadius` is set. The symbol follows
/// the text size and stops before it leaves the shape (#21).
public struct DataSymbolTile: View {
    let symbol: String
    let hue: DataHue
    let style: Font.TextStyle
    let weight: Font.Weight
    let side: CGFloat
    let cornerRadius: CGFloat?
    @Environment(\.colorScheme) private var scheme

    public init(_ symbol: String, hue: DataHue, style: Font.TextStyle, weight: Font.Weight = .semibold, side: CGFloat,
                cornerRadius: CGFloat? = nil) {
        self.symbol = symbol
        self.hue = hue
        self.style = style
        self.weight = weight
        self.side = side
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        Image(systemName: symbol)
            .glyphFont(style, weight: weight)
            .foregroundStyle(hue.ink(scheme))
            .frame(width: side, height: side)
            .background(hue.wash(scheme), in: shape)
    }

    private var shape: AnyShape {
        if let cornerRadius { AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)) } else { AnyShape(Circle()) }
    }
}
