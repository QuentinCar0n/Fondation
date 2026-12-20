import Foundation
import Testing
@testable import FondationKit

/// Tunnel decisions around iOS suspension, the LAN/relay race and lost sessions.
@Suite struct RelayLinkPolicyTests {
    typealias P = RelayLinkPolicy

    /// 20 Dec, real iPhone: 160 s in the background, the late keepalive tick replaced the
    /// expired LAN link 0.3 s before the app became active, so `resume()` saw 133 ms of silence
    /// and kept a loopback listener iOS had reclaimed. Every request was refused ("Mac is
    /// offline") while the tunnel said online. The suspension, not the silence, decides.
    @Test func aLongSuspensionRebindsTheListenerEvenWhenTheLinkLooksFresh() {
        #expect(P.rebindListenerOnResume(listenerBound: true, sinceRx: 0.133, suspendedFor: 160))
        #expect(P.rebindListenerOnResume(listenerBound: true, sinceRx: 0.133, suspendedFor: P.listenerSuspectAfterSuspension))
        // Old rule still holds: a silent link or a missing listener rebinds too.
        #expect(P.rebindListenerOnResume(listenerBound: true, sinceRx: 45, suspendedFor: 0))
        #expect(P.rebindListenerOnResume(listenerBound: false, sinceRx: 0, suspendedFor: 0))
        // A quick trip through the app switcher keeps the listener (and its open streams).
        #expect(!P.rebindListenerOnResume(listenerBound: true, sinceRx: 2, suspendedFor: 4))
    }

    /// Requests refused while the link is online repair the listener at once, then at most
    /// every `listenerRepairInterval`; a tunnel still connecting is left to finish its attempt.
    @Test func refusedRequestsRepairTheListenerSpacedOut() {
        #expect(P.repairsListener(linkOnline: true, sinceLastRepair: nil))
        #expect(!P.repairsListener(linkOnline: true, sinceLastRepair: 3))
        #expect(P.repairsListener(linkOnline: true, sinceLastRepair: P.listenerRepairInterval))
        #expect(!P.repairsListener(linkOnline: false, sinceLastRepair: nil))
    }

    @Test func lateKeepaliveIsAWake() {
        #expect(P.reason(forTickGap: 10.2, every: 10) == .keepalive)
        #expect(P.reason(forTickGap: 17, every: 10) == .keepalive)
        #expect(P.reason(forTickGap: 19, every: 10) == .wake)
        #expect(P.reason(forTickGap: 240, every: 10) == .wake)
    }

    /// The bug seen on the phone: after 4 minutes in the background the keepalive fired, saw
    /// 4 minutes of silence and dropped with "went silent" plus a backoff. A wake within the
    /// daemon's idle limit now only pings; past it, it reconnects at once (no backoff).
    @Test func directWakeNeverWaitsOnABackoff() {
        #expect(P.probe(direct: true, reason: .wake, sinceRx: 20) == .ping(deadline: P.directWakeDeadline))
        if case .reconnect = P.probe(direct: true, reason: .wake, sinceRx: 240) {} else { Issue.record("expected reconnect") }
        if case .reconnect = P.probe(direct: true, reason: .resume, sinceRx: 33) {} else { Issue.record("expected reconnect") }
        #expect(P.probe(direct: true, reason: .resume, sinceRx: 2) == .ping(deadline: 1.0))
    }

    @Test func foregroundKeepaliveStillCatchesASilentLink() {
        // Every keepalive now waits for its echo: a dead LAN path is dropped 3 s after a tick.
        #expect(P.probe(direct: true, reason: .keepalive, sinceRx: 4) == .ping(deadline: P.directKeepaliveDeadline))
        if case .reconnect = P.probe(direct: true, reason: .keepalive, sinceRx: 13) {} else { Issue.record("expected reconnect") }
    }

    /// Goal of the keepalive timings: in the foreground a dead link (relay or LAN) is noticed
    /// within 10 s, then replaced at once (the mux session resumes, nothing is lost).
    @Test func aDeadLinkIsNoticedWithinTenSeconds() {
        #expect(P.worstDetection(direct: false, every: AccountRelayTunnel.pingEvery) <= 10)
        #expect(P.worstDetection(direct: true, every: AccountRelayTunnel.directPingEvery) <= 10)
        // A tick on time is never mistaken for a wake from suspension, at either period.
        #expect(P.reason(forTickGap: AccountRelayTunnel.pingEvery + 0.5, every: AccountRelayTunnel.pingEvery) == .keepalive)
        #expect(P.reason(forTickGap: AccountRelayTunnel.directPingEvery + 0.5, every: AccountRelayTunnel.directPingEvery) == .keepalive)
        // The daemon closes silent links far later than the client pings them.
        #expect(AccountRelayTunnel.directPingEvery * 3 < P.directDaemonIdle)
        #expect(AccountRelayTunnel.pingEvery * 3 < P.relayDaemonIdle)
    }

    @Test func relayProbes() {
        #expect(P.probe(direct: false, reason: .keepalive, sinceRx: 100) == .ping(deadline: P.relayKeepaliveDeadline))
        #expect(P.probe(direct: false, reason: .resume, sinceRx: 20) == .ping(deadline: P.relayWakeDeadline))
        if case .reconnect = P.probe(direct: false, reason: .wake, sinceRx: 50) {} else { Issue.record("expected reconnect") }
    }

    @Test func aRepairableDropIsNotShownAsAnError() {
        #expect(!P.showsFailure(consecutiveFailures: 1, networkAvailable: true))
        #expect(!P.showsFailure(consecutiveFailures: 2, networkAvailable: true))
        #expect(P.showsFailure(consecutiveFailures: 3, networkAvailable: true))
        #expect(P.showsFailure(consecutiveFailures: 1, networkAvailable: false))
    }

    // MARK: Handshake gate

    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var values: [Bool] = []
        func add(_ v: Bool) { lock.lock(); values.append(v); lock.unlock() }
        var all: [Bool] { lock.lock(); defer { lock.unlock() }; return values }
    }

    @Test func gateHandsTheTurnOnAfterAFailure() async {
        let g = HandshakeGate()
        #expect(await g.acquire())
        let box = Box()
        let waiter = Task { box.add(await g.acquire()) }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(box.all.isEmpty) // waits while the first path holds the turn
        g.release(success: false)
        await waiter.value
        #expect(box.all == [true])
    }

    @Test func gateTellsTheLoserToGiveUp() async {
        let g = HandshakeGate()
        #expect(await g.acquire())
        let box = Box()
        let waiter = Task { box.add(await g.acquire()) }
        try? await Task.sleep(for: .milliseconds(50))
        g.release(success: true)
        await waiter.value
        #expect(box.all == [false])
        #expect(await g.acquire() == false)
        #expect(g.isFinished)
    }

    @Test func closedGateReleasesWaiters() async {
        let g = HandshakeGate()
        #expect(await g.acquire())
        let box = Box()
        let waiter = Task { box.add(await g.acquire()) }
        try? await Task.sleep(for: .milliseconds(50))
        g.close()
        await waiter.value
        #expect(box.all == [false])
    }

    @Test func freeGateAfterAFailureWithNoWaiter() async {
        let g = HandshakeGate()
        #expect(await g.acquire())
        g.release(success: false)
        #expect(await g.acquire())
    }

    // MARK: Streams opened while no link was up

    @Test func pendingFramesOfDeferredStreams() {
        var m = RelayMuxState()
        _ = m.accept(reply: ["mux": 2, "session": "aa", "resumed": false, "rx": 0])
        _ = m.outgoing(RelayMuxState.frameOpen, 1)
        _ = m.outgoing(RelayMuxState.frameData, 1, Data("GET /api/shell".utf8))
        _ = m.outgoing(RelayMuxState.frameOpen, 3)
        _ = m.outgoing(RelayMuxState.frameData, 3, Data("x".utf8))
        let p = m.pendingFrames(of: [1])
        #expect(p.count == 2)
        #expect(p[0].kind == RelayMuxState.frameOpen && p[0].stream == 1)
        #expect(p[1].kind == RelayMuxState.frameData && p[1].body == Data("GET /api/shell".utf8))
        #expect(m.pendingFrames(of: []).isEmpty)
        // The daemon acknowledged everything: nothing is pending any more.
        _ = m.incoming(RelayMuxState.frame(RelayMuxState.frameAck, 0, withUnsafeBytes(of: UInt64(4).bigEndian) { Data($0) }))
        #expect(m.pendingFrames(of: [1, 3]).isEmpty)
    }

    @Test func aNewSessionForgetsPendingFramesAfterTheyAreRead() {
        var m = RelayMuxState()
        _ = m.accept(reply: ["mux": 2, "session": "aa", "resumed": false, "rx": 0])
        _ = m.outgoing(RelayMuxState.frameOpen, 5)
        let before = m.pendingFrames(of: [5])
        let (resumed, retransmit) = m.accept(reply: ["mux": 2, "session": "bb", "resumed": false, "rx": 0])
        #expect(!resumed)
        #expect(retransmit.isEmpty)
        #expect(before.count == 1)
        #expect(m.pendingFrames(of: [5]).isEmpty)
    }
}
