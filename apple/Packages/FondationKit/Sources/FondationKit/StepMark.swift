import SwiftUI

/// The state of one step, at the end of its row: running, done, failed or stopped (#7). The live line
/// under the chat is the only sign that moves, so this mark is still.
public struct StepMark: View {
    let state: StepState?
    @Environment(\.colorScheme) private var scheme

    public init(_ state: StepState?) { self.state = state }

    public var body: some View {
        if let state {
            Image(systemName: state.symbol)
                .glyphFont(10, weight: .semibold)
                .foregroundStyle(state == .failed ? FStyle.stop : FStyle.textDim(scheme))
                .frame(width: 14)
                .accessibilityLabel(state.word)
        }
    }
}

public extension StepState {
    var symbol: String {
        switch self {
        case .running: "circle.dotted"
        case .done: "checkmark"
        case .failed: "xmark"
        case .stopped: "stop.circle"
        }
    }

    var word: String {
        switch self {
        case .running: "Running"
        case .done: "Done"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }
}

public extension TurnItem {
    /// The state its row shows. A step without an end runs only while its turn works: in a turn that
    /// waits or was cut nothing says that it still runs, so it has no mark.
    func shownStepState(workingRunId: String?) -> StepState? {
        stepState == .running && runId != workingRunId ? nil : stepState
    }
}
