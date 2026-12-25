import Foundation
import Observation
import SwiftUI

/// A message that waits in the composer until it can leave: the daemon comes back, or the files of its draft
/// have arrived (#25). It leaves by itself, once, unless the person cancels it.
@MainActor @Observable
public final class HeldSend {
    /// The text that waits, nil when nothing waits.
    public private(set) var text: String?
    /// The wait is long enough to be told: nothing before 0.4 s, then 0.5 s at least, so it does not blink.
    public private(set) var shows: Bool
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let tick: Duration

    /// `text`: a message that is held from the start and never leaves (captures).
    public init(text: String? = nil, tick: Duration = .milliseconds(100)) {
        self.tick = tick
        shows = text != nil
        self.text = text
    }

    /// Keeps the message while `waits` is true, then calls `leave`. False: nothing holds it, it leaves now.
    public func hold(_ text: String, while waits: @escaping @MainActor () -> Bool,
                     then leave: @escaping @MainActor () -> Void) -> Bool {
        if self.text != nil { return true }
        guard waits() else { return false }
        self.text = text
        let tick = tick
        task = Task { [weak self] in
            var ticks = 0
            while waits() || (self?.shows == true && ticks < 9) {
                try? await Task.sleep(for: tick)
                guard let self, !Task.isCancelled else { return }
                ticks += 1
                if ticks == 4, waits() { withAnimation(FMotion.spring) { self.shows = true } }
            }
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            self.cancel()
            leave()
        }
        return true
    }

    /// The message stays in the composer.
    public func cancel() {
        guard text != nil else { return }
        task?.cancel()
        task = nil
        text = nil
        if shows { withAnimation(FMotion.spring) { shows = false } }
    }
}
