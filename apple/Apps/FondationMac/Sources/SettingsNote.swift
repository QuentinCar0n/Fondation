import FondationKit
import SwiftUI

/// `SMuted` for an explanation: behind the info button of the page or sheet when it is long (#14).
struct SNote: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let text: String

    /// `title`: the field the text explains. Without it, the text is about the page itself.
    init(_ title: String, _ text: String) {
        self.title = title
        self.text = text
    }

    init(_ text: String) { self.init("", text) }

    var body: some View {
        PageNote(title, text).textFont(12.5)
            .foregroundStyle(FStyle.textMuted(scheme))
            .textSelection(.enabled)
    }
}
