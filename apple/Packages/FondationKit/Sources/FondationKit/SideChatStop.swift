import SwiftUI

extension SideChatDraft {
    /// Stop takes the place of the send button while a turn of the side chat is open and there is nothing to
    /// send, as in the main chat (#11).
    func showsStop(_ side: ThreadSummary) -> Bool { side.hasOpenTurn && nothingToSend }

    private var nothingToSend: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty && uploading == 0
    }
}

/// The Stop of the main composer, at the size of the side chat's send button.
struct SideChatStopButton: View {
    let store: FondationStoreViewModel
    let threadId: String
    @State private var stopping = false

    var body: some View {
        Button { stop() } label: {
            Image(systemName: "stop.fill")
                .glyphFont(10)
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(FStyle.stop, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(stopping)
        .opacity(stopping ? 0.6 : 1)
        .help(stopping ? "Stopping…" : "Interrupt")
        .accessibilityLabel("Stop")
        .accessibilityIdentifier("fd.sidechat.stop")
    }

    /// The button leaves with the turn. Still there after a while, the turn did not stop: it can be asked again.
    private func stop() {
        stopping = true
        Task {
            await store.cancelRun(threadId: threadId)
            try? await Task.sleep(for: .seconds(5))
            stopping = false
        }
    }
}
