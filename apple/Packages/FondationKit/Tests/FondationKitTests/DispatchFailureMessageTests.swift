import Foundation
import Testing
@testable import FondationKit

/// `api/dispatch` answers that are not 2xx must reach the composer: before, only 0, 5xx and 400
/// did, and a 401, 403, 404, 409 or 422 left the message looking sent.
@Suite struct DispatchFailureMessageTests {
    private func message(_ status: Int, _ body: String = "") -> String? {
        FondationStoreViewModel.dispatchFailureMessage(status: status, body: Data(body.utf8))
    }

    @Test func acceptedCommandsShowNothing() {
        #expect(message(200) == nil)
        #expect(message(202, "{}") == nil)
    }

    @Test func lostConnectionAndServerErrorsSayNotSent() {
        #expect(message(0) == "Message not sent. The connection to the host was lost.")
        #expect(message(503, "busy") == "Message not sent. The connection to the host was lost.")
    }

    @Test func everyRefusalShowsTheDaemonsReason() {
        for status in [400, 401, 403, 404, 409, 422] {
            #expect(message(status, "  This thread is working. Interrupt it first.\n")
                == "This thread is working. Interrupt it first.")
            #expect(message(status) == "An error occurred.")
        }
    }
}
