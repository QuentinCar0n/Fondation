import FondationKit
import SwiftUI
import UIKit

// Bande de puces au-dessus du composer (#25) :
// - une seule liste : pièces prêtes, puis celles qu'on lit ou qu'on envoie. Une puce garde son identité du
//   choix du fichier à la pièce prête (MobileAttachmentMedia.chipOrigin) : elle ne disparaît plus pour
//   réapparaître, elle reste en place et passe de l'anneau à la coche. Ces états sont donc une seule vue :
//   deux branches d'un `switch` joueraient le retrait puis l'ajout ;
// - ajout : la vignette monte et grandit depuis le bas (le plateau) avec un ressort ; retrait : les autres
//   glissent à leur place ; ouverture : zoom de la vignette vers le plein écran, et retour ;
// - Réduire les animations : fondus seuls, ni zoom ni déplacement.

struct MobileAttachmentChipRow: View {
    let store: FondationStoreViewModel
    let queue: MobileScreensUploadQueue
    /// Puces posées hors du composer (composer replié) : chacune porte son verre.
    var floating = false
    @Namespace private var zoom
    @State private var previewing: MobileAttachmentPreviewTarget?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var media = MobileAttachmentMedia.shared

    init(store: FondationStoreViewModel, queue: MobileScreensUploadQueue, floating: Bool = false) {
        self.store = store
        self.queue = queue
        self.floating = floating
    }

    /// One chip of the row: a file being read, its upload, then the same chip once it is a draft attachment.
    struct Chip: Identifiable {
        let id: String
        var asset: AssetRef?
        var upload: MobileScreensUploadQueue.Item?
    }

    /// An upload that ended while an earlier one goes on is a file already: with its asset, its chip keeps its
    /// thumbnail and opens (#25).
    static func chips(_ queue: MobileScreensUploadQueue) -> [Chip] {
        queue.files.map { Chip(id: chipID($0), asset: $0) }
            + queue.items.map { Chip(id: MobileAttachmentMedia.uploadKey($0.id), asset: $0.ref, upload: $0) }
    }

    private static func chipID(_ a: AssetRef) -> String {
        MobileAttachmentMedia.shared.chipOrigin[a] ?? "\(a.hashBlake3) \(a.filename)"
    }

    private var chips: [Chip] { Self.chips(queue) }

    private var identity: [String] { chips.map(\.id) }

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
        }
        .padding(.vertical, 8)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : MobileMotion.bounce, value: identity)
        .haptic(trigger: identity.count) { old, new in new > old ? .tap : nil }
        .fullScreenCover(item: $previewing) { t in
            if isImage(t.asset) {
                ImageZoomCover(Self.chipID(t.asset), in: zoom, onClosed: { previewing = nil }) { close in
                    MobileAttachmentPreviewScreen(store: store, asset: t.asset, onRemove: { queue.remove(t.asset) }, onClose: close)
                }
            } else {
                MobileAttachmentPreviewScreen(store: store, asset: t.asset, onRemove: { queue.remove(t.asset) }, onClose: { _ in withoutImageSlide { previewing = nil } })
                    .imageZoomDestination(Self.chipID(t.asset), in: zoom)
            }
        }
    }

    private func chipView(_ chip: Chip) -> some View {
        let a = chip.asset, item = chip.upload
        return MobileAttachmentChip(filename: a?.filename ?? item?.filename ?? "", mime: a?.mime ?? item?.mime ?? "",
                                    sizeBytes: a?.sizeBytes ?? UInt64(item?.data.count ?? 0),
                                    thumb: media.thumb(a?.hashBlake3 ?? chip.id), state: phase(chip), floating: floating,
                                    onTap: { tapped(chip) }, onRemove: { remove(chip) })
            .imageZoomSource(chip.id, in: zoom, cornerRadius: 14)
            .matchedTransitionSource(id: chip.id, in: zoom) { $0.clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous)) }
            .task(id: a?.hashBlake3 ?? (item?.reading == true ? "" : chip.id)) {
                if let a {
                    await media.loadThumb(a, store: store)
                } else if let item, !item.reading, item.mime.hasPrefix("image/") {
                    await media.makeThumb(key: chip.id, data: item.data)
                }
            }
            .contextMenu {
                if let a {
                    Button { preview(a) } label: { Label("Preview", systemImage: "eye") }
                    Button(role: .destructive) { remove(chip) } label: { Label("Remove", systemImage: "trash") }
                }
            }
            .transition(transition)
    }

    private func phase(_ chip: Chip) -> MobileAttachmentChip.Phase {
        if let a = chip.asset { return media.justUploaded.contains(a.hashBlake3) ? .done : .ready }
        guard let item = chip.upload else { return .ready }
        if item.reading { return .reading }
        return item.failed.map { .failed($0) } ?? .uploading(item.progress)
    }

    private func isImage(_ a: AssetRef) -> Bool { AttachmentKind.of(a) == .image }

    private func preview(_ a: AssetRef) {
        let show = { previewing = MobileAttachmentPreviewTarget(asset: a) }
        if isImage(a) { withImageZoom(show) } else { withoutImageSlide(show) }
    }

    private func tapped(_ chip: Chip) {
        if let a = chip.asset { preview(a) } else if let item = chip.upload, item.failed != nil { queue.retry(store: store, id: item.id) }
    }

    private func remove(_ chip: Chip) {
        withAnimation(MobileMotion.spring) {
            if let a = chip.asset {
                queue.remove(a)
            } else if let item = chip.upload {
                W4RawAudio.shared.done(item.filename) // thrown away on purpose: it does not come back (#18)
                queue.remove(item.id)
            }
        }
    }
}
