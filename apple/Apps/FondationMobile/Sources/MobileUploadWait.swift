import FondationKit
import SwiftUI

/// The composer's row of controls while a message waits for its uploads (#25): why it has not left, and
/// "Cancel" to take it back. Same height as the row it stands in for, the conversation does not move.
struct MobileUploadWaitRow: View {
    let queue: MobileScreensUploadQueue
    let isPad: Bool
    @Environment(\.colorScheme) private var scheme

    private var title: String {
        let n = max(1, queue.items.filter { $0.failed == nil && $0.ref == nil }.count)
        return n == 1 ? String(localized: "Waiting for 1 upload") : String(localized: "Waiting for \(n) uploads")
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .textFont(14).foregroundStyle(MStyle.muted).lineLimit(1).minimumScaleFactor(0.7)
                .padding(.leading, 12)
            Spacer(minLength: 4)
            Button { queue.release() } label: {
                Text("Cancel")
                    .textFont(14, weight: .medium).foregroundStyle(MStyle.fg).lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel sending")
            // Disc of the send button, at work.
            ProgressView()
                .controlSize(.small)
                .tint(isPad ? FStyle.canvas(scheme) : MStyle.onPrimary)
                .frame(width: 36, height: 36)
                .background(isPad ? FStyle.fg(scheme) : MStyle.primary, in: Circle())
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        }
        .onAppear { AccessibilityNotification.Announcement(title).post() }
    }
}

/// What takes a waiting message back without "Cancel": the person changes what it says. A chat opened again
/// brings its words and its quote back, that is not a change.
struct MobileUploadWaitEdits: ViewModifier {
    let queue: MobileScreensUploadQueue
    let words: String
    /// The quoted answer and its comment.
    let quote: [String]
    let context: [String]
    let composer: UUID
    let dropQuote: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: words) { _, now in queue.edited(now) }
            .onChange(of: quote) { _, now in if queue.quoted(now) { dropQuote() } }
            .onChange(of: context) { _, _ in queue.release() }
            .onDisappear { MobileScreensUploadQueue.gone(composer) }
    }
}
