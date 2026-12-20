import SwiftUI

// Skeleton to content, in place (owner review 2026-12-20). When a list first loads, each real row
// fades in over the skeleton row that held its place, same geometry: the row goes from clear to
// opaque in about 180 ms with a snappy ease out and a 4 pt upward settle, while a skeleton drawn
// inside the row fades out. Rows of the first screen start 18 ms apart. Data already on the phone
// (cache) shows at once, with no animation: the reveal runs only after a skeleton was on screen.
// Reduce Motion keeps the fade and drops the settle.

/// One per list: armed when its skeleton shows, then lets the first screen of rows reveal once.
@MainActor @Observable
final class MobileRevealGate {
    /// Rows past this index are off the first screen: they never animate.
    nonisolated static let firstScreenRows = 12
    nonisolated static let duration = 0.18
    nonisolated static let stagger = 0.018

    private var armed = false
    private var startedAt: Date?

    /// The skeleton is on screen: the content that replaces it will reveal.
    func skeletonShown() {
        armed = true
        startedAt = nil
    }

    /// Whether row `index` should reveal now. Pure: read at a row's first render.
    func wantsReveal(_ index: Int) -> Bool {
        guard armed, index < Self.firstScreenRows else { return false }
        guard let startedAt else { return true }
        return Date().timeIntervalSince(startedAt) < 0.5
    }

    /// The first row revealed: rows that appear later (scrolling) show at once.
    func revealStarted() {
        if startedAt == nil { startedAt = Date() }
    }
}

extension Animation {
    /// The shared quick transition of a list's content (skeleton swap, Pull requests / Issues).
    static var mobileContentSwap: Animation { .easeOut(duration: MobileRevealGate.duration) }
}

private struct MobileSkeletonReveal<Skeleton: View>: ViewModifier {
    let index: Int
    let gate: MobileRevealGate
    let skeleton: Skeleton
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress: CGFloat

    init(index: Int, gate: MobileRevealGate, skeleton: Skeleton) {
        self.index = index
        self.gate = gate
        self.skeleton = skeleton
        _progress = State(initialValue: gate.wantsReveal(index) ? 0 : 1)
    }

    func body(content: Content) -> some View {
        content
            .opacity(progress)
            .offset(y: reduceMotion ? 0 : (1 - progress) * 4)
            .overlay(alignment: .topLeading) {
                if progress < 1 {
                    skeleton.opacity(1 - progress).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onAppear {
                guard progress < 1 else { return }
                gate.revealStarted()
                let delay = Double(min(index, MobileRevealGate.firstScreenRows)) * MobileRevealGate.stagger
                // Out of the list's own update: a List applies its row changes without animation,
                // so the reveal starts on the next turn of the main actor.
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(.mobileContentSwap.delay(delay)) { progress = 1 }
                }
            }
    }
}

extension View {
    /// A real row that replaces a skeleton row: crossfades in place (MobileSkeletonReveal.swift).
    func mobileSkeletonReveal<S: View>(index: Int, gate: MobileRevealGate, @ViewBuilder skeleton: () -> S) -> some View {
        modifier(MobileSkeletonReveal(index: index, gate: gate, skeleton: skeleton()))
    }

    /// Same, for content without a row skeleton (a placeholder that swaps to its content).
    func mobileSkeletonReveal(index: Int = 0, gate: MobileRevealGate) -> some View {
        modifier(MobileSkeletonReveal(index: index, gate: gate, skeleton: EmptyView()))
    }
}
