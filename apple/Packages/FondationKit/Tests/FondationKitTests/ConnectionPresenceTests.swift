import Foundation
import Testing
@testable import FondationKit

/// The one iOS connection model (design review IOS-1): delays, transitions, words.
struct ConnectionPresenceTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func calmWhileConnected() {
        var p = ConnectionPresence()
        p.update(connected: true, deviceOnline: true, now: t0)
        #expect(p.level(at: t0.addingTimeInterval(100)) == .calm)
        #expect(p.title(at: t0, machine: "MacBook Pro") == nil)
        #expect(p.nextChange(after: t0) == nil)
    }

    @Test func delaysAreThreeAndTwentySeconds() {
        #expect(ConnectionPresence.graceSeconds == 3)
        #expect(ConnectionPresence.offlineAfterSeconds == 20)
    }

    @Test func shortDropStaysCalm() {
        var p = ConnectionPresence()
        p.update(connected: true, deviceOnline: true, now: t0)
        p.update(connected: false, deviceOnline: true, now: t0)
        #expect(p.level(at: t0.addingTimeInterval(2.9)) == .calm)
        p.update(connected: true, deviceOnline: true, now: t0.addingTimeInterval(2.5))
        #expect(p.level(at: t0.addingTimeInterval(10)) == .calm)
        #expect(p.downSince == nil)
    }

    @Test func calmThenReconnectingThenOffline() {
        var p = ConnectionPresence()
        p.update(connected: true, deviceOnline: true, now: t0)
        p.update(connected: false, deviceOnline: true, now: t0)
        #expect(p.level(at: t0.addingTimeInterval(1)) == .calm)
        #expect(p.level(at: t0.addingTimeInterval(3)) == .reconnecting)
        #expect(p.level(at: t0.addingTimeInterval(19.9)) == .reconnecting)
        #expect(p.level(at: t0.addingTimeInterval(20)) == .offline)
        #expect(p.title(at: t0.addingTimeInterval(5), machine: "MacBook Pro") == "Reconnecting to MacBook Pro")
        #expect(p.title(at: t0.addingTimeInterval(25), machine: "MacBook Pro") == "MacBook Pro is offline")
    }

    @Test func repeatedDownUpdatesKeepTheFirstDropTime() {
        var p = ConnectionPresence()
        p.update(connected: false, deviceOnline: true, now: t0)
        p.update(connected: false, deviceOnline: true, now: t0.addingTimeInterval(10))
        #expect(p.downSince == t0)
        #expect(p.elapsed(at: t0.addingTimeInterval(12)) == 12)
    }

    @Test func graceCountsFromTheStoreDrop() {
        var p = ConnectionPresence()
        p.update(connected: true, deviceOnline: true, now: t0)
        // The store saw the drop 2 s before the app noticed.
        p.update(connected: false, deviceOnline: true, now: t0.addingTimeInterval(2), lostAt: t0)
        #expect(p.level(at: t0.addingTimeInterval(3)) == .reconnecting)
        // A lost time in the future is clamped to now.
        var q = ConnectionPresence()
        q.update(connected: false, deviceOnline: true, now: t0, lostAt: t0.addingTimeInterval(60))
        #expect(q.downSince == t0)
    }

    @Test func deviceWithoutNetworkGoesOfflineAfterGrace() {
        var p = ConnectionPresence()
        p.update(connected: true, deviceOnline: true, now: t0)
        p.update(connected: false, deviceOnline: false, now: t0)
        #expect(p.level(at: t0.addingTimeInterval(1)) == .calm)
        #expect(p.level(at: t0.addingTimeInterval(3)) == .offline)
        #expect(p.title(at: t0.addingTimeInterval(3), machine: "Mac") == "This iPhone is offline")
        #expect(p.title(at: t0.addingTimeInterval(3), machine: "Mac", device: "iPad") == "This iPad is offline")
        // Network path down while the host still answers: nothing to say yet.
        var q = ConnectionPresence()
        q.update(connected: true, deviceOnline: false, now: t0)
        #expect(q.level(at: t0.addingTimeInterval(30)) == .calm)
    }

    @Test func firstAttemptSaysConnecting() {
        var p = ConnectionPresence()
        p.update(connected: false, deviceOnline: true, now: t0)
        #expect(p.title(at: t0.addingTimeInterval(4), machine: "Mac") == "Connecting to Mac")
        #expect(p.title(at: t0.addingTimeInterval(21), machine: "Mac") == "Mac is offline")
    }

    @Test func backOnlineResetsTheClock() {
        var p = ConnectionPresence()
        p.update(connected: false, deviceOnline: true, now: t0)
        #expect(p.level(at: t0.addingTimeInterval(30)) == .offline)
        p.update(connected: true, deviceOnline: true, now: t0.addingTimeInterval(31))
        #expect(p.level(at: t0.addingTimeInterval(31)) == .calm)
        p.update(connected: false, deviceOnline: true, now: t0.addingTimeInterval(40))
        #expect(p.level(at: t0.addingTimeInterval(41)) == .calm)
        #expect(p.level(at: t0.addingTimeInterval(43)) == .reconnecting)
    }

    @Test func nextChangeWalksTheEdges() {
        var p = ConnectionPresence()
        p.update(connected: false, deviceOnline: true, now: t0)
        #expect(p.nextChange(after: t0) == t0.addingTimeInterval(3))
        #expect(p.nextChange(after: t0.addingTimeInterval(3)) == t0.addingTimeInterval(20))
        #expect(p.nextChange(after: t0.addingTimeInterval(20)) == nil)
    }

    @Test func offlineDelayCanBeShortened() {
        var p = ConnectionPresence(offlineAfter: 5)
        p.update(connected: false, deviceOnline: true, now: t0)
        #expect(p.level(at: t0.addingTimeInterval(4)) == .reconnecting)
        #expect(p.level(at: t0.addingTimeInterval(5)) == .offline)
    }

    @Test func wordsAndClock() {
        #expect(ConnectionPresence.clock(12) == "0:12")
        #expect(ConnectionPresence.clock(75.9) == "1:15")
        #expect(ConnectionPresence.clock(-3) == "0:00")
        #expect(ConnectionPresence.shortWord(.calm) == nil)
        #expect(ConnectionPresence.shortWord(.reconnecting) == "Reconnecting")
        #expect(ConnectionPresence.shortWord(.offline) == "Offline")
        #expect(ConnectionPresence.cause(nil, deviceOnline: false).contains("offline"))
        #expect(ConnectionPresence.cause(.relayDown, deviceOnline: true) == ConnectionTrouble.relayDown.message)
    }

    @Test func machineNameIsNeverAnAddress() {
        #expect(ConnectionMachineName.display("MacBook Pro", relayName: nil) == "MacBook Pro")
        #expect(ConnectionMachineName.display("127.0.0.1", relayName: "Studio") == "Studio")
        #expect(ConnectionMachineName.display("127.0.0.1:4100", relayName: nil) == "your Mac")
        #expect(ConnectionMachineName.display("http://localhost:3773", relayName: nil) == "your Mac")
    }
}

/// One state per sent message (design review IOS-2).
struct MessageSendStateTests {
    @Test func outcomes() {
        #expect(MessageSendState.outcome(status: 200, hasAttachments: false) == .delivered)
        #expect(MessageSendState.outcome(status: 202, hasAttachments: true) == .delivered)
        #expect(MessageSendState.outcome(status: 0, hasAttachments: false) == .queue)
        #expect(MessageSendState.outcome(status: 0, hasAttachments: true) == .fail)
        #expect(MessageSendState.outcome(status: 503, hasAttachments: false) == .fail)
        #expect(MessageSendState.outcome(status: 429, hasAttachments: false) == .fail)
        #expect(MessageSendState.outcome(status: 403, hasAttachments: false) == .refuse)
        #expect(MessageSendState.outcome(status: 409, hasAttachments: true) == .refuse)
    }

    @Test func transitions() {
        #expect(MessageSendState.after(.delivered) == nil)
        #expect(MessageSendState.after(.refuse) == nil)
        #expect(MessageSendState.after(.queue) == .queued)
        #expect(MessageSendState.after(.fail) == .failed)
        #expect(MessageSendState.queued.flushesAutomatically)
        #expect(!MessageSendState.failed.flushesAutomatically)
        #expect(!MessageSendState.sending.flushesAutomatically)
    }

    @Test func sendingShowsAfterSixHundredMilliseconds() {
        let t0 = Date(timeIntervalSince1970: 0)
        #expect(!MessageSendState.showsSending(since: t0, now: t0.addingTimeInterval(0.5)))
        #expect(MessageSendState.showsSending(since: t0, now: t0.addingTimeInterval(0.6)))
    }

    @Test func footnotes() {
        #expect(MessageSendState.sending.footnote == "Sending…")
        #expect(MessageSendState.queued.footnote == "Will send when connected")
        #expect(MessageSendState.failed.footnote == "Not sent · Tap to retry")
    }

    @Test func oldOutboxEntriesDecode() throws {
        let s = try JSONDecoder().decode([MessageSendState].self, from: Data(#"["queued","failed","sending"]"#.utf8))
        #expect(s == [.queued, .failed, .sending])
    }
}
