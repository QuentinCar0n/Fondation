import SwiftUI

/// The quoted answer above the field stays with its chat, as the text of the field does (#16): it is there
/// again when the person comes back. Kept while the app runs.
struct MobileQuoteKeeper: ViewModifier {
    struct Quote: Equatable { var text: String?; var start: Int?; var comment = "" }
    @MainActor private static var kept: [String: Quote] = [:]

    /// MobileVoiceKey of the composer.
    let key: String
    @Binding var text: String?
    @Binding var start: Int?
    @Binding var comment: String

    func body(content: Content) -> some View {
        content
            .onChange(of: Quote(text: text, start: start, comment: comment)) { _, q in Self.kept[key] = q.text == nil ? nil : q }
            .onChange(of: key, initial: true) { _, key in
                let q = Self.kept[key] ?? Quote()
                (text, start, comment) = (q.text, q.start, q.comment)
            }
    }
}
