import SwiftUI

// The card of an artifact in the conversation (#30), direction "Cover"
// (docs/design/2026-12-23-artifacts-directions.md): a still picture of the page, then one line with
// its title and its type or state. A new version changes the same card. A tap opens the viewer.

enum ArtifactCardMetrics {
    /// Height of the picture for a card of this width: the shape stays the same from card to card.
    static func pictureHeight(_ width: CGFloat) -> CGFloat { min((width * 0.62).rounded(), 300) }
    /// The page is drawn a little wider than the card, so a whole chart fits in the picture.
    static let overview: CGFloat = 1.15
    /// A larger text would leave one title in the picture. The line under it has the full size.
    static let maxTextScale = 1.4
    /// Never taller than the page drawn for it: two cards side by side have less room than one.
    static func smallPictureHeight(_ width: CGFloat) -> CGFloat { min((width * 0.62).rounded(.down), 118) }
    static let spacing: CGFloat = 8
    static let ghostRadius: CGFloat = 4
}

/// The place of the picture. Its height comes from the width it is offered, in the same pass: the
/// lists of the conversation measure a row once, before any size read back from the screen.
struct ArtifactCoverFrame: Layout {
    let large: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 340, height: 0)).width
        return CGSize(width: width, height: large ? ArtifactCardMetrics.pictureHeight(width) : ArtifactCardMetrics.smallPictureHeight(width))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}

/// What the line under the picture says at its end.
enum ArtifactCardStatus: Equatable {
    case kind(String)
    case working(String)
    /// The last good version stays on the card.
    case stale
    /// Nothing to show: the picture's place says why.
    case broken

    static func of(_ card: ArtifactCardDTO, pictureFailed: Bool) -> ArtifactCardStatus {
        switch card.phase {
        case .creating: .working("Creating")
        case .updating: .working("Updating")
        case .failed: card.hasPage ? .stale : .broken
        case .ready: pictureFailed ? .broken : .kind(card.contentKind.title)
        }
    }

    var text: String? {
        switch self {
        case .kind(let s), .working(let s): s
        case .stale: "Not updated"
        case .broken: nil
        }
    }

    var retries: Bool { self == .stale || self == .broken }
}

/// The artifacts of one message: one large card, then smaller ones.
public struct ArtifactCardGroup: View, Equatable {
    nonisolated public static func == (a: Self, b: Self) -> Bool { a.items == b.items }

    let items: [TurnItem]
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: CGFloat = 0

    public init(items: [TurnItem]) { self.items = items }

    public var body: some View {
        VStack(spacing: ArtifactCardMetrics.spacing) {
            let rows = ArtifactGroupLayout.rows(items.count, stacked: typeSize.isAccessibilitySize)
            ForEach(rows, id: \.first?.index) { row in
                HStack(alignment: .top, spacing: ArtifactCardMetrics.spacing) {
                    ForEach(row, id: \.index) { cell in
                        ArtifactCard(item: items[cell.index], size: cell.size, pageWidth: width)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width = $0 }
        .padding(.vertical, 4)
    }
}

struct ArtifactCard: View {
    let item: TurnItem
    let size: ArtifactGroupLayout.Size
    /// Width of the conversation column: every card draws its page at this width.
    let pageWidth: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.timelineStore) private var store
    private var textScale = ArtifactTextScale()
    @State private var picture: CGImage?
    @State private var pictureKey = ""
    @State private var failedKey: String?
    @State private var attempt = 0
    @State private var asking = false

    init(item: TurnItem, size: ArtifactGroupLayout.Size, pageWidth: CGFloat) {
        self.item = item
        self.size = size
        self.pageWidth = pageWidth
    }

    private var card: ArtifactCardDTO {
        item.kind.artifact ?? ArtifactCardDTO(id: item.id, kind: "page", state: "ready", version: 1, versionCount: 1)
    }
    private var title: String { item.kind.title.flatMap { $0.isEmpty ? nil : $0 } ?? card.contentKind.title }

    private var request: ArtifactPictureRequest? {
        guard card.hasPage, let html = item.kind.html, !html.isEmpty, pageWidth > 80 else { return nil }
        return ArtifactPictureRequest(artifact: card.id, version: card.version, html: html,
                                      size: CGSize(width: (pageWidth * ArtifactCardMetrics.overview).rounded(),
                                                   height: (ArtifactCardMetrics.pictureHeight(pageWidth) * ArtifactCardMetrics.overview).rounded()),
                                      scale: displayScale, look: .now(scheme, textScale: min(textScale.value, ArtifactCardMetrics.maxTextScale)))
    }

    var body: some View {
        let request = request
        let key = request?.key ?? ""
        // A picture already made shows at once, without a frame of empty card.
        let shown = ArtifactPictures.shared.ready(key) ?? (card.hasPage ? picture : nil)
        let status = ArtifactCardStatus.of(card, pictureFailed: failedKey == key && shown == nil && request != nil)
        content(shown, status)
            .task(id: "\(key)#\(attempt)") { await load(request, key) }
            .onChange(of: item.updatedAtMs) { asking = false }
            .animation(FMotion.fade, value: status)
    }

    private func load(_ request: ArtifactPictureRequest?, _ key: String) async {
        guard let request, pictureKey != key else { return }
        // A column being resized asks for many widths: only the last one is drawn.
        if picture != nil, ArtifactPictures.shared.ready(key) == nil { try? await Task.sleep(for: .milliseconds(250)) }
        guard !Task.isCancelled else { return }
        let made = await ArtifactPictures.shared.picture(request)
        guard !Task.isCancelled else { return }
        if let made {
            picture = made
            pictureKey = key
            failedKey = nil
        } else {
            failedKey = key
        }
    }

    // MARK: Drawing

    private func content(_ shown: CGImage?, _ status: ArtifactCardStatus) -> some View {
        Button(action: open) {
            VStack(spacing: 0) {
                ArtifactCoverFrame(large: size == .large) {
                    cover(shown, status).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .clipped()
                Rectangle().fill(DataSurface.hairline(scheme)).hairlineHeight()
                ArtifactCaption(title: title, status: status, compact: size == .half)
                Spacer(minLength: 0)
            }
            .dataCardSurface(scheme)
            .clipShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
        }
        .buttonStyle(DataCardPressStyle())
        .disabled(!card.hasPage || store == nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken(status))
        .accessibilityAddTraits(card.hasPage ? .isButton : [])
        .accessibilityAction { open() }
        .accessibilityValue(card.version > 1 ? "Version \(card.version)" : "")
        .accessibilityIdentifier("fd.artifact.card")
        .overlayPreferenceValue(ArtifactRetryPlace.self) { place in
            GeometryReader { g in
                if status.retries, let place {
                    let r = g[place]
                    retryButton.position(x: r.midX, y: r.midY)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func cover(_ shown: CGImage?, _ status: ArtifactCardStatus) -> some View {
        ZStack {
            FStyle.hex(DataSurface.pageHex(scheme))
            if status == .broken {
                ArtifactCoverNote(text: card.phase == .failed ? card.error ?? "This page could not be made." : "Preview did not load",
                                  compact: size != .large)
            } else if card.phase == .creating {
                ArtifactGhost(kind: card.contentKind)
            } else if let shown {
                ArtifactPicture(id: item.id, image: shown)
            } else {
                ArtifactGhost(kind: card.contentKind)
            }
        }
    }

    /// Asked, or waiting in the outbox for the connection. The conversation says so in its own row.
    private var asked: Bool {
        asking || (card.phase == .failed && MessageOutbox.shared.artifactChange(card.id, in: item.threadId) != nil)
    }

    private var retryButton: some View {
        let asked = asked
        return Button(action: retry) {
            Text("Retry").textFont(15, weight: .semibold)
                .foregroundStyle(FStyle.hex(ArtifactTokens.linkHex(scheme)))
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(minHeight: ArtifactCaption.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(asked)
        .opacity(asked ? 0.4 : 1)
        .accessibilityLabel("Retry \(title)")
        .accessibilityIdentifier("fd.artifact.retry")
    }

    private func spoken(_ status: ArtifactCardStatus) -> String {
        var parts = [title, card.contentKind.title]
        if case .kind = status {} else if let text = status.text { parts.append(text) }
        if let error = card.error, card.phase == .failed { parts.append(error) } else if status == .broken { parts.append("Preview did not load") }
        return parts.joined(separator: ", ")
    }

    // MARK: Actions

    private func open() {
        guard card.hasPage, let store else { return }
        // Text larger than the picture's would jump when the live page takes its place.
        let same = textScale.value <= ArtifactCardMetrics.maxTextScale
        let shown = same ? request.flatMap { ArtifactPictures.shared.ready($0.key) } : nil
        ArtifactViewerPresenter.open(item, store: store, picture: shown, card: request)
    }

    /// A picture that did not load is drawn again. A page the agent could not make goes back to the agent.
    private func retry() {
        guard card.phase == .failed, let store else {
            failedKey = nil
            attempt += 1
            return
        }
        asking = true
        let words = ArtifactReference(id: card.id, version: card.version, title: title).message("Try again.")
        Task {
            var m = OutboxMessage(threadId: item.threadId, text: words)
            if await store.askArtifactChange(&m) != .sent { asking = false }
        }
    }
}

/// Where the line under the picture leaves room for Retry.
private struct ArtifactRetryPlace: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// Title, then the type or the state. The title wraps, and the rest goes under it, when the text is large.
struct ArtifactCaption: View {
    static let height: CGFloat = 44
    let title: String
    let status: ArtifactCardStatus
    let compact: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    name.lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                    trailing.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { name.fixedSize(); Spacer(minLength: 0); trailing.fixedSize() }
                    if compact {
                        VStack(alignment: .leading, spacing: 2) {
                            name.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            trailing.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    HStack(spacing: 8) { name.lineLimit(2); Spacer(minLength: 0); trailing.fixedSize() }
                }
            }
        }
        .padding(.horizontal, compact ? 12 : 14)
        .padding(.vertical, 8)
        .frame(minHeight: Self.height)
    }

    private var name: some View {
        Text(title).textFont(15, weight: .semibold)
            .foregroundStyle(DataSurface.primary(scheme))
            .multilineTextAlignment(.leading)
    }

    private var trailing: some View {
        HStack(spacing: 6) {
            if case .working = status { ProgressView().controlSize(.mini) }
            if let text = status.text {
                Text(text).textFont(15).foregroundStyle(FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
            }
            // The room of the Retry button, which is its own target over the card.
            if status.retries {
                Text("Retry").textFont(15, weight: .semibold).hidden()
                    .anchorPreference(key: ArtifactRetryPlace.self, value: .bounds) { $0 }
                    .padding(.leading, status.text == nil ? 0 : 8)
            }
        }
    }
}

/// Why there is no picture.
private struct ArtifactCoverNote: View {
    let text: String
    let compact: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").glyphFont(20)
            Text(text).textFont(15).multilineTextAlignment(.center).lineLimit(compact ? 3 : 5).minimumScaleFactor(0.7)
        }
        .foregroundStyle(FStyle.hex(ArtifactTokens.secondaryHex(scheme)))
        .padding(.horizontal, 16)
    }
}

/// The place of a page that is being made: still, in the shape of what is coming.
private struct ArtifactGhost: View {
    let kind: ArtifactKind
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { g in
            switch kind {
            case .chart, .dashboard: bars(g.size)
            default: lines(g.size)
            }
        }
        .padding(16)
        .foregroundStyle(DataSurface.primary(scheme).opacity(scheme == .dark ? 0.14 : 0.1))
        .accessibilityHidden(true)
    }

    private func bars(_ s: CGSize) -> some View {
        HStack(alignment: .bottom, spacing: 10) {
            ForEach(Array([0.42, 0.58, 0.34, 0.68, 0.52, 0.74, 0.5].enumerated()), id: \.offset) { _, h in
                RoundedRectangle(cornerRadius: ArtifactCardMetrics.ghostRadius, style: .continuous).frame(height: s.height * h)
            }
        }
        .frame(width: s.width, height: s.height, alignment: .bottom)
    }

    private func lines(_ s: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array([0.5, 1, 0.92, 0.97, 0.7, 1, 0.84].prefix(max(2, Int(s.height / 24))).enumerated()), id: \.offset) { i, w in
                Capsule().frame(width: s.width * w, height: i == 0 ? 16 : 10)
            }
        }
        .frame(width: s.width, height: s.height, alignment: .topLeading)
    }
}

// MARK: - The picture

#if os(iOS)
/// A UIKit view, so the viewer can grow out of it and go back into it.
struct ArtifactPicture: UIViewRepresentable {
    let id: String
    let image: CGImage

    func makeUIView(context: Context) -> ArtifactPictureView { ArtifactPictureView() }
    func updateUIView(_ v: ArtifactPictureView, context: Context) {
        v.show(image)
        ArtifactZoomSources.shared.register(id, v)
    }
}

final class ArtifactPictureView: UIView {
    private let picture = UIImageView()

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        isUserInteractionEnabled = false
        addSubview(picture)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ image: CGImage) {
        guard picture.image?.cgImage !== image else { return }
        let next = UIImage(cgImage: image)
        if picture.image == nil || window == nil {
            picture.image = next
        } else {
            UIView.transition(with: picture, duration: 0.18, options: [.transitionCrossDissolve, .allowUserInteraction]) { self.picture.image = next }
        }
        setNeedsLayout()
    }

    /// As wide as the card, from the top of the page.
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let s = picture.image?.size, s.width > 0 else { return }
        picture.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.width * s.height / s.width)
    }
}

/// The picture on screen of each card, for the zoom of the viewer.
@MainActor
final class ArtifactZoomSources {
    static let shared = ArtifactZoomSources()
    private let views = NSMapTable<NSString, ArtifactPictureView>.strongToWeakObjects()

    func register(_ id: String, _ view: ArtifactPictureView) { views.setObject(view, forKey: id as NSString) }

    /// Nil when the card is not in a window: the viewer then opens and closes without the zoom.
    func view(_ id: String) -> UIView? {
        guard let v = views.object(forKey: id as NSString), v.window != nil else { return nil }
        return v
    }
}
#else
struct ArtifactPicture: View {
    let id: String
    let image: CGImage

    var body: some View {
        GeometryReader { g in
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: g.size.width, height: g.size.width * CGFloat(image.height) / CGFloat(max(image.width, 1)))
        }
    }
}
#endif
