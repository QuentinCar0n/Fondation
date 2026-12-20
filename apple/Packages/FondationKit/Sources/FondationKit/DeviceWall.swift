import Foundation
import SwiftUI

// Mur « Live devices » : tous les appareils allumés en direct, côte à côte, comme une salle de
// contrôle. Chaque vignette a son propre flux H.264 à faible cadence (profil `tile`) ; un clic
// ouvre l'appareil en pleine cadence, et la barre de saut (`DeviceJumpBar`) garde les autres
// appareils visibles en mini aperçus (profil `peek`) pour passer de l'un à l'autre d'un clic.
//
// Le démon encode chaque appareil au niveau de son spectateur le plus exigeant : une vignette
// ne dégrade jamais la vue ouverte, et un appareil que plus personne ne regarde s'arrête.
// Une vignette hors écran (grille paresseuse) ferme son flux.

/// Règles pures du mur (testées).
public enum DeviceWall {
    /// Appareils montrés sur le mur : allumés, l'ordre de la liste gardé.
    public static func live(_ devices: [DeviceInfo]) -> [DeviceInfo] {
        devices.filter { $0.state == "Booted" }
    }

    /// Appareil voisin pour le saut rapide (`step` = +1 suivant, -1 précédent), en boucle.
    public static func neighbor(of id: String?, in devices: [DeviceInfo], step: Int) -> String? {
        guard !devices.isEmpty else { return nil }
        guard let id, let i = devices.firstIndex(where: { $0.id == id }) else { return devices.first?.id }
        let n = devices.count
        return devices[((i + step) % n + n) % n].id
    }

    /// Système lisible : « iOS 27.2.iPhone19.4 » (runtime d'un modèle particulier) devient
    /// « iOS 27.2 ». Les composants numériques de la version sont gardés.
    public static func runtimeLabel(_ runtime: String) -> String {
        let parts = runtime.split(separator: ".", omittingEmptySubsequences: false)
        guard let head = parts.first else { return runtime }
        var kept = [head]
        for p in parts.dropFirst() {
            guard !p.isEmpty, p.allSatisfy(\.isNumber) else { break }
            kept.append(p)
        }
        return kept.joined(separator: ".")
    }

    /// Ligne d'état d'une vignette : système, app au premier plan, cadence mesurée.
    public static func status(runtime: String, foregroundApp: String?, fps: Double?) -> String {
        var parts = [runtimeLabel(runtime)]
        if let app = foregroundApp?.trimmingCharacters(in: .whitespaces), !app.isEmpty {
            parts.append(app.split(separator: ".").last.map(String.init) ?? app)
        }
        if let fps, fps >= 0.5 { parts.append("\(Int(fps.rounded())) fps") }
        return parts.joined(separator: " · ")
    }

    /// Largeur minimale d'une vignette : un appareil seul s'affiche plus grand.
    public static func minimumTileWidth(count: Int) -> CGFloat {
        count <= 1 ? 220 : 150
    }
}

// MARK: - Écran en direct d'une vignette

/// Écran d'un appareil sans interaction : vidéo H.264 (iOS) ou frames JPEG espacées (Android).
struct DeviceLiveThumb: View {
    @Bindable var store: FondationStoreViewModel
    let device: DeviceInfo
    let profile: DeviceVideoStream.Profile
    var cornerRadius: CGFloat = 14
    @Binding var fps: Double?
    @State private var video: DeviceVideoStream?
    @State private var frame: DevicePlatformImage?

    private var aspect: CGFloat {
        if let v = video?.videoSize, v.height > 0 { return v.width / v.height }
        if let f = frame, f.size.height > 0 { return f.size.width / f.size.height }
        return 0.46
    }

    var body: some View {
        ZStack {
            Color(white: 0.06)
            if let video, video.state == .live {
                DeviceVideoLayerView(stream: video)
            } else if let frame {
                #if os(macOS)
                Image(nsImage: frame).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                #else
                Image(uiImage: frame).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                #endif
            } else {
                ProgressView().controlSize(.small).tint(.white.opacity(0.6))
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onChange(of: video?.fps) { _, f in fps = f }
        .task(id: device.id) { await run() }
    }

    private func run() async {
        let live: DeviceVideoStream? = device.platform == "android" ? nil : store.deviceVideoStream(device.id, profile: profile)
        video = live
        live?.start()
        defer { live?.stop() }
        var tag: String?
        // Frames JPEG tant que la vidéo n'est pas en direct (Android : toujours), espacées.
        let gap: Duration = profile == .peek ? .seconds(1) : .milliseconds(350)
        while !Task.isCancelled {
            if live?.state == .live {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            if case .frame(let d, let t) = await store.fetchDeviceFrame(device.id, since: tag, waitMs: 1200) {
                if let img = await Task.detached(priority: .utility, operation: { DeviceFrameDecoder.decode(d) }).value {
                    var tx = Transaction(); tx.disablesAnimations = true
                    withTransaction(tx) { frame = img }
                    tag = t
                }
            }
            try? await Task.sleep(for: gap)
        }
    }
}

// MARK: - Mur

public struct DeviceWallView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let devices: [DeviceInfo]
    let onOpen: (DeviceInfo) -> Void

    public init(store: FondationStoreViewModel, devices: [DeviceInfo], onOpen: @escaping (DeviceInfo) -> Void) {
        self.store = store
        self.devices = devices
        self.onOpen = onOpen
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(FStyle.done).frame(width: 7, height: 7)
                Text("Live devices").font(.system(size: 14)).foregroundStyle(FStyle.text(scheme))
                Text("\(devices.count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(FStyle.textMuted(scheme))
                Spacer()
                #if os(macOS)
                Text("Click a screen to open it").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                #else
                Text("Tap a screen to open it").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                #endif
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: DeviceWall.minimumTileWidth(count: devices.count), maximum: 280),
                                         spacing: 14, alignment: .top)],
                      alignment: .leading, spacing: 16) {
                ForEach(devices) { dev in
                    DeviceWallTile(store: store, device: dev) { onOpen(dev) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Live devices")
    }

}

struct DeviceWallTile: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let device: DeviceInfo
    let onOpen: () -> Void
    @State private var fps: Double?
    @State private var hover = false

    private var detail: DeviceDetail? { store.deviceDetails[device.id] }
    private var lastEvent: DeviceEvent? { store.deviceEvents[device.id]?.last }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 7) {
                DeviceLiveThumb(store: store, device: device, profile: .tile, fps: $fps)
                    .frame(maxWidth: .infinity)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(hover ? FStyle.accent(scheme) : FStyle.cardBorder(scheme), lineWidth: hover ? 2 : 1)
                    )
                    .shadow(color: .black.opacity(hover ? 0.3 : 0.15), radius: hover ? 10 : 5, y: 3)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Image(systemName: device.platform == "android" ? "smartphone" : (device.name.contains("iPad") ? "ipad" : "iphone"))
                            .font(.system(size: 10))
                        Text(device.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    }
                    .foregroundStyle(FStyle.textStrong(scheme))
                    Text(DeviceWall.status(runtime: device.runtime, foregroundApp: detail?.foregroundApp, fps: fps))
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
                    if let e = lastEvent {
                        Text(e.summary).font(.system(size: 11))
                            .foregroundStyle(e.ok ? FStyle.textDim(scheme) : FStyle.removed).lineLimit(1)
                    }
                }
                .padding(.horizontal, 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Open \(device.name)")
        .accessibilityLabel("Open \(device.name)")
        .accessibilityValue(DeviceWall.status(runtime: device.runtime, foregroundApp: detail?.foregroundApp, fps: fps))
        .task(id: device.id) {
            // État par appareil (app au premier plan, dernière action) : lent, toutes les 10 s.
            while !Task.isCancelled {
                await store.refreshDeviceDetail(device.id)
                await store.refreshDeviceEvents(device.id)
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}

// MARK: - Barre de saut

/// Autres appareils allumés en mini aperçus au-dessus de l'appareil ouvert : un clic y saute.
/// Sur Mac, ⌃⌥← et ⌃⌥→ passent au précédent ou au suivant.
public struct DeviceJumpBar: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let current: DeviceInfo
    let onWall: () -> Void

    public init(store: FondationStoreViewModel, current: DeviceInfo, onWall: @escaping () -> Void) {
        self.store = store
        self.current = current
        self.onWall = onWall
    }

    private var live: [DeviceInfo] { DeviceWall.live(store.devices) }

    public var body: some View {
        HStack(spacing: 8) {
            Button(action: onWall) {
                Image(systemName: "square.grid.2x2").font(.system(size: 12)).foregroundStyle(FStyle.text(scheme))
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 6).fill(FStyle.pill(scheme).opacity(0.6)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("All live devices")
            .accessibilityLabel("All live devices")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(live) { dev in
                        JumpChip(store: store, device: dev, selected: dev.id == current.id) {
                            store.openDeviceId = dev.id
                        }
                    }
                }
            }
            #if os(macOS)
            Button("") { jump(-1) }.keyboardShortcut(.leftArrow, modifiers: [.control, .option]).hidden().frame(width: 0)
            Button("") { jump(1) }.keyboardShortcut(.rightArrow, modifiers: [.control, .option]).hidden().frame(width: 0)
            #endif
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(FStyle.border(scheme)).frame(height: 1) }
    }

    private func jump(_ step: Int) {
        if let id = DeviceWall.neighbor(of: current.id, in: live, step: step), id != current.id {
            store.openDeviceId = id
        }
    }
}

private struct JumpChip: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let device: DeviceInfo
    let selected: Bool
    let action: () -> Void
    @State private var fps: Double?

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                // L'appareil ouvert a déjà son flux plein écran : pas d'aperçu en double.
                Group {
                    if selected {
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(FStyle.accent(scheme).opacity(0.25))
                            .overlay(Image(systemName: "eye").font(.system(size: 8)).foregroundStyle(FStyle.accent(scheme)))
                            .aspectRatio(0.46, contentMode: .fit)
                    } else {
                        DeviceLiveThumb(store: store, device: device, profile: .peek, cornerRadius: 4, fps: $fps)
                    }
                }
                .frame(height: 30)
                Text(device.name).font(.system(size: 12, weight: selected ? .semibold : .regular)).lineLimit(1)
                    .foregroundStyle(selected ? FStyle.textStrong(scheme) : FStyle.text(scheme))
            }
            .padding(.leading, 4).padding(.trailing, 8).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 7).fill(selected ? FStyle.pill(scheme) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(selected ? FStyle.accent(scheme).opacity(0.6) : FStyle.cardBorder(scheme), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(selected ? "\(device.name) (open)" : "Jump to \(device.name)")
        .accessibilityLabel(selected ? "\(device.name), open" : "Jump to \(device.name)")
    }
}
