import SwiftUI

public extension View {
    /// A text field that grows with its lines keeps the height of the old text size until the next key:
    /// back from the largest text, the empty answer field of a request stayed several lines high (#12). A new
    /// field for a new size measures itself again. Its text is a binding, so nothing typed is lost.
    func fieldHeightFollowsTextSize() -> some View { modifier(FieldHeightFollowsTextSize()) }
}

private struct FieldHeightFollowsTextSize: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View { content.id(typeSize) }
}
