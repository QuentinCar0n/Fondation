import FondationKit
import SwiftUI
import UIKit

// Bande de puces au-dessus du composer (#25) :
// - une seule liste : pièces prêtes, puis envois en cours, puis collages en préparation. Une puce garde
//   son identité quand son envoi se termine (MobileAttachmentMedia.chipOrigin) : elle ne disparaît plus
//   pour réapparaître en pièce prête, elle reste en place et passe de l'anneau à la coche. Les deux états
//   sont donc une seule vue : deux branches d'un `switch` joueraient le retrait puis l'ajout ;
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

    /// One chip of the row: an upload, then the same chip once its file is a draft attachment.
    private struct Chip: Identifiable {
        let id: String
        var asset: AssetRef?
        var upload: MobileScreensUploadQueue.Item?
    }

    private var chips: [Chip] {
        assets.map { Chip(id: chipID($0), asset: $0) } + queue.items.map { Chip(id: MobileAttachmentMedia.uploadKey($0.id), upload: $0) }
    }

    private func chipID(_ a: AssetRef) -> String { media.chipOrigin[a.hashBlake3] ?? a.hashBlake3 }

    private var identity: [String] { chips.map(\.id) + ["preparing:\(queue.preparing)"] }

    static let insertion: AnyTransition = .asymmetric(
        insertion: .scale(scale: 0.25, anchor: .bottom).combined(with: .opacity).combined(with: .offset(y: 28)),
        removal: .scale(scale: 0.4).combined(with: .opacity))

    private var transition: AnyTransition { reduceMotion ? .opacity : Self.insertion }

    /// The whole row, with the first attachment and after the last one: the composer grows or shrinks around it.
    @MainActor static var strip: AnyTransition {
        MobileMotion.reduced ? .opacity : .scale(scale: 0.9, anchor: .bottomLeading).combined(with: .opacity)
    }

    var body: some View {
        HStack(spacing: 10) {
            ForEach(chips) { chipView($0) }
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
                .imageZoomDestination(chipID(t.asset), in: zoom)
        }
    }

    private func chipView(_ chip: Chip) -> some View {
        let a = chip.asset, item = chip.upload
        return MobileAttachmentChip(filename: a?.filename ?? item?.filename ?? "", mime: a?.mime ?? item?.mime ?? "",
                                    sizeBytes: a?.sizeBytes ?? UInt64(item?.data.count ?? 0),
                                    thumb: media.thumb(a?.hashBlake3 ?? chip.id), state: phase(chip), floating: floating,
                                    onTap: { tapped(chip) }, onRemove: { remove(chip) })
            .matchedTransitionSource(id: chip.id, in: zoom) { $0.clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous)) }
            .task(id: a?.hashBlake3 ?? chip.id) {
                if let a {
                    await media.loadThumb(a, store: store)
                } else if let item, item.mime.hasPrefix("image/") {
                    await media.makeThumb(key: chip.id, data: item.data)
                }
            }
            .contextMenu {
                if let a {
                    Button { previewing = MobileAttachmentPreviewTarget(asset: a) } label: { Label("Preview", systemImage: "eye") }
                    Button(role: .destructive) { remove(chip) } label: { Label("Remove", systemImage: "trash") }
                }
            }
            .transition(transition)
    }

    private func phase(_ chip: Chip) -> MobileAttachmentChip.Phase {
        if let a = chip.asset { return media.justUploaded.contains(a.hashBlake3) ? .done : .ready }
        guard let item = chip.upload else { return .ready }
        if item.ref != nil { return .done }
        return item.failed.map { .failed($0) } ?? .uploading(item.progress)
    }

    private func tapped(_ chip: Chip) {
        if let a = chip.asset { previewing = MobileAttachmentPreviewTarget(asset: a) } else if let item = chip.upload, item.failed != nil { onRetry(item.id) }
    }

    private func remove(_ chip: Chip) {
        withAnimation(MobileMotion.spring) {
            if let a = chip.asset { onRemove(a) } else if let item = chip.upload { queue.remove(item.id) }
        }
    }
}
