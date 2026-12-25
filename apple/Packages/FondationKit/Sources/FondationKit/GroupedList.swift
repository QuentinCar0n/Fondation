import SwiftUI

public extension FStyle {
    /// Cards of the iPhone's pages and sheets, on `canvas`: the same pair as Settings.
    static func groupedCard(_ s: ColorScheme) -> Color { themed(s, \.groupedCard) ?? (s == .dark ? hex(0x1A1B1B) : hex(0xF2F2F3)) }
}

#if os(iOS)
/// The one surface of a grouped page or sheet on iOS: `canvas` behind, `groupedCard` for the cards.
/// A plain inset grouped `List` or `Form` draws the reverse (grey page, white cards).
public struct FGroupedList<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    private let content: Content

    public init(@ViewBuilder content: () -> Content) { self.content = content() }

    public var body: some View {
        List {
            // A row with its own background keeps it.
            Group { content }.listRowBackground(FStyle.groupedCard(scheme))
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(FStyle.canvas(scheme).ignoresSafeArea())
    }
}
#endif
