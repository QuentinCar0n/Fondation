import FondationKit

// [threads-B1] The outbox of the iPhone and the iPad is the one of FondationKit (MessageOutbox, #16), shared
// with the Mac. A message is written there before any network call, shows as a bubble with its send state
// (MobileThreadOutboxRows), and leaves in the background whatever screen is open (MobileShortcutsRunner).
// While a chat holds one, "Continue on another machine" says "A message is still waiting to send from this
// device. Send or discard it first." and refuses the move (ThreadHandoffSheet.tsx outboxWaiting).
// Test hook (DEBUG): FONDATION_TEST_OUTBOX_HOLD=1 keeps the outbox from sending.
typealias MobileThreadOutbox = MessageOutbox
typealias MobileThreadOutboxMessage = OutboxMessage
/// Turn options kept with a message so a retry sends it the same way.
typealias MobileOutboxTurnOptions = (effort: String?, thinking: Bool?, fastMode: Bool?, agent: String?, selects: [String: String]?)
