import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The images of one call on one card (#29): one alone is shown whole, several make a collage. A tap
/// opens the picture out of its place, with the others next to it.
struct MediaImageCard: View {
    let files: [MediaFile]
    /// What the agent said of all of them.
    let name: String?
    let id: String
    @Environment(\.colorScheme) private var scheme
    @Namespace private var zoom
    #if os(iOS)
    @State private var opened: MediaOpened?
    #endif

    private var count: String { MediaExport.noun(files) }
    private var title: String {
        if files.count == 1 { return files[0].title }
        return name.flatMap { $0.isEmpty ? nil : $0 } ?? count
    }

    var body: some View {
        let detail = files.count > 1 && title != count ? count : nil
        MediaCardShell(title: title, files: files, widest: detail) {
            if let detail { Text(detail) }
        } content: {
            if files.count == 1 {
                tile(0, whole: true)
            } else {
                let shown = files.prefix(MediaLayout.shown)
                MediaGroupFrame(aspects: shown.map(\.aspect)) {
                    ForEach(shown.indices, id: \.self) { tile($0, whole: false) }
                }
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $opened) { first in
            MediaViewer(files: files, page: first.id, zoom: zoom, place: place) { opened = nil }
        }
        #endif
    }

    private func tile(_ i: Int, whole: Bool) -> some View {
        MediaTile(file: files[i], whole: whole, pixels: MediaPicture.pixels(files, i), place: place(i), space: zoom,
                  // The line under the pictures is silent, and four of them at most are on the card.
                  position: whole ? "" : "\(i + 1) of \(files.count)") { open(i) }
    }

    /// Where a picture comes from on the card. The ones without a place of their own come from the last.
    private func place(_ i: Int) -> String { "\(id)@\(min(i, MediaLayout.shown - 1))" }

    private func open(_ i: Int) {
        #if os(iOS)
        withImageZoom { opened = MediaOpened(id: i) }
        #else
        QuickLookZoom.shared.show(files.enumerated().map { n, file in
            QuickLookPicture(title: file.title, source: place(n), here: file.here.flatMap { try? MediaExport.copy($0) }) {
                try MediaExport.copy(try await MediaExport.fetch([file]) { _ in }[0])
            }
        }, at: i)
        #endif
    }
}

#if os(iOS)
/// The picture that was tapped.
private struct MediaOpened: Identifiable { let id: Int }

/// The pictures of a card, full screen.
private struct MediaViewer: View {
    let files: [MediaFile]
    /// The one on screen: it goes back to its own place on the card.
    @State var page: Int
    let zoom: Namespace.ID
    let place: (Int) -> String
    let onClose: () -> Void

    var body: some View {
        ImageZoomCover(place(page), in: zoom, onClosed: onClose) { close in
            MarkdownImageViewer(entries: files.map { (alt: $0.title, source: $0.source) }, index: page, host: nil, files: files,
                                onPage: { page = $0 }) { close(true) }
        }
    }
}
#endif

/// A picture in its place, which is there from the first frame.
private struct MediaTile: View {
    let file: MediaFile
    /// Alone on its card. In a collage a picture fills its tile.
    let whole: Bool
    let pixels: Int
    let place: String
    let space: Namespace.ID
    let position: String
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var problem: MarkdownMediaError?

    var body: some View {
        Button(action: open) {
            if whole {
                MediaSingleFrame(aspect: file.aspect, pixels: file.width) {
                    DataSurface.page(scheme)
                    picture
                }
            } else {
                picture.background(DataSurface.page(scheme))
            }
        }
        .buttonStyle(MediaTileStyle())
        .disabled(problem != nil)
        .accessibilityLabel(file.spoken)
        .accessibilityValue(position)
        .accessibilityAddTraits(.isImage)
        .accessibilityIdentifier("fd.media.image")
        .accessibilityHidden(problem != nil)
        .overlay {
            if let problem { MediaNote(text: problem.message, what: file.spoken, retry: problem.isFinal ? nil : { self.problem = nil }) }
        }
    }

    private var picture: some View {
        MediaPicture(file: file, source: file.source, bytes: file.bytes, pixels: pixels, problem: $problem)
            .modifier(MediaZoomSource(id: place, space: space))
    }
}

/// The tile answers the finger at once, in place: the zoom starts from there.
private struct MediaTileStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .overlay(Color.black.opacity(configuration.isPressed ? 0.12 : 0).allowsHitTesting(false))
    }
}

private struct MediaZoomSource: ViewModifier {
    let id: String
    let space: Namespace.ID
    #if os(iOS)
    /// The corners of the card that this picture fills.
    @State private var corners: UInt = 0
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .onGeometryChange(for: UInt.self) { place in
                guard let card = place.bounds(of: .named(MediaCardMetrics.space)), abs(card.minY) < 1 else { return 0 }
                return (abs(card.minX) < 1 ? CACornerMask.layerMinXMinYCorner.rawValue : 0)
                    | (abs(card.maxX - place.size.width) < 1 ? CACornerMask.layerMaxXMinYCorner.rawValue : 0)
            } action: { corners = $0 }
            .imageZoomSource(id, in: space, cornerRadius: corners == 0 ? 0 : DataMetrics.cardRadius, corners: CACornerMask(rawValue: corners))
        #else
        content.quickLookZoomSource(id)
        #endif
    }
}

/// The pixels of an image, or of the still picture of a video. They come once, and again by themselves
/// when the host is back.
struct MediaPicture: View {
    let file: MediaFile
    let source: MarkdownMediaSource
    let bytes: Int64
    /// Width of the decoded copy.
    let pixels: Int
    @Binding var problem: MarkdownMediaError?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    @State private var image: MarkdownDecodedImage?

    init(file: MediaFile, source: MarkdownMediaSource, bytes: Int64, pixels: Int, problem: Binding<MarkdownMediaError?>) {
        (self.file, self.source, self.bytes, self.pixels) = (file, source, bytes, pixels)
        _problem = problem
        // A row built again while scrolling has its picture at once.
        _image = State(initialValue: MarkdownImageLoader.shared.cached(source, host: nil, width: pixels))
    }

    /// Pixels for the place of a picture on the widest card of this device: one decoded copy serves
    /// every width of the conversation.
    static func pixels(_ files: [MediaFile], _ i: Int) -> Int {
        #if os(iOS)
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let width: CGFloat = phone ? 426 : MediaCardMetrics.maxWidth, scale: CGFloat = phone ? 3 : 2
        #else
        let width = MediaCardMetrics.maxWidth, scale: CGFloat = 2
        #endif
        let place = files.count == 1
            ? MediaLayout.single(aspect: files[i].aspect, width: width).size
            : MediaLayout.group(files.map(\.aspect), width: width).tiles[i].size
        return MarkdownImageLoader.bucket(Int((max(place.width, place.height * files[i].aspect) * scale).rounded(.up)))
    }

    var body: some View {
        MediaWait(waiting: image == nil && problem == nil) { waiting in
            Color.clear
                .overlay {
                    if waiting {
                        MediaRing(part: MarkdownMediaProgress.shared.fraction[key] ?? 0, color: DataSurface.secondary(scheme))
                    } else if let image {
                        Image(decorative: image.cgImage, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .transition(.opacity)
                    }
                }
                .clipped()
                .animation(FMotion.fade, value: waiting)
                .animation(FMotion.fade, value: image == nil)
        }
        .task(id: "\(key)|\(problem == nil)|\(source)") { await load() }
        .onChange(of: store?.isConnected) { _, back in
            if back == true, let now = problem, !now.isFinal { problem = nil }
        }
    }

    private var key: String { MarkdownImageLoader.imageKey(source, host: nil, width: pixels) }

    private func load() async {
        guard image == nil, problem == nil else { return }
        let meta = MarkdownMediaMeta(name: file.filename, width: file.width, height: file.height, bytes: bytes, version: nil)
        do {
            image = try await MarkdownImageLoader.shared.image(source, host: nil, width: pixels, meta: meta)
        } catch is CancellationError {
            // Scrolled away: the next time goes on from what is on disk.
        } catch {
            if !Task.isCancelled { problem = MarkdownMediaError.from(error) }
        }
    }
}

extension MarkdownMediaError {
    /// Asking again would get the same answer.
    var isFinal: Bool { reason == "gone" || reason == "undecodable" }
}

extension MediaFile {
    var source: MarkdownMediaSource {
        switch place {
        case .daemon(let ref): .media(ref)
        case .url(let url): url.isFileURL ? .local(url) : .web(url)
        case .host(let path): .host(path: path)
        }
    }

    var bytes: Int64 { if case .daemon(let ref) = place { ref.size } else { 0 } }

    /// The whole file when it is on this device already.
    var here: URL? {
        switch place {
        case .daemon(let ref): MediaFileCache.shared.ready(ref)
        case .url(let url): url.isFileURL ? url : nil
        case .host: nil
        }
    }
}
