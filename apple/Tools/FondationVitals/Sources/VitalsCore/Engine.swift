import Dispatch
import Foundation
import Observation
import os

/// A source of readings. Samplers keep baseline state (previous counters), so they are only
/// ever touched on the engine queue.
public protocol Sampler: AnyObject {
    associatedtype Value: Sendable
    /// Returns nil when the call only established a baseline.
    func sample(now: UInt64) throws -> Value?
    func reset()
}

public enum SamplerError: Error {
    case unsupported
    case readFailed(String)
}

@MainActor @Observable
public final class ModuleStore<Value: Sendable> {
    public var latest: Value?
    public var history = History<Value>()
    public var status: ModuleStatus = .ok
    public var updatedAt: UInt64 = 0

    public init() {}
}

public final class Engine: @unchecked Sendable {
    // @unchecked Sendable: all mutable state below is touched only on `queue`
    // (or from tests that drive `tick` directly while the timer is stopped).

    private enum Outcome {
        case baseline
        case value(@MainActor @Sendable () -> Void)
        case failed(unsupported: Bool, publish: @MainActor @Sendable () -> Void)
    }

    private final class Entry {
        var interval: Double
        var active = true
        var lastRun: UInt64?
        var failures = 0
        let sample: (UInt64) -> Outcome
        let reset: () -> Void
        init(interval: Double, sample: @escaping (UInt64) -> Outcome, reset: @escaping () -> Void) {
            self.interval = interval
            self.sample = sample
            self.reset = reset
        }
    }

    private let queue: DispatchQueue
    private let clock: () -> UInt64
    private var entries: [ModuleID: Entry] = [:]
    private var order: [ModuleID] = []
    private var timer: DispatchSourceTimer?

    public var onUpdate: (@MainActor (ModuleID) -> Void)?

    public static let tickSeconds = 0.5
    private static let dueTolerance = 0.05
    private static let intervalRange = 0.5...10.0

    public init(queue: DispatchQueue = .init(label: "me.somalabs.vitals.engine"),
                clock: @escaping () -> UInt64 = Clock.nowNanos) {
        self.queue = queue
        self.clock = clock
    }

    public func register<S: Sampler>(_ id: ModuleID, sampler: S, store: ModuleStore<S.Value>, interval: Double) {
        // The sampler is captured by closures that only run on the engine queue.
        nonisolated(unsafe) let sampler = sampler
        let logger = Logger(subsystem: "me.somalabs.vitals", category: id.rawValue)
        let entry = Entry(
            interval: Self.clamp(interval),
            sample: { now in
                do {
                    guard let v = try sampler.sample(now: now) else { return .baseline }
                    return .value { store.record(v, at: now) }
                } catch {
                    let unsupported: Bool
                    if case SamplerError.unsupported = error { unsupported = true } else { unsupported = false }
                    logger.debug("sample failed: \(String(describing: error), privacy: .public)")
                    return .failed(unsupported: unsupported) {
                        store.status = unsupported ? .unsupported : .stale
                    }
                }
            },
            reset: { sampler.reset() }
        )
        queue.sync {
            if entries[id] == nil { order.append(id) }
            entries[id] = entry
        }
    }

    public func setActive(_ id: ModuleID, _ on: Bool) {
        queue.sync { entries[id]?.active = on }
    }

    /// False for a module that is not registered.
    public func isActive(_ id: ModuleID) -> Bool {
        queue.sync { entries[id]?.active ?? false }
    }

    public func setInterval(_ id: ModuleID, _ s: Double) {
        queue.sync { entries[id]?.interval = Self.clamp(s) }
    }

    public func start() {
        queue.sync {
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: Self.tickSeconds, leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in
                guard let self else { return }
                self.tick(now: self.clock())
            }
            timer = t
            t.resume()
        }
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    /// Call after wake: the next sample of every module only re-establishes its baseline.
    public func resetBaselines() {
        queue.sync {
            for e in entries.values {
                e.reset()
                e.lastRun = nil
            }
        }
    }

    /// Runs every due sampler. Called on the engine queue by the timer; tests call it directly
    /// (timer stopped). Publishing hops to the main queue, except when already on the main
    /// thread, where it is synchronous so tests are deterministic.
    func tick(now: UInt64) {
        // Every publish of this tick goes to the main thread in one block (one redraw pass and one
        // Core Animation commit per tick, not one per module).
        var batch: [(ModuleID, @MainActor @Sendable () -> Void)] = []
        defer { if !batch.isEmpty { dispatchPublish(batch) } }
        for id in order {
            guard let e = entries[id], e.active else { continue }
            var gap = false
            if let last = e.lastRun {
                let elapsed = Double(now &- last) / 1e9
                if elapsed < e.interval - Self.dueTolerance { continue }
                gap = elapsed > 3 * e.interval
            }
            e.lastRun = now
            if gap { e.reset() }
            let outcome = e.sample(now)
            if gap { continue }
            switch outcome {
            case .baseline:
                continue
            case .value(let publish):
                e.failures = 0
                batch.append((id, publish))
            case .failed(let unsupported, let publish):
                e.failures += 1
                if e.failures == 3, !unsupported {
                    Logger(subsystem: "me.somalabs.vitals", category: id.rawValue)
                        .error("sampler failed 3 times in a row")
                }
                batch.append((id, publish))
            }
        }
    }

    /// Test hook: main-thread hand-offs so far (one per tick that published anything).
    public private(set) var publishDispatches = 0

    private func dispatchPublish(_ batch: [(ModuleID, @MainActor @Sendable () -> Void)]) {
        publishDispatches += 1
        let run: @MainActor @Sendable () -> Void = { [weak self] in
            for (_, publish) in batch { publish() }
            for (id, _) in batch { self?.onUpdate?(id) }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(run)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(run) }
        }
    }

    private static func clamp(_ s: Double) -> Double {
        min(max(s, intervalRange.lowerBound), intervalRange.upperBound)
    }
}

extension ModuleStore {
    func record(_ v: Value, at now: UInt64) {
        latest = v
        history.append(HistoryCompaction.compact(v))
        status = .ok
        updatedAt = now
    }
}
