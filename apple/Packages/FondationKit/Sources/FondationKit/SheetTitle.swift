#if os(iOS)
import SwiftUI

/// Title of a sheet between its buttons. The system cuts it with "…" when the buttons leave too
/// little room, which the larger text sizes always do. This one takes a second line instead.
private struct SheetTitle: ViewModifier {
    let title: Text
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content
            .navigationTitle(title) // Name of the back button and of the bar.
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    title
                        .textFont(17, weight: .semibold)
                        // The bar keeps one height: its title stops growing where the system's does.
                        .dynamicTypeSize(min(typeSize, .xxLarge))
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .multilineTextAlignment(.center)
                        .frame(minHeight: 44) // Room for the second line, before the bar narrows the title.
                        .accessibilityAddTraits(.isHeader)
                }
            }
    }
}

public extension View {
    /// `navigationTitle` in the bar of a sheet, read in full at every text size.
    func sheetTitle(_ title: LocalizedStringKey) -> some View { modifier(SheetTitle(title: Text(title))) }

    @_disfavoredOverload
    func sheetTitle(_ title: String) -> some View { modifier(SheetTitle(title: Text(title))) }
}
#endif

#if DEBUG && os(iOS)
/// The sheets of the package for the bench route `sheet:<name>` of the app (scenario TS3).
public enum SheetTitleSamples {
    @MainActor @ViewBuilder
    public static func view(_ name: String) -> some View {
        switch name {
        case "mcp-sign-in":
            MobileMcpSignInSheet(server: "Google Calendar", onSignedIn: {}, onTurnedOff: {}, onMute: {})
        case "link-machine":
            if let item = linkRequest { MobileLinkRequestSheet(item: item, callbacks: TurnItemCallbacks(), onClose: {}) }
        default:
            Text("Unknown sheet \(name)")
        }
    }

    private static var linkRequest: TurnItem? {
        try? JSONDecoder().decode(TurnItem.self, from: Data("""
        {"id": "sample", "thread_id": "sample", "run_id": "sample", "ordinal": 1, "created_at_ms": 1, "updated_at_ms": 1,
         "kind": {"type": "link_request", "url": "https://build-machine.example.com"}}
        """.utf8))
    }
}
#endif
