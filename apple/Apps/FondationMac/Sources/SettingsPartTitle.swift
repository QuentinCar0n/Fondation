import FondationKit
import SwiftUI

/// Title of a part of a page that holds several groups: a line, then the name, one step above the
/// group titles.
struct SPartTitle: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(SettingsColors.hairline(scheme)).frame(height: 1)
            Text(title).settingsFont(19, .semibold).foregroundStyle(SettingsColors.strong(scheme))
                .padding(.top, 28)
                .padding(.bottom, 14)
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}
