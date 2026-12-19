import SwiftUI

public extension View {
    /// Marker of the E2E user bench (scripts/e2e-user/CONTRACT.md): a stable `fd.*` identifier
    /// and the machine-readable value the bench reads back.
    func e2eMarker(_ id: String, value: String) -> some View {
        accessibilityIdentifier(id).accessibilityValue(value)
    }
}
