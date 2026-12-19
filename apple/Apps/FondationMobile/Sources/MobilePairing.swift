import FondationKit
import SwiftUI

// Pairing with a Mac through a link (security gap A4): `fondation://pair?...` opened from a QR
// code, the camera app or a link, and the `-FONDATION_SCREEN pair` test route. The store redeems
// the link for this device's own token (FondationKit `PairedClientAuth.swift`); a device the Mac
// removed is asked to pair again.

extension View {
    /// Handles pairing links and the "device removed" state for the whole app.
    func mobilePairingHost(store: FondationStoreViewModel) -> some View {
        modifier(MobilePairingHost(store: store))
    }
}

struct MobilePairingHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    /// `-FONDATION_SCREEN pair` opens the pairing sheet at launch (E2E bench, scenario A3).
    @State private var showPairing = UserDefaults.standard.string(forKey: "FONDATION_SCREEN") == "pair"
    @State private var removed = false
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                guard url.scheme?.lowercased() == "fondation", url.host?.lowercased() == "pair" else { return }
                pair(url.absoluteString)
            }
            .sheet(isPresented: $showPairing) {
                QRScannerSheet { uri in pair(uri) }
            }
            // "Require approval for new devices" on the Mac: the code its toast shows too.
            .overlay(alignment: .top) { PairingApprovalBanner(store: store) }
            .onChange(of: store.pairingNotice) { _, notice in
                removed = notice == FondationStoreViewModel.deviceRemovedMessage
            }
            .alert("Pair this device again", isPresented: $removed) {
                Button("Pair again") { showPairing = true }
                Button("Not now", role: .cancel) {}
            } message: {
                Text(FondationStoreViewModel.deviceRemovedMessage)
            }
            .alert("Pairing failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
    }

    private func pair(_ uri: String) {
        guard let link = PairingLink.parse(uri) else {
            failure = "This pairing link is incomplete. Copy the whole link from the Mac, or scan its QR code."
            return
        }
        Task {
            if await store.pair(with: link) {
                MobileEnvironmentStore.shared.syncCurrent(url: link.endpoint, label: nil)
                await MobileThreadB2Scopes.shared.load(link.endpoint, force: true)
                // A thread restored at launch (NAV-7) belongs to the Mac used before: left on top, it
                // read "<Mac> is paused in Fondation" and hid the new Mac's chats. Show the list.
                NotificationCenter.default.post(name: .mobilePairedMac, object: nil)
            } else {
                failure = store.pairingNotice
            }
        }
    }
}

/// The approval code banner. Full-screen covers (the Welcome screen of an unpaired iPhone) hide the
/// root overlay, so they show this banner themselves.
struct PairingApprovalBanner: View {
    let store: FondationStoreViewModel

    var body: some View {
        if let code = store.pairingApprovalCode {
            Text("Approve this device on your Mac. It shows the code \(code).")
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 16).padding(.top, 8)
                .accessibilityIdentifier("fd.pair.approvalCode")
        }
    }
}

extension Notification.Name {
    /// A pairing link was redeemed: the Chats stack goes back to the chat list (MobileNativeRoot).
    static let mobilePairedMac = Notification.Name("fondation.mobile.pairedMac")
}
