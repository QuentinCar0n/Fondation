import Testing
@testable import VitalsCore

private final class FakeSampler: Sampler {
    typealias Value = Int
    var script: [Result<Int?, Error>] = []
    var calls = 0
    var resets = 0
    func sample(now: UInt64) throws -> Int? {
        calls += 1
        guard !script.isEmpty else { return calls }
        return try script.removeFirst().get()
    }
    func reset() { resets += 1 }
}

private struct Boom: Error {}
private func ns(_ s: Double) -> UInt64 { UInt64(s * 1e9) }

@MainActor private func make(interval: Double = 1) -> (Engine, FakeSampler, ModuleStore<Int>) {
    let e = Engine()
    let s = FakeSampler()
    let st = ModuleStore<Int>()
    e.register(.cpu, sampler: s, store: st, interval: interval)
    return (e, s, st)
}

@MainActor @Test func runsOnlyWhenDue() {
    let (e, s, _) = make(interval: 2)
    for t in [0.0, 0.5, 1, 1.5, 2] { e.tick(now: ns(t)) }
    #expect(s.calls == 2)
}

@MainActor @Test func inactiveNotSampled() {
    let (e, s, st) = make()
    e.setActive(.cpu, false)
    for t in [0.0, 1, 2, 3] { e.tick(now: ns(t)) }
    #expect(s.calls == 0)
    #expect(st.latest == nil)
}

@MainActor @Test func staleAfterThrowKeepsLast() {
    let (e, s, st) = make()
    s.script = [.success(5), .failure(Boom()), .success(7)]
    e.tick(now: ns(0))
    #expect(st.latest == 5); #expect(st.status == .ok)
    e.tick(now: ns(1))
    #expect(st.latest == 5); #expect(st.status == .stale)
    e.tick(now: ns(2))
    #expect(st.latest == 7); #expect(st.status == .ok)
}

@MainActor @Test func unsupportedErrorSetsStatus() {
    let (e, s, st) = make()
    s.script = [.failure(SamplerError.unsupported)]
    e.tick(now: ns(0))
    #expect(st.status == .unsupported)
    #expect(st.latest == nil)
}

@MainActor @Test func gapResetsBaseline() {
    let (e, s, st) = make()
    e.tick(now: ns(0)); e.tick(now: ns(1))
    #expect(st.history.count == 2); #expect(s.resets == 0)
    e.tick(now: ns(10))
    #expect(s.resets == 1)
    #expect(s.calls == 3)
    #expect(st.history.count == 2)
    e.tick(now: ns(11))
    #expect(st.history.count == 3)
    #expect(s.resets == 1)
}

@MainActor @Test func resetBaselinesOnWake() {
    let e = Engine()
    let a = FakeSampler(), b = FakeSampler()
    e.register(.cpu, sampler: a, store: ModuleStore<Int>(), interval: 1)
    e.register(.ram, sampler: b, store: ModuleStore<Int>(), interval: 1)
    e.resetBaselines()
    #expect(a.resets == 1); #expect(b.resets == 1)
}

@MainActor @Test func nilResultNotPublished() {
    let (e, s, st) = make()
    s.script = [.success(nil)]
    e.tick(now: ns(0))
    #expect(st.latest == nil); #expect(st.history.count == 0)
}

@MainActor @Test func onUpdateFiresPerPublish() {
    let (e, _, _) = make()
    var seen: [ModuleID] = []
    e.onUpdate = { seen.append($0) }
    e.tick(now: ns(0)); e.tick(now: ns(1))
    #expect(seen == [.cpu, .cpu])
}

/// Task 14 perf gate: every module published in one tick reaches the main thread in one block, so
/// the menu bar redraws (and Core Animation commits) once per tick instead of once per module.
@MainActor @Test func oneMainHopPerTick() {
    let e = Engine()
    let a = FakeSampler(), b = FakeSampler()
    e.register(.cpu, sampler: a, store: ModuleStore<Int>(), interval: 1)
    e.register(.ram, sampler: b, store: ModuleStore<Int>(), interval: 1)
    var seen: [ModuleID] = []
    e.onUpdate = { seen.append($0) }
    e.tick(now: ns(0))
    #expect(seen == [.cpu, .ram])
    #expect(e.publishDispatches == 1)
    e.tick(now: ns(1))
    #expect(seen == [.cpu, .ram, .cpu, .ram])
    #expect(e.publishDispatches == 2)
}
