import SwiftUI

/// The first message of a new chat rises from the composer to its place in the conversation (#26), once,
/// in about 0.3 s and without overshoot. Reduce Motion: it fades in at its place.
///
/// The start is measured, never assumed. The Mac gives the composer's frame at the send, because its composer then travels
/// to the bottom: the rows of the chat take the message along (`FirstAnswerRise`), and the page of the host may join on the
/// way. On the iPhone the chat opens around its own composer, which is drawn over the one of the home, so the message starts
/// from the chat's composer.
@MainActor
public final class FirstMessageFlight {
    public static let shared = FirstMessageFlight()

    /// Frame of the composer on screen, in global coordinates.
    public var composer: CGRect?
    /// Frame at rest of the message that leaves with the rows of its chat, in global coordinates.
    var place: CGRect?
    private var armed: (id: String, from: CGRect?, at: Date)?
    /// The message on its way, and when it is at its place at the latest.
    private var flying: (id: String, until: Date)?
    /// A chat that opens later than this shows its message at rest.
    static let window: TimeInterval = 1.5

    public init() {}

    /// The message `runId` leaves the composer now. `from`: where the composer is, when it is about to move.
    public func arm(runId: String?, from: CGRect? = nil, now: Date = Date()) {
        guard let runId else { return }
        place = nil
        let id = FondationStoreViewModel.localMessageId(runId)
        armed = (id, from, now)
        flying = (id, now.addingTimeInterval(0.6)) // the time for its chat to open
    }

    /// The host's row of the same message has another id: put in its place now, it would cut the flight and
    /// the message would jump. What the host says about this chat waits for the landing (the send does not).
    func isFlying(_ itemId: String?, now: Date = Date()) -> Bool {
        flying.map { $0.id == itemId && now < $0.until } ?? false
    }

    func landed(_ itemId: String?) async {
        while isFlying(itemId), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(16)) }
    }

    func isArmed(_ itemId: String, now: Date = Date()) -> Bool {
        armed.map { $0.id == itemId && now.timeIntervalSince($0.at) < Self.window } ?? false
    }

    /// Where the composer was at the send, when the rows of the chat take the message `itemId` along. Nil: they do not.
    func departure(_ itemId: String?, now: Date = Date()) -> CGRect? {
        itemId.flatMap { isArmed($0, now: now) ? armed?.from : nil }
    }

    /// The rows have taken the message along, or cannot: nothing waits for it.
    func left(_ itemId: String?) {
        if armed?.id == itemId { armed = nil }
        if flying?.id == itemId { flying = nil }
    }

    /// How far below its place the message starts, once. Nil: it does not fly.
    func take(_ itemId: String, place: CGRect, now: Date = Date()) -> CGFloat? {
        guard isArmed(itemId, now: now), let a = armed else { return nil }
        armed = nil
        let distance = (a.from ?? composer).map { $0.minY - place.minY } ?? 0
        let flies = distance > 1 // else already at the composer, or under it: it fades in
        flying = flies ? (itemId, now.addingTimeInterval(0.36)) : nil // nothing waits for a fade: it delayed the page of the host
        return flies ? distance : nil
    }
}

struct FirstMessageFlightModifier: ViewModifier {
    let itemId: String
    @State private var offset: CGFloat = 0
    @State private var hidden: Bool
    @State private var fades = false
    @State private var place: CGRect = .zero
    /// The rows of the chat move the message: this row only tells its place.
    @State private var withRows: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(itemId: String) {
        self.itemId = itemId
        _hidden = State(initialValue: FirstMessageFlight.shared.isArmed(itemId))
        _withRows = State(initialValue: FirstMessageFlight.shared.departure(itemId) != nil)
    }

    func body(content: Content) -> some View {
        let still = reduceMotion || FMotion.reduced, withRows = withRows && !still
        content
            .offset(y: offset)
            .animation(fades ? FMotion.fade : nil) { $0.opacity(hidden && !withRows ? 0 : 1) }
            // Outside the offset: the place at rest, whatever the flight does.
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                place = $0
                if withRows { FirstMessageFlight.shared.place = $0 }
            }
            .task {
                guard hidden else { return }
                if withRows { return hidden = false }
                await Task.yield() // the composer of the page that opens has its frame too
                let distance = FirstMessageFlight.shared.take(itemId, place: place)
                guard let distance, !still else {
                    fades = true
                    // Reduce Motion: only the opacity. An animation of the whole change also slid the message when the
                    // conversation made room for the composer in the same moment.
                    if still { hidden = false } else { withAnimation(FMotion.fade) { hidden = false } }
                    return
                }
                offset = distance
                hidden = false
                await Task.yield()
                withAnimation(FMotion.travel) { offset = 0 }
            }
    }
}

extension View {
    /// Tells the first message of a new chat where the composer is.
    public func firstMessageComposer() -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { FirstMessageFlight.shared.composer = $0 }
    }

    /// On the row of a message shown before the host has it.
    @ViewBuilder func firstMessageFlight(_ itemId: String) -> some View {
        if itemId.hasPrefix("local_") { modifier(FirstMessageFlightModifier(itemId: itemId)) } else { self }
    }
}
