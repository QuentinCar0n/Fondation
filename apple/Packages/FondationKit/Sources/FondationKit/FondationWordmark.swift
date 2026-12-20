import SwiftUI

/// Two-tone "Fondation Ultra" wordmark: "Fondation" in the strong text color, "Ultra" in the theme
/// accent. The app shows this text instead of its icon wherever it presents itself (sidebar title,
/// empty states, new chat home). Colors follow the active theme and the color scheme.
public struct FondationWordmark: View {
    @Environment(\.colorScheme) private var scheme
    private let size: CGFloat
    private let weight: Font.Weight
    private let ultra: Bool
    private let decorative: Bool

    /// `decorative`: hidden from accessibility at the source (a hidden modifier on the caller left
    /// the inner labelled element in the tree; XCUITest audit, E2E G3).
    public init(size: CGFloat, weight: Font.Weight = .semibold, ultra: Bool = true, decorative: Bool = false) {
        self.size = size
        self.weight = weight
        self.ultra = ultra
        self.decorative = decorative
    }

    public var body: some View {
        (Text("Fondation").font(.system(size: size, weight: weight)).foregroundStyle(FStyle.textStrong(scheme))
         + Text(ultra ? " Ultra" : "").font(.system(size: size, weight: weight)).foregroundStyle(FStyle.accent(scheme)))
            // Same optical tracking as the 14 pt sidebar title (-0.3), scaled with the size.
            .kerning(-0.3 * max(1, size / 14))
            .lineLimit(1)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ultra ? "Fondation Ultra" : "Fondation")
            .accessibilityHidden(decorative)
    }
}
