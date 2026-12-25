#if os(macOS)
/// Tells a test when a movement on screen is over: something moved, then nothing changed for half a second and 30 looks.
/// A fixed time is too short on a slow machine, which draws few frames. After 20 s the test goes on with what it has.
struct MovementEnd {
    private let limit = ContinuousClock.now + .seconds(20)
    private var last = ContinuousClock.now
    private var still = 0

    mutating func looked(changed: Bool) {
        if changed { last = .now; still = 0 } else { still += 1 }
    }

    func isOver(moved: Bool) -> Bool {
        let now = ContinuousClock.now
        return now > limit || (moved && still >= 30 && now - last > .milliseconds(500))
    }
}
#endif
