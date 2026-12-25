import Foundation
import Testing

/// Waits for what a take does. A take lives on the main thread, and on a busy machine the views of the
/// other tests can hold that thread for half a minute: the limit is only for what never comes.
@MainActor
func patiently(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ done: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(120)
    var looks = 0
    while !done() {
        // A thread that was held all this time still gets its looks.
        if looks >= 400, .now > end { Issue.record("timeout: \(what)", sourceLocation: sourceLocation); return }
        looks += 1
        try await Task.sleep(for: .milliseconds(10))
    }
}
