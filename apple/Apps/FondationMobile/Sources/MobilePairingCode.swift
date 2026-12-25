import FondationKit
import SwiftUI

/// The code to check on the Mac: in the pairing steps, and in the sheet below.
struct PairingCodeView: View {
    let code: String

    var body: some View {
        VStack(spacing: 10) {
            Text("Approve on your Mac").font(.headline)
            Text(code).font(.largeTitle.weight(.semibold).monospaced()).tracking(8)
                .minimumScaleFactor(0.5).lineLimit(1)
                .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
                .accessibilityIdentifier("fd.pair.approvalCode")
            Text("The same code shows on your Mac.").font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}

/// A pairing link opened outside the pairing steps, with "Require approval for new devices" on the
/// Mac: a small sheet with the code. Closing it does not stop the pairing.
private struct PairingApprovalSheet: ViewModifier {
    let store: FondationStoreViewModel
    /// Another sheet of this screen is up; it shows the code itself or closes first.
    let blocked: Bool
    @State private var closedCode: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        let code = store.pairingApprovalCode
        content.sheet(isPresented: Binding(get: { code != nil && code != closedCode && !blocked },
                                           set: { if !$0 { closedCode = code } })) {
            NavigationStack {
                ScrollView {
                    if let code { PairingCodeView(code: code).padding(.horizontal, 24).padding(.top, 8) }
                }
                .scrollBounceBehavior(.basedOnSize)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { closedCode = code } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                    }
                }
            }
            .presentationDetents(typeSize.isAccessibilitySize ? [.medium] : [.height(230)])
        }
    }
}

extension View {
    func pairingApprovalSheet(store: FondationStoreViewModel, blocked: Bool) -> some View {
        modifier(PairingApprovalSheet(store: store, blocked: blocked))
    }
}
