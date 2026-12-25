import SwiftUI

// Archived threads are read-only on every client (the daemon refuses a turn with `thread_archived`).
// In place of the composer, the Mac and iPhone thread views show a quiet "Archived" bar with an
// Unarchive button. The state follows the live `thread_upserted` events (`archivedThreadIds`), so a
// thread archived on one device locks on the others while it is open.

extension FondationStoreViewModel {
    /// Whether `threadId` is archived: the live set, or the loaded page's summary.
    public func isThreadArchived(_ threadId: String?) -> Bool {
        guard let threadId else { return false }
        if archivedThreadIds.contains(threadId) { return true }
        if let p = currentPage?.thread, p.id == threadId { return p.archivedAtMs != nil }
        return false
    }

    /// Unarchive from the thread view: the thread goes back to its list and the composer comes back.
    /// Nil when the daemon accepted, else a readable reason.
    public func unarchiveFromThread(_ threadId: String) async -> String? {
        let r = await archiveThreads([threadId], archived: false)
        guard r.done.contains(threadId) else {
            return r.failures[threadId] ?? "The chat could not be unarchived. Try again."
        }
        archivedThreadIds.remove(threadId)
        await loadThread(threadId, includeDiff: false, select: false)
        return nil
    }
}

/// The bar that replaces the composer of an archived thread.
public struct ArchivedThreadComposerBar: View {
    let onUnarchive: () async -> String?
    @TextSize private var fontSize: CGFloat
    @State private var working = false
    @State private var failure: String?

    public init(fontSize: CGFloat = 13, onUnarchive: @escaping () async -> String?) {
        _fontSize = TextSize(wrappedValue: fontSize)
        self.onUnarchive = onUnarchive
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "archivebox")
                    .font(.system(size: fontSize, weight: .regular))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Archived")
                        .font(.system(size: fontSize, weight: .semibold))
                    Text("Unarchive this chat to send a message.")
                        .font(.system(size: fontSize - 1))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    guard !working else { return }
                    working = true
                    Task {
                        failure = await onUnarchive()
                        working = false
                    }
                } label: {
                    Text("Unarchive")
                        .font(.system(size: fontSize, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(working)
                .accessibilityIdentifier("fd.thread.unarchive")
            }
            if let failure {
                Text(failure)
                    .font(.system(size: fontSize - 1))
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.thread.archivedBar")
    }
}
