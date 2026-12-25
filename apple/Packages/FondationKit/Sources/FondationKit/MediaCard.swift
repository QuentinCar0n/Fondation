import SwiftUI

// The cards of the images, videos and sounds of a conversation (#29), direction "Cover"
// (docs/design/2026-12-23-artifacts-directions.md): the media, then one line with its name, its length
// and the ⋯ of its actions. The same corners, line and menu for the three, on Mac, iPhone and iPad.

enum MediaCardMetrics {
    /// In a wide column a card stops growing: its picture stops at 420 points high.
    static let maxWidth: CGFloat = 640
    static let spacing: CGFloat = 8
    static let padding: CGFloat = 14
    static let lineHeight: CGFloat = 44
    /// The place of the pictures of a card.
    static let space = "fd.media.pictures"
    /// The play button of a video.
    static let playSize: CGFloat = 56
}

/// The media an agent sent with one call.
public struct MediaItemCard: View, Equatable {
    nonisolated public static func == (a: Self, b: Self) -> Bool { a.item == b.item }

    let item: TurnItem
    @Environment(\.timelineStore) private var store
    @Environment(\.mediaHost) private var mediaHost

    public init(item: TurnItem) { self.item = item }

    public var body: some View {
        // Without a host the bytes cannot come: the cards say so in their own place.
        let host = store?.baseURL ?? mediaHost ?? URL(string: "http://127.0.0.1:0")!
        MediaCards(files: (item.kind.media ?? []).compactMap { MediaFile($0, base: host) }, name: item.kind.caption, id: item.id)
    }
}

extension EnvironmentValues {
    /// Who keeps the files, for the rows that have no store: a side chat, the sub-agents panel.
    @Entry public var mediaHost: URL?
}

/// `id` tells apart two cards that show the same file.
struct MediaCards: View {
    let files: [MediaFile]
    /// What the agent said of all of them.
    let name: String?
    let id: String

    var body: some View {
        let cards = MediaFile.cards(files)
        VStack(spacing: MediaCardMetrics.spacing) {
            ForEach(Array(cards.enumerated()), id: \.offset) { i, all in
                let id = "\(id)#\(i)", name = cards.count == 1 ? name : nil
                // Alone on its card, a file has the name of its item: on the line, for VoiceOver, full screen.
                let files = all.count == 1 ? [all[0].named(name)] : all
                switch files[0].kind {
                case .image: MediaImageCard(files: files, name: name, id: id)
                case .video: MediaVideoCard(file: files[0], id: id)
                case .audio: MediaAudioCard(file: files[0], id: id)
                }
            }
        }
        .frame(maxWidth: MediaCardMetrics.maxWidth)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, cards.isEmpty ? 0 : 4)
    }
}

/// The surface, the line and the menu that the three kinds share.
struct MediaCardShell<Content: View, Detail: View>: View {
    let title: String
    let files: [MediaFile]
    var onTranscript: (() -> Void)?
    var onFullScreen: (() -> Void)?
    /// The longest text `detail` will ever show: its room never changes, so the title never moves.
    let widest: String?
    @ViewBuilder let detail: Detail
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var anchor = MediaAnchor()

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity)
                .clipped()
                .coordinateSpace(.named(MediaCardMetrics.space))
                .contextMenu { MediaMenuItems(files: files, anchor: anchor, onTranscript: onTranscript, onFullScreen: onFullScreen) }
            Rectangle().fill(DataSurface.hairline(scheme)).hairlineHeight()
            HStack(spacing: 0) {
                line
                MediaMenuButton(title: title, files: files, anchor: anchor, onTranscript: onTranscript, onFullScreen: onFullScreen)
            }
        }
        .dataCardSurface(scheme)
        .clipShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.media.card")
    }

    private var line: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) { name; trailing }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 8) { name; Spacer(minLength: 0); trailing }
            }
        }
        .padding(.leading, MediaCardMetrics.padding)
        .padding(.vertical, 8)
        .frame(minHeight: MediaCardMetrics.lineHeight)
    }

    private var name: some View {
        Text(title).textFont(15, weight: .semibold)
            .foregroundStyle(DataSurface.primary(scheme))
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            // The media says its own name.
            .accessibilityHidden(true)
    }

    @ViewBuilder private var trailing: some View {
        if let widest {
            ZStack(alignment: typeSize.isAccessibilitySize ? .topLeading : .trailing) {
                Text(widest).hidden()
                detail
            }
            .textFont(15)
            .monospacedDigit()
            .foregroundStyle(FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
            // On a line of its own a long time wraps: the ⋯ stays on the card.
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Actions

/// The ⋯ at the end of the line. While a file comes before it is saved or shared, how much is here.
private struct MediaMenuButton: View {
    let title: String
    let files: [MediaFile]
    let anchor: MediaAnchor
    let onTranscript: (() -> Void)?
    let onFullScreen: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let progress = MediaExport.shared.progress(files)
        Menu { MediaMenuItems(files: files, anchor: anchor, onTranscript: onTranscript, onFullScreen: onFullScreen) } label: {
            ZStack {
                if let progress {
                    MediaRing(part: progress, color: DataSurface.primary(scheme))
                } else {
                    Image(systemName: "ellipsis").glyphFont(17)
                }
            }
            .foregroundStyle(FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
            .frame(width: MediaCardMetrics.lineHeight, height: MediaCardMetrics.lineHeight)
            .contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        #endif
        .background(MediaAnchorView(anchor: anchor))
        .accessibilityLabel("Actions for \(title)")
        .accessibilityValue(progress.map { "\(Int($0 * 100)) percent" } ?? "")
        .accessibilityIdentifier("fd.media.actions")
    }
}

/// The same items in the ⋯, in the long press and in the viewer.
struct MediaMenuItems: View {
    let files: [MediaFile]
    let anchor: MediaAnchor
    var onTranscript: (() -> Void)?
    var onFullScreen: (() -> Void)?

    var body: some View {
        let export = MediaExport.shared
        if let onFullScreen { Button("Full screen", systemImage: "arrow.up.left.and.arrow.down.right", action: onFullScreen) }
        if let onTranscript { Button("Transcript", systemImage: "text.quote", action: onTranscript) }
        if export.progress(files) != nil {
            Button("Cancel", systemImage: "xmark", role: .cancel) { export.cancel(files) }
        } else {
            Button("Save \(MediaExport.noun(files))", systemImage: "square.and.arrow.down") { export.start(.save, files, from: anchor) }
            Button("Share", systemImage: "square.and.arrow.up") { export.start(.share, files, from: anchor) }
            if files.count == 1, files[0].kind == .image {
                Button("Copy image", systemImage: "doc.on.doc") { export.start(.copy, files, from: anchor) }
            }
        }
        if files.count == 1, let address = files[0].address {
            Button(address.isPath ? "Copy path" : "Copy link", systemImage: "link") { MediaExport.copy(address.text) }
            if address.isPath {
                Button("Open in file viewer", systemImage: "folder") { FileLinkCommands.post(.openInFileViewer, path: address.text) }
            }
        }
    }
}

// MARK: - Waiting and errors

/// Says when a wait is long enough to be shown: after 400 ms, then for 500 ms at least, so the sign
/// never flickers.
struct MediaWait<Content: View>: View {
    let waiting: Bool
    @ViewBuilder let content: (Bool) -> Content
    @State private var shown = false
    @State private var since = ContinuousClock.now

    var body: some View {
        content(shown).task(id: waiting) {
            guard waiting != shown else { return }
            let end = waiting ? .now + .milliseconds(400) : since + .milliseconds(500)
            guard await MediaWaitTurn.stands(after: { try await Task.sleep(until: end) }) else { return }
            if waiting { since = .now }
            shown = waiting
        }
    }
}

enum MediaWaitTurn {
    /// False when the wait changed during the pause. The pause can end just before it is cancelled: the
    /// ring then came over a picture that had arrived in those 400 ms, and never left it.
    @MainActor static func stands(after pause: () async throws -> Void) async -> Bool {
        (try? await pause()) != nil && !Task.isCancelled
    }
}

struct MediaRing: View {
    let part: Double
    let color: Color

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.2), lineWidth: 2.5)
            Circle().trim(from: 0, to: max(0.03, part))
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.15), value: part)
        }
        .frame(width: 22, height: 22)
    }
}

/// Why there is no picture, in the place of the picture. A small place keeps the button.
struct MediaNote: View {
    let text: String
    let what: String
    /// On the black of a video.
    var onBlack = false
    /// Nil when asking again would get the same answer.
    let retry: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // The reason wraps in the width it has. Only a place that is too low for it drops it.
        ViewThatFits(in: .vertical) {
            VStack(spacing: 4) {
                Text(text).textFont(15).multilineTextAlignment(.center)
                button
            }
            .padding(.horizontal, 16)
            VStack(spacing: 0) {
                if retry == nil { Image(systemName: "photo.badge.exclamationmark").glyphFont(20) }
                button
            }
        }
        .foregroundStyle(onBlack ? .white : FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(what). \(text)")
    }

    @ViewBuilder private var button: some View {
        if let retry { MediaRetryButton(what: what, onBlack: onBlack, action: retry) }
    }
}

struct MediaRetryButton: View {
    let what: String
    var onBlack = false
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            Text("Retry").textFont(15, weight: .semibold)
                .foregroundStyle(onBlack ? .white : FStyle.hex(ArtifactTokens.linkHex(scheme)))
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Retry \(what)")
        .accessibilityIdentifier("fd.media.retry")
    }
}

// MARK: - The rest of the timeline

extension TurnItem {
    /// A media or an artifact: its run id names the tool that made it, never the run of the turn.
    public var hasToolRunId: Bool { kind.type == "media" || kind.type == "html_visual" }
}

extension TurnItemKindDTO {
    /// The files in one line of text, where no card is drawn: "Video: Demo of the timer", "3 images: Drafts".
    public var mediaLine: String? {
        guard type == "media", let files = media, let first = files.first else { return nil }
        let kind = ["video": "video", "audio": "audio"][first.mediaType] ?? "image"
        let name = caption.flatMap { $0.isEmpty ? nil : $0 }
        guard files.count > 1 else { return "\(kind.capitalized): \(name ?? first.accessibilityText)" }
        return "\(files.count) \(kind)s" + (name.map { ": \($0)" } ?? "")
    }
}
