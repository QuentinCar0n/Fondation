import Foundation
import Testing
@testable import FondationMobile

/// "Signed out" instead of "<Mac> is offline": only for a Mac reached through the account.
struct SignedOutStateTests {
    private let relay = URL(string: "http://127.0.0.1:52001")!
    private let known: [String: Any] = ["http://127.0.0.1:52001": "hst_1"]

    private func state(_ url: URL? = nil, connected: Bool = false, signedIn: Bool = false, readable: Bool = true) -> Bool {
        MobilePairingState.signedOut(url: url ?? relay, connected: connected, signedIn: signedIn,
                                     accountReadable: readable, connectURLs: known)
    }

    @Test func accountMachineWithoutSessionIsSignedOut() { #expect(state()) }

    @Test func otherCausesKeepTheirOwnWords() {
        #expect(!state(signedIn: true)) // the Mac may really be offline
        #expect(!state(connected: true))
        #expect(!state(readable: false)) // Keychain locked: the session is kept
        #expect(!state(URL(string: "http://192.168.1.20:7433")!)) // paired on the local network
    }
}
