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

    /// A bots error JSON shows its `error` text, never the raw body.
    @Test func botsErrorJsonShowsItsText() {
        #expect(message(409, #"{"error":"This thread is working.","code":"busy"}"#) == "This thread is working.")
        #expect(message(401, #"{"error":"  Needs the API token.\n","code":"local_token_required"}"#) == "Needs the API token.")
        #expect(message(400, #"{"error":"Bad request"}"#) == "Bad request")
        #expect(message(400, #"{"error":"","code":"x"}"#) == "An error occurred.")
    }

    /// The room refusal is decided on its code: the daemon's text plays no part.
    @Test func roomReadOnlyIsDecidedOnTheCode() {
        #expect(message(409, #"{"error":"whatever the daemon says","code":"room_read_only"}"#) == BotRoom.readOnlyMessage)
        #expect(message(409, #"{"error":"The team room is read-only","code":"other"}"#) == "The team room is read-only")
    }

    /// Any other JSON never shows raw: its `error` string if it has one, else the generic text.
    @Test func otherJsonNeverShowsRaw() {
        #expect(message(422, #"{"error":"x","code":5}"#) == "x")
        #expect(message(422, #"{"message":"nope"}"#) == "An error occurred.")
        #expect(message(422, #"{"error":{"detail":"nope"}}"#) == "An error occurred.")
        #expect(message(422, #"["nope"]"#) == "An error occurred.")
    }
}
