import FondationKit
import SwiftUI
import UIKit

// Bande de puces au-dessus du composer (#25) :
// - une seule liste : pièces prêtes, puis envois en cours, puis collages en préparation. Une puce garde
//   son identité quand son envoi se termine (MobileAttachmentMedia.chipOrigin) : elle ne disparaît plus
//   pour réapparaître en pièce prête, elle reste en place et passe de l'anneau à la coche ;
// - ajout : la vignette monte et grandit depuis le bas (le plateau) avec un ressort ; retrait : les autres
//   glissent à leur place ; ouverture : zoom de la vignette vers le plein écran, et retour ;
// - Réduire les animations : fondus seuls, ni zoom ni déplacement.

struct MobileAttachmentChipRow: View {
    let store: FondationStoreViewModel
    let queue: MobileScreensUploadQueue
    let assets: [AssetRef]
    /// Puces posées hors du composer (composer replié) : chacune porte son verre.
    var floating = false
    let onRemove: (AssetRef) -> Void
    let onRetry: (UUID) -> Void
    @Namespace private var zoom
    @State private var previewing: MobileAttachmentPreviewTarget?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var media = MobileAttachmentMedia.shared

    init(store: FondationStoreViewModel, queue: MobileScreensUploadQueue, assets: [AssetRef], floating: Bool = false,
         onRemove: @escaping (AssetRef) -> Void, onRetry: @escaping (UUID) -> Void) {
        self.store = store
        self.queue = queue
        self.assets = assets
        self.floating = floating
        self.onRemove = onRemove
        self.onRetry = onRetry
    }

    private enum Chip: Identifiable {
        case asset(AssetRef, id: String)
        case upload(MobileScreensUploadQueue.Item, id: String)
        var id: String {
            switch self {
            case let .asset(_, id): id
            case let .upload(_, id): id
            }
        }
    }

    private var chips: [Chip] {
        assets.map { .asset($0, id: media.chipOrigin[$0.hashBlake3] ?? $0.hashBlake3) } + queue.items.map { .upload($0, id: MobileAttachmentMedia.uploadKey($0.id)) }
    }

    private var identity: [String] { chips.map(\.id) + ["preparing:\(queue.preparing)"] }

    static let insertion: AnyTransition = .asymmetric(
        insertion: .scale(scale: 0.25, anchor: .bottom).combined(with: .opacity).combined(with: .offset(y: 28)),
        removal: .scale(scale: 0.4).combined(with: .opacity))

    private var transition: AnyTransition { reduceMotion ? .opacity : Self.insertion }

    var body: some View {
        HStack(spacing: 10) {
            ForEach(chips) { chip in
                switch chip {
                case let .asset(a, _): assetChip(a)
                case let .upload(item, _): uploadChip(item)
                }
            }
            ForEach(0..<queue.preparing, id: \.self) { _ in
                ProgressView()
                    .frame(width: 60, height: 60)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityElement()
                    .accessibilityLabel("Preparing pasted image")
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 8)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : MobileMotion.bounce, value: identity)
        .haptic(trigger: identity.count) { old, new in new > old ? .tap : nil }
        .fullScreenCover(item: $previewing) { t in
            MobileAttachmentPreviewScreen(store: store, asset: t.asset, onRemove: { onRemove(t.asset) })
                .imageZoomDestination(t.asset.hashBlake3, in: zoom)
        }
    }

    private func uploadChip(_ item: MobileScreensUploadQueue.Item) -> some View {
        let key = MobileAttachmentMedia.uploadKey(item.id)
        return MobileAttachmentChip(filename: item.filename, mime: item.mime, sizeBytes: UInt64(item.data.count),
                                    thumb: media.thumb(key),
                                    state: item.failed.map { .failed($0) } ?? .uploading(item.progress), floating: floating,
                                    onTap: { if item.failed != nil { onRetry(item.id) } },
                                    onRemove: { withAnimation(MobileMotion.spring) { queue.remove(item.id) } })
            .task(id: item.id) { if item.mime.hasPrefix("image/") { await media.makeThumb(key: key, data: item.data) } }
            .transition(transition)
    }

    private func assetChip(_ a: AssetRef) -> some View {
        MobileAttachmentChip(filename: a.filename, mime: a.mime, sizeBytes: a.sizeBytes,
                             thumb: media.thumb(a.hashBlake3),
                             state: media.justUploaded.contains(a.hashBlake3) ? .done : .ready, floating: floating,
                             onTap: { previewing = MobileAttachmentPreviewTarget(asset: a) },
                             onRemove: { withAnimation(MobileMotion.spring) { onRemove(a) } })
            .matchedTransitionSource(id: a.hashBlake3, in: zoom) { $0.clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous)) }
            .task(id: a.hashBlake3) { await media.loadThumb(a, store: store) }
            .contextMenu {
                Button { previewing = MobileAttachmentPreviewTarget(asset: a) } label: { Label("Preview", systemImage: "eye") }
                Button(role: .destructive) { withAnimation(MobileMotion.spring) { onRemove(a) } } label: {
                    Label("Remove", systemImage: "trash")
                }
            }
            .transition(transition)
    }
}
