import FondationKit
import SwiftUI

/// Segmented control of the settings (2 or 3 short options): `FSegmentedPicker` on a list of values.
struct SSegmented: View {
    @Binding var value: String
    let options: [(String, String)]
    var label: String = ""

    var body: some View {
        FSegmentedPicker(label, selection: $value) {
            ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
        }
    }
}
