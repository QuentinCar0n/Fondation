import SwiftUI

// Very large messages (D17, chat reliability audit 2026-12-17). A final reply of several MB was
// parsed into blocks on the main actor when its row appeared, then laid out at once: the app froze
// for seconds. Above `threshold` bytes, a message that is not already parsed shows as plain text (its
// first `previewCharacters`), with an action that parses it off the main actor and then shows it
// formatted. A reply that streamed here keeps its incremental parse and is never affected.

enum MarkdownLargeText {
    /// UTF-8 bytes above which a message is not parsed on the main actor.
    nonisolated static let threshold = 200_000
    /// Characters of the plain preview.
    nonisolated static let previewCharacters = 20_000

    /// Whether `source` shows as plain text (large, not parsed yet, not a streamed reply).
    @MainActor static func showsPlain(_ source: String) -> Bool {
        guard !ChatPerfFlags.streamBaseline, isLarge(source) else { return false }
        if MarkdownView.blocksCache.object(forKey: source as NSString) != nil { return false }
        if TimelineLiveStream.shared.isStreamingText(source) || MarkdownStreamingParses.shared.covers(source) { return false }
        return true
    }

    nonisolated static func isLarge(_ source: String) -> Bool { source.utf8.count > threshold }

    /// The plain preview: the first `previewCharacters`, cut at a line end when there is one nearby.
    nonisolated static func preview(_ source: String) -> String {
        guard source.utf8.count > previewCharacters else { return source }
        let head = source.prefix(previewCharacters)
        if let nl = head.lastIndex(of: "\n"), head.distance(from: head.startIndex, to: nl) > previewCharacters / 2 {
            return String(head[..<nl])
        }
        return String(head)
    }

    /// Parses `source` off the main actor and keeps the blocks in `MarkdownView.blocksCache`, so the
    /// formatted view that follows reads them without parsing.
    @MainActor static func parseAndCache(_ source: String) async {
        let blocks = await Task.detached(priority: .userInitiated) { MarkdownView.parse(source) }.value
        MarkdownView.blocksCache.setObject(MarkdownView.BlocksBox(blocks), forKey: source as NSString)
    }
}

/// A large message as plain text, with "Show formatted" (parsed off the main actor).
struct MarkdownLargeTextView: View {
    let source: String
    let fontSize: CGFloat
    @State private var formatted = false
    @State private var parsing = false

    var body: some View {
        if formatted {
            MarkdownBlocksView(source: source, fontSize: fontSize).equatable()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text(MarkdownLargeText.preview(source))
                    .font(.system(size: fontSize))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 10) {
                    Text("Large message (\(ByteCountFormatter.string(fromByteCount: Int64(source.utf8.count), countStyle: .file))), shown as plain text.")
                        .font(.system(size: max(11, fontSize - 2)))
                        .foregroundStyle(.secondary)
                    Button {
                        guard !parsing else { return }
                        parsing = true
                        Task {
                            await MarkdownLargeText.parseAndCache(source)
                            parsing = false
                            formatted = true
                        }
                    } label: {
                        if parsing {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Show full message")
                        }
                    }
                    .buttonStyle(.borderless).controlText()
                    .disabled(parsing)
                    .accessibilityLabel(parsing ? "Formatting the full message" : "Show full message")
                }
            }
        }
    }
}
