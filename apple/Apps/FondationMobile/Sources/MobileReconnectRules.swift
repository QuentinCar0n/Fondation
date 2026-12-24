import FondationKit
import Foundation
import SwiftUI

// What a page and the app do while the Mac does not answer (issue #8).

enum MobileReconnectRules {
    /// A page shows its "not connected" message only when it has nothing to show. What is loaded
    /// stays on screen, with the connection chip under the header.
    static func replacesPage(connected: Bool, loaded: Bool) -> Bool { !connected && !loaded }

    /// The Mac in use was paired directly (its own address): the account's machines never take its
    /// place while it does not answer. The machines of the account all have a loopback address.
    @MainActor static func keepsMachineInUse(url: URL, saved: [String]) -> Bool {
        guard let host = url.host(), !["127.0.0.1", "localhost", "::1"].contains(host) else { return false }
        return saved.contains { MobileThreadBRouteState.same($0, url.absoluteString) }
    }
}

/// Whether a page of settings was reached with the Mac on: from then on its form stays through a cut.
private struct MobileKeepsPageOnceReached: ViewModifier {
    let store: FondationStoreViewModel
    @Binding var reached: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: store.isConnected, initial: true) { _, on in if on { reached = true } }
            .mobileConnectionStatus(store, visible: reached)
    }
}

extension View {
    /// Keeps a form on screen through a cut: `reached` turns on with the first connection.
    func mobileKeepsPage(_ store: FondationStoreViewModel, reached: Binding<Bool>) -> some View {
        modifier(MobileKeepsPageOnceReached(store: store, reached: reached))
    }
}
