import SwiftUI
import UniformTypeIdentifiers
import WebKit

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif


// ── 6. Device (fixe : liste, vue ouverte + rail, feuille Tools) ──

/// Capture de parité : FONDATION_DEVICE_OPEN=<udid|first>, FONDATION_DEVICE_TOOLS=1,
/// FONDATION_DEVICE_MENU=more|textsize, FONDATION_DEVICE_LOG=1.
private enum DeviceDebug {
    static let env = ProcessInfo.processInfo.environment
    static var open: String? { env["FONDATION_DEVICE_OPEN"] }
    static var tools: Bool { env["FONDATION_DEVICE_TOOLS"] == "1" }
    static var log: Bool { env["FONDATION_DEVICE_LOG"] == "1" }
    static var menu: DeviceRailMenu? { env["FONDATION_DEVICE_MENU"].flatMap(DeviceRailMenu.init(rawValue:)) }
}

private enum DeviceRailMenu: String { case more, textsize }

/// Petit bouton bordé (`variant="outline"`), tailles `sm` (28) et `xs` (24).
struct DevOutlineButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    let title: String
    var icon: String? = nil
    var small = false
    var ghost = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: small ? 10 : 11.5, weight: .medium)) }
                Text(title).font(.system(size: small ? 12 : 13.5, weight: .medium))
            }
            .foregroundStyle(FStyle.textStrong(scheme))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, small ? 8 : 10)
            .frame(height: small ? 24 : 28)
            .background(RoundedRectangle(cornerRadius: 6).fill(ghost ? Color.clear : FStyle.cardBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(ghost ? Color.clear : FStyle.cardBorder(scheme), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.5)
    }
}

private struct DevFrameImage: View {
    let data: Data?
    var body: some View {
        #if os(macOS)
        if let d = data, let img = NSImage(data: d) {
            Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        } else {
            Color(white: 0.08)
        }
        #else
        if let d = data, let img = UIImage(data: d) {
            Image(uiImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        } else {
            Color(white: 0.08)
        }
        #endif
    }
}

public struct DeviceSurfaceView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable public var store: FondationStoreViewModel
    public var onClose: (() -> Void)?
    @State private var error: String?
    @State private var busy: Set<String> = []
    @State private var starting: [String] = []
    @State private var warningDismissed: String?
    @State private var showDetails = false
    @State private var showErrorDetails = false
    @State private var retrying = false
    @State private var didApplyDebug = false
    @State private var toolchain: DeviceToolchainStatus?
    @State private var installing = false
    /// Assistant "Set up devices" : affiché tant qu'il n'a pas été terminé (FONDATION_DEVICE_SETUP=1 le force,
    /// =0 le saute : le banc E2E arrive directement sur la liste).
    @State private var showSetup = ProcessInfo.processInfo.environment["FONDATION_DEVICE_SETUP"].map { $0 == "1" }
        ?? !UserDefaults.standard.bool(forKey: "pref.devices.setupDone")

    public init(store: FondationStoreViewModel, onClose: (() -> Void)? = nil) {
        self.store = store
        self.onClose = onClose
    }

    private var running: [DeviceInfo] { store.devices.filter { $0.state == "Booted" } }
    private var openDevice: DeviceInfo? { store.openDeviceId.flatMap { id in store.devices.first { $0.id == id } } }

    public var body: some View {
        VStack(spacing: 0) {
            banners
            if showSetup && store.openDeviceId == nil {
                DeviceSetupView(store: store) { showSetup = false }
            } else if let dev = openDevice, dev.state == "Booted" {
                DeviceOpenView(store: store, device: dev, onClose: {
                    store.openDeviceId = nil
                    onClose?()
                }, onPowerOff: {
                    Task { await stop([dev]) }
                })
                .id(dev.id)
            } else if let id = store.openDeviceId {
                openingStage(id)
            } else {
                list
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.panel.device.view")
        .task {
            await store.refreshDevices()
            applyDebug()
            Task { await store.refreshDeviceHosts() } // SSH hosts can take seconds: off the polling loop
            toolchain = await store.deviceToolchain()
            // Suit le dernier `device_open` d'un agent.
            var seen = await store.deviceFocus()?.at ?? 0
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                tick += 1
                // The list follows simulators started or stopped elsewhere (Xcode, an agent, simctl).
                if tick.isMultiple(of: 3) && store.openDeviceId == nil { await store.refreshDevices() }
                if tick.isMultiple(of: 15) && store.openDeviceId == nil { Task { await store.refreshDeviceHosts() } }
                if let f = await store.deviceFocus(), f.at > seen {
                    seen = f.at
                    await store.refreshDevices()
                    showSetup = false
                    store.openDeviceId = f.deviceId
                }
            }
        }
    }

    // ── Bandeaux (avertissement de découverte, erreur, démarrage en cours) ──

    @ViewBuilder private var banners: some View {
        if let t = toolchain, !t.input {
            HStack(spacing: 8) {
                Image(systemName: "hand.tap").font(.system(size: 11)).foregroundStyle(FStyle.textMuted(scheme))
                Text(t.agentDevice.reason ?? "Device input needs agent-device.")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(2)
                Spacer(minLength: 8)
                Button(installing ? "Installing device tools…" : "Install") {
                    installing = true
                    Task {
                        if let e = await store.installDeviceToolchain() { error = e }
                        toolchain = await store.deviceToolchain()
                        installing = false
                    }
                }
                .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.text(scheme))
                .disabled(installing)
                .help("Install agent-device \(t.agentDevice.version ?? "") with npm")
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .overlay(alignment: .bottom) { Rectangle().fill(FStyle.border(scheme)).frame(height: 1) }
        }
        if let w = store.deviceDiscoveryWarning, w != warningDismissed {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(FondationPalette.amber)
                    .padding(.top, 1)
                Text("Device discovery on This machine reported a warning.")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                Spacer(minLength: 8)
                Button(retrying ? "Retrying…" : "Retry") {
                    retrying = true
                    Task { await store.refreshDevices(); retrying = false }
                }
                .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.text(scheme))
                .disabled(retrying)
                .help("Retry device discovery on This machine")
                Button("Details") { showDetails.toggle() }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.text(scheme))
                    .help("Details for This machine")
                Button { warningDismissed = w; showDetails = false } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                }
                .buttonStyle(.plain).help("Dismiss device warning for This machine")
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .overlay(alignment: .bottom) { Rectangle().fill(FStyle.border(scheme)).frame(height: 1) }
            if showDetails {
                ScrollView {
                    Text(w).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(FStyle.textMuted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 128)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(FStyle.cardBg(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
                .padding(8)
            }
        }
        if !starting.isEmpty {
            Text("Starting \(starting.joined(separator: ", "))… This can take a minute.")
                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .overlay(alignment: .bottom) { Rectangle().fill(FStyle.border(scheme)).frame(height: 1) }
        }
        if let e = error {
            let readable = DeviceErrorText.readable(e)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle").font(.system(size: 11)).padding(.top, 1)
                Text(readable).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("fd.panel.device.errorBanner")
                if readable != e.trimmingCharacters(in: .whitespacesAndNewlines) {
                    Button(showErrorDetails ? "Hide details" : "Details") { showErrorDetails.toggle() }
                        .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
                        .help("Show what the device host answered")
                }
                Button { error = nil; showErrorDetails = false } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .medium)) }
                    .buttonStyle(.plain).help("Dismiss device error")
            }
            .foregroundStyle(FStyle.removed)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(FStyle.removed.opacity(0.05))
            .overlay(alignment: .bottom) { Rectangle().fill(FStyle.border(scheme)).frame(height: 1) }
            if showErrorDetails {
                ScrollView {
                    Text(e).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(FStyle.textMuted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 128)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(FStyle.cardBg(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
                .padding(8)
            }
        }
    }

    // ── Liste "iOS Simulators" ──

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if store.devices.isEmpty {
                    emptyState
                } else {
                    if !running.isEmpty {
                        DeviceWallView(store: store, devices: running) { store.openDeviceId = $0.id }
                            .padding(.top, 24)
                    }
                    HStack {
                        Label("iOS Simulators", systemImage: "iphone")
                            .font(.system(size: 14))
                            .foregroundStyle(FStyle.text(scheme))
                        Spacer()
                        // "Device host": the machine whose simulators are listed.
                        Label("This machine", systemImage: "desktopcomputer")
                            .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                            .help("Device host")
                            .accessibilityLabel("Device host")
                            .accessibilityValue("This machine")
                    }
                    .padding(.top, running.isEmpty ? 33 : 8)
                    VStack(spacing: 0) {
                        ForEach(Array(store.devices.enumerated()), id: \.element.id) { i, dev in
                            if i > 0 { Rectangle().fill(FStyle.divider(scheme)).frame(height: 1) }
                            row(dev)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 10).fill(FStyle.cardBg(scheme)))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(FStyle.divider(scheme), lineWidth: 1))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("fd.panel.device.list")
                }
                // Hosts of Settings > Devices (SSH, Simlock, Expo), grouped by host (DeviceHosts.swift).
                DeviceHostSections(hosts: store.deviceHosts) { Task { await store.refreshDeviceHosts(force: true) } }
                if store.deviceDiscoveryDone || !store.devices.isEmpty {
                HStack(spacing: 8) {
                    DevOutlineButton(title: "Refresh devices") {
                        Task { await store.refreshDevices(); await store.refreshDeviceHosts(force: true) }
                    }
                        .accessibilityIdentifier("fd.panel.device.refresh")
                    DevOutlineButton(title: "Set up devices", ghost: true) { showSetup = true }
                    if !running.isEmpty {
                        DevOutlineButton(title: "Stop all devices") { Task { await stop(running) } }
                            .disabled(running.allSatisfy { busy.contains($0.id) })
                    }
                }
                .frame(maxWidth: .infinity, alignment: store.devices.isEmpty ? .center : .leading)
                }
            }
            .padding(.horizontal, 26)
        }
    }

    /// No device to list: still looking, the daemon did not answer, or the Mac has no simulator.
    @ViewBuilder private var emptyState: some View {
        if !store.deviceDiscoveryDone {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Looking for simulators…").font(.system(size: 13))
            }
            .foregroundStyle(FStyle.textMuted(scheme))
            .frame(maxWidth: .infinity)
            .padding(.top, 80)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("fd.panel.device.loading")
        } else if store.deviceDiscoveryFailed {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 20)).foregroundStyle(FondationPalette.amber)
                Text("Can't reach the device hub").font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme))
                Text("The Fondation server on this Mac did not answer. Check that it is running, then refresh.")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 80)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("fd.panel.device.error")
        } else {
            VStack(spacing: 8) {
                Image(systemName: "iphone").font(.system(size: 20)).foregroundStyle(FStyle.textMuted(scheme)).opacity(0.7)
                Text("No simulators on this Mac").font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme))
                Text("Install Xcode and an iOS runtime (Xcode > Settings > Components), then refresh.")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 80)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("fd.panel.device.empty")
        }
    }

    private func row(_ dev: DeviceInfo) -> some View {
        let booted = dev.state == "Booted"
        let isBusy = busy.contains(dev.id)
        return HStack(spacing: 12) {
            Image(systemName: "iphone").font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                .frame(width: 30, height: 30)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
            VStack(alignment: .leading, spacing: 2) {
                Text(dev.name).font(.system(size: 14)).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(1)
                Text("This machine · \(dev.runtime) · \(booted ? "Running" : "Stopped")")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
            }
            Spacer()
            if booted {
                Button { Task { await stop([dev]) } } label: {
                    Group {
                        if isBusy { ProgressView().controlSize(.mini) } else { Image(systemName: "square").font(.system(size: 11)) }
                    }
                    .foregroundStyle(FStyle.text(scheme))
                    .frame(width: 28, height: 28)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .help("Stop")
                .accessibilityLabel("Stop \(dev.name)")
            }
            DevOutlineButton(title: booted ? "Open" : "Start", icon: booted ? "arrow.up.right" : "play") {
                if booted { store.openDeviceId = dev.id } else { Task { await start(dev) } }
            }
            .disabled(isBusy)
            .accessibilityLabel("\(booted ? "Open" : "Start") \(dev.name)")
            .accessibilityIdentifier(booted ? "fd.panel.device.open" : "fd.panel.device.start")
        }
        .padding(.horizontal, 14)
        .frame(height: 60)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.panel.device.row")
    }

    private func openingStage(_ id: String) -> some View {
        let dev = store.devices.first { $0.id == id }
        return VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(dev?.name ?? "Devices").font(.system(size: 14, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme))
            if let dev { Text("This machine · \(dev.runtime)").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)) }
            Text(dev == nil ? "Finding devices…" : (dev?.state == "Booted" ? "Opening device…" : "Starting device…"))
                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
            DevOutlineButton(title: "Back to devices", small: true, ghost: true) { store.openDeviceId = nil }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // ── Actions ──

    private func start(_ dev: DeviceInfo) async {
        busy.insert(dev.id); starting.append(dev.name)
        store.openDeviceId = dev.id
        let err = await store.bootDevice(dev.id)
        busy.remove(dev.id); starting.removeAll { $0 == dev.name }
        if let err { error = err; store.openDeviceId = nil }
    }

    private func stop(_ devs: [DeviceInfo]) async {
        for d in devs { busy.insert(d.id) }
        for d in devs {
            if let err = await store.shutdownDevice(d.id) { error = err }
            busy.remove(d.id)
        }
    }

    private func applyDebug() {
        guard !didApplyDebug else { return }
        didApplyDebug = true
        guard let o = DeviceDebug.open else { return }
        store.openDeviceId = o == "first" ? (running.first ?? store.devices.first)?.id : o
    }
}

// ── 6a. Appareil ouvert : écran + rail de contrôles (+ feuille Tools) ──

private struct DeviceOpenView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let device: DeviceInfo
    let onClose: () -> Void
    let onPowerOff: () -> Void
    /// Dernière frame JPEG, décodée hors du thread principal (repli quand la vidéo ne tourne pas).
    @State private var frame: DevicePlatformImage?
    /// Flux H.264 du simulateur (iOS) : remplace les frames JPEG dès qu'il est en direct.
    @State private var video: DeviceVideoStream?
    @State private var toolsOpen = DeviceDebug.tools
    @State private var menu: DeviceRailMenu? = DeviceDebug.menu
    @State private var screenshotPending = false
    @State private var actionError: String?
    @State private var savedTo: URL?
    @State private var inputReady = false
    /// Orientation the daemon confirmed for the panel's last Rotate ("portrait", "landscapeLeft").
    @State private var orientation = "portrait"
    /// First frame request answered: "Connecting video…" before, "Waiting for device video…" after.
    @State private var videoAnswered = false

    private var settings: DeviceSettings? { store.deviceDetails[device.id]?.settings }

    var body: some View {
        VStack(spacing: 0) {
            if DeviceWall.live(store.devices).count > 1 {
                DeviceJumpBar(store: store, current: device) { store.openDeviceId = nil }
            }
            screenAndRail
        }
    }

    private var screenAndRail: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 700
            HStack(spacing: 0) {
                ZStack(alignment: .trailing) {
                    stream
                    if menu != nil {
                        Color.black.opacity(0.001).onTapGesture { menu = nil }
                    }
                    rail.padding(.trailing, 8)
                    if toolsOpen && !wide {
                        tools.frame(width: min(288, geo.size.width)).shadow(color: .black.opacity(0.4), radius: 12)
                            .zIndex(3)
                    }
                }
                if toolsOpen && wide { tools.frame(width: 288) }
            }
        }
        .task(id: device.id) {
            await store.refreshDeviceDetail(device.id)
            await store.refreshDeviceEvents(device.id)
            inputReady = await store.deviceToolchain()?.input ?? false
            await streamScreen()
        }
    }

    private var videoLive: Bool { video?.state == .live }
    private var pictureSize: CGSize? { videoLive ? video?.videoSize : frame?.size }
    /// The device turned: the panel's Rotate went through, or the picture is wider than tall
    /// (a simulator's video keeps the framebuffer's portrait axes). Said in the screen's label.
    private var landscape: Bool {
        guard let size = pictureSize, size.height > 0 else { return orientation != "portrait" }
        return orientation != "portrait" || size.width > size.height
    }
    /// Quarter turn so landscape content shows upright, touches mapped back (DeviceScreenTurn).
    private var turn: DeviceScreenTurn { .needed(orientation: orientation, picture: pictureSize) }
    private var hasPicture: Bool { frame != nil || videoLive }

    /// Vidéo d'abord (simulateurs iOS) ; tant qu'elle n'est pas en direct, les frames JPEG
    /// long-pollées donnent une image, puis s'arrêtent dès que la vidéo tourne.
    private func streamScreen() async {
        let live: DeviceVideoStream? = device.platform == "android" ? nil : store.deviceVideoStream(device.id)
        video?.stop()
        video = live
        live?.start()
        defer { live?.stop() }
        var tag: String?
        while !Task.isCancelled {
            if live?.state == .live {
                videoAnswered = true
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }
            let wait = live?.state == .connecting ? 400 : 1500
            switch await store.fetchDeviceFrame(device.id, since: tag, waitMs: wait) {
            case .frame(let d, let t):
                let decoded = await Task.detached(priority: .userInitiated) { DeviceFrameDecoder.decode(d) }.value
                if let decoded {
                    var tx = Transaction(); tx.disablesAnimations = true
                    withTransaction(tx) { frame = decoded }
                    tag = t
                }
                videoAnswered = true
            case .unchanged: videoAnswered = true
            case .failed: videoAnswered = true; try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }

    private func input(_ body: [String: Any], done: (@MainActor () -> Void)? = nil) {
        Task {
            if let e = await store.deviceInput(device.id, body) { actionError = e } else { actionError = nil; done?() }
        }
    }

    // Écran ("Flat view") : capture simctl rafraîchie en continu.
    private var stream: some View {
        VStack(spacing: 0) {
            if let e = actionError {
                Text(DeviceErrorText.readable(e)).font(.system(size: 12)).foregroundStyle(FStyle.removed)
                    .help(e)
                    .accessibilityIdentifier("fd.panel.device.actionError")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .onTapGesture { actionError = nil }
            }
            if let url = savedTo {
                Text("Saved \(url.lastPathComponent)").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
            }
            ZStack {
                if hasPicture {
                    VStack(spacing: 10) {
                        DeviceTouchScreen(image: frame, live: video, cornerRadius: 22, turn: turn) { body in
                            if inputReady { input(body) } else { actionError = "Device input needs agent-device. Install it from the Devices list." }
                        }
                        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(device.name) screen, \(landscape ? "landscape" : "portrait")")
                        .accessibilityValue(videoLive ? "Live video" : "Live frames")
                        .accessibilityIdentifier("fd.panel.device.screen")
                        if inputReady { DeviceTypeBar { input($0) }.frame(maxWidth: 320) }
                    }
                } else {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(videoAnswered ? "Waiting for device video…" : "Connecting video…").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("fd.panel.device.connecting")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, 16)
            .padding(.leading, 16)
            .padding(.trailing, 72)
        }
        // This label wins over the screen's own: it carries the orientation too.
        .accessibilityLabel("\(device.name) screen, \(landscape ? "landscape" : "portrait"), This machine · \(device.runtime)")
    }

    // ── Rail (aside "Device controls", pilule à droite) ──

    private var rail: some View {
        VStack(spacing: 4) {
            // Back to the list of devices: with one running device there is no jump bar to do it.
            railButton("square.grid.2x2", label: "All devices") { store.openDeviceId = nil }
                .accessibilityIdentifier("fd.panel.device.back")
            railSeparator
            railButton("house", label: "Home", description: inputReady ? nil : "Home needs agent-device for device input.", disabled: !inputReady) {
                input(["type": "key", "key": "home"])
            }
            .accessibilityIdentifier("fd.panel.device.home")
            railButton("arrow.counterclockwise", label: "Rotate device", description: inputReady ? nil : "Rotation needs agent-device for device input.", disabled: !inputReady) {
                let next = orientation == "portrait" ? "landscapeLeft" : "portrait"
                input(["type": "key", "key": next == "portrait" ? "portrait" : "rotateLeft"]) { orientation = next }
            }
            .accessibilityIdentifier("fd.panel.device.rotate")
            railSeparator
            let dark = settings?.appearance == "dark"
            railButton(dark ? "sun.max" : "moon", label: dark ? "Switch device to light mode" : "Switch device to dark mode",
                       disabled: settings?.appearance == nil) {
                act(["type": "setAppearance", "value": dark ? "light" : "dark"])
            }
            .accessibilityIdentifier("fd.panel.device.appearance")
            railButton("textformat", label: "Device text size", disabled: settings?.textSize == nil, pressed: menu == .textsize) {
                menu = menu == .textsize ? nil : .textsize
            }
            .overlay(alignment: .topTrailing) {
                if menu == .textsize { textSizeMenu.fixedSize().offset(x: -44) }
            }
            railButton("wrench.adjustable", label: "Device tools", pressed: toolsOpen) { toolsOpen.toggle() }
            railButton("camera", label: screenshotPending ? "Capturing screenshot" : "Save screenshot",
                       disabled: !hasPicture || screenshotPending) { saveScreenshot() }
            railButton("ellipsis", label: "More device actions", pressed: menu == .more) {
                menu = menu == .more ? nil : .more
            }
            .overlay(alignment: .bottomTrailing) {
                if menu == .more { moreMenu.fixedSize().offset(x: -44) }
            }
            railSeparator
            railButton("cube", label: "3D view", description: "3D requires the H.264 stream", disabled: true) {}
            railButton("rectangle", label: "Flat view", disabled: !hasPicture, pressed: true) {}
        }
        .padding(8)
        .background(Capsule().fill(FStyle.canvas(scheme).opacity(0.8)))
        .overlay(Capsule().stroke(FStyle.border(scheme).opacity(0.5), lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
        .zIndex(2)
    }

    private var railSeparator: some View {
        Rectangle().fill(FStyle.border(scheme).opacity(0.7)).frame(width: 20, height: 1).padding(.vertical, 4)
    }

    private func railButton(_ icon: String, label: String, description: String? = nil, disabled: Bool = false,
                            pressed: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(FStyle.text(scheme))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(pressed ? FStyle.pill(scheme) : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .help(disabled ? (description ?? label) : label)
        .accessibilityLabel(label)
    }

    // ── Menus du rail (rendus dans la fenêtre, à gauche du rail comme `side="left"`) ──

    private func menuPanel<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 8).fill(FStyle.cardBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }

    private func menuItem(_ title: String, icon: String? = nil, checked: Bool = false, destructive: Bool = false,
                          action: @escaping () -> Void) -> some View {
        Button {
            menu = nil
            action()
        } label: {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon).font(.system(size: 12)).frame(width: 16) }
                Text(title).font(.system(size: 13))
                Spacer(minLength: 16)
                if checked { Image(systemName: "checkmark").font(.system(size: 10.5, weight: .semibold)) }
            }
            .foregroundStyle(destructive ? FStyle.removed : FStyle.text(scheme))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(DevMenuRowStyle())
    }

    private var textSizeMenu: some View {
        menuPanel {
            ForEach([("small", "Small"), ("default", "Default"), ("large", "Large"), ("extra-large", "Extra large")], id: \.0) { v, t in
                menuItem(t, checked: settings?.textSize == v) { act(["type": "setTextSize", "value": v]) }
            }
        }
        .frame(minWidth: 160)
    }

    private var moreMenu: some View {
        menuPanel {
            menuItem("Float device over chat", icon: "pip") {
                store.floatingDeviceId = device.id
                store.openDeviceId = nil
            }
            menuItem("Close device panel", icon: "xmark") { onClose() }
            Rectangle().fill(FStyle.border(scheme)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, -4)
            menuItem("Power off device", icon: "power", destructive: true) { onPowerOff() }
        }
    }

    // ── Feuille Tools ──

    private var tools: some View {
        DeviceToolsSheet(store: store, device: device, onClose: { toolsOpen = false }, act: { a in
            await actAsync(a)
        })
        .background(FStyle.canvas(scheme))
        .overlay(alignment: .leading) { Rectangle().fill(FStyle.border(scheme)).frame(width: 1) }
    }

    private func act(_ a: [String: Any]) {
        Task { _ = await actAsync(a) }
    }

    private func actAsync(_ a: [String: Any]) async -> Bool {
        let err = await store.deviceAction(device.id, a)
        actionError = err
        return err == nil
    }

    private func saveScreenshot() {
        screenshotPending = true
        Task {
            let shot = await store.captureDeviceScreenshot(device.id, name: device.name)
            if let url = shot.url {
                savedTo = url
                actionError = nil
            } else if let status = shot.status {
                actionError = "Screenshot capture failed (\(status)). Try again."
            } else {
                actionError = "Screenshot capture failed. Try again."
            }
            screenshotPending = false
        }
    }
}

private extension View {
    func devMenuStyle() -> some View {
        self.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }
}

private struct DevMenuRowStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 5).fill(configuration.isPressed ? FStyle.pill(scheme) : Color.clear))
    }
}

// ── 6b. Feuille "Tools" (App, Simulator, Accessibility, Location, Permissions, Push, Event log) ──

private struct DeviceToolsSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let device: DeviceInfo
    let onClose: () -> Void
    let act: @MainActor ([String: Any]) async -> Bool
    @State private var pending = false
    @State private var url = ""
    @State private var bundle = ""
    @State private var lat = ""
    @State private var lon = ""
    @State private var permApp = ""
    @State private var permission = "camera"
    @State private var alert = ""
    @State private var logOpen = DeviceDebug.log

    private var detail: DeviceDetail? { store.deviceDetails[device.id] }
    private var settings: DeviceSettings? { detail?.settings }
    private var foreground: String? { detail?.foregroundApp }

    private static let textSizes = [("small", "Small"), ("default", "Default"), ("large", "Large"), ("extra-large", "Extra large")]
    private static let permissions = [("camera", "Camera"), ("microphone", "Microphone"), ("photos", "Photos"), ("contacts", "Contacts"),
                                      ("calendar", "Calendar"), ("reminders", "Reminders"), ("location", "Location"),
                                      ("notifications", "Notifications"), ("motion", "Motion"), ("media-library", "Media library"),
                                      ("faceid", "Face ID")]
    private static let presets: [(String, Double, Double)] = [("San Francisco", 37.7749, -122.4194), ("New York", 40.7128, -74.006),
                                                               ("London", 51.5074, -0.1278), ("Stockholm", 59.3293, 18.0686),
                                                               ("Tokyo", 35.6762, 139.6503)]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Tools").font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme))
                if pending { ProgressView().controlSize(.mini) }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Close tools")
            }
            .padding(.horizontal, 12).frame(height: 36)
            .overlay(alignment: .bottom) { divider }
            ScrollView {
                VStack(spacing: 0) {
                    if detail == nil {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.mini)
                            Text("Reading device settings…").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }
                    appSection
                    simulatorSection
                    section("Accessibility") { toggleRow("Overlay element frames", nil) { _ in } }
                    locationSection
                    permissionsSection
                    pushSection
                    eventLog
                }
            }
        }
        .task(id: device.id) {
            while !Task.isCancelled {
                await store.refreshDeviceEvents(device.id)
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var divider: some View { Rectangle().fill(FStyle.border(scheme)).frame(height: 1) }

    private func run(_ a: [String: Any]) async -> Bool {
        pending = true
        let ok = await act(a)
        pending = false
        return ok
    }

    // ── Briques (section `ct`, ligne `lt`, interrupteur `ut`, sélecteur `dt`, formulaire `ft`) ──

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .overlay(alignment: .bottom) { divider }
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 12) {
            Text(label).font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).fixedSize()
            Spacer(minLength: 0)
            content()
        }
        .frame(minHeight: 28)
    }

    private func toggleRow(_ label: String, _ value: Bool?, _ onChange: @escaping (Bool) -> Void) -> some View {
        row(label) {
            Toggle(label, isOn: Binding(get: { value ?? false }, set: { onChange($0) }))
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                .disabled(value == nil || pending)
        }
    }

    private func select(_ options: [(String, String)], value: String?, placeholder: String = "Unknown", width: CGFloat = 160,
                        disabled: Bool = false, onChange: @escaping (String) -> Void) -> some View {
        let label = options.first { $0.0 == value }?.1
        return Menu {
            ForEach(options, id: \.0) { v, t in
                Button { if v != value { onChange(v) } } label: {
                    if v == value { Label(t, systemImage: "checkmark") } else { Text(t) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(label ?? placeholder).font(.system(size: 12))
                    .foregroundStyle(label == nil ? FStyle.textMuted(scheme) : FStyle.text(scheme)).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8.5, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
            }
            .padding(.horizontal, 8).frame(width: width, height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(FStyle.cardBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .devMenuStyle()
        .fixedSize()
        .disabled(disabled || pending)
        .opacity(disabled ? 0.5 : 1)
    }

    private func segmented(_ options: [(String, String)], value: String?, disabled: Bool, onChange: @escaping (String) -> Void) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.element.0) { i, opt in
                if i > 0 { Rectangle().fill(FStyle.cardBorder(scheme)).frame(width: 1) }
                Button { if opt.0 != value { onChange(opt.0) } } label: {
                    Text(opt.1).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(opt.0 == value ? FStyle.textStrong(scheme) : FStyle.textMuted(scheme))
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(opt.0 == value ? FStyle.pill(scheme) : Color.clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .fixedSize()
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
        .disabled(disabled || pending)
        .opacity(disabled ? 0.5 : 1)
    }

    private func field(_ placeholder: String, text: Binding<String>, disabled: Bool = false) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(FStyle.text(scheme))
            .padding(.horizontal, 8).frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(FStyle.cardBg(scheme)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
            .disabled(disabled)
            .opacity(disabled ? 0.5 : 1)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            #endif
    }

    private func form(_ placeholder: String, text: Binding<String>, action: String, disabled: Bool = false,
                      submit: @escaping (String) async -> Bool) -> some View {
        let go = {
            let v = text.wrappedValue.trimmingCharacters(in: .whitespaces)
            guard !v.isEmpty else { return }
            Task { if await submit(v) { text.wrappedValue = "" } }
        }
        return HStack(spacing: 6) {
            field(placeholder, text: text, disabled: disabled).onSubmit(go)
            DevOutlineButton(title: action, small: true, action: go)
                .disabled(disabled || pending || text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    // ── Sections ──

    private var appSection: some View {
        section("App") {
            row("Foreground") {
                Text(foreground ?? "-").font(.system(size: 12, design: .monospaced)).foregroundStyle(FStyle.text(scheme))
                    .lineLimit(1).truncationMode(.middle)
            }
            if let fg = foreground {
                HStack(spacing: 6) {
                    DevOutlineButton(title: "Terminate", small: true) { Task { _ = await run(["type": "terminateApp", "appId": fg]) } }
                    DevOutlineButton(title: "Relaunch", small: true) {
                        Task { _ = await run(["type": "launchApp", "appId": fg, "relaunch": true]) }
                    }
                }
                .disabled(pending)
            }
            form("https://… or myapp://", text: $url, action: "Open") { await run(["type": "openUrl", "url": $0]) }
            form("Bundle ID to launch", text: $bundle, action: "Launch") { await run(["type": "launchApp", "appId": $0]) }
        }
    }

    private var simulatorSection: some View {
        section("Simulator") {
            row("Appearance") {
                segmented([("light", "Light"), ("dark", "Dark")], value: settings?.appearance, disabled: settings?.appearance == nil) { v in
                    Task { _ = await run(["type": "setAppearance", "value": v]) }
                }
            }
            row("Text size") {
                select(Self.textSizes, value: settings?.textSize, disabled: settings?.textSize == nil) { v in
                    Task { _ = await run(["type": "setTextSize", "value": v]) }
                }
            }
            row("Liquid Glass") {
                segmented([("clear", "Clear"), ("tinted", "Tinted")], value: nil, disabled: true) { _ in }
            }
            row("Color filter") {
                select([("none", "None"), ("grayscale", "Grayscale"), ("red-green", "Red / green (protanopia)"),
                        ("green-red", "Green / red (deuteranopia)"), ("blue-yellow", "Blue / yellow (tritanopia)")],
                       value: nil, disabled: true) { _ in }
            }
            toggleRow("Reduce Motion", settings?.reduceMotion) { v in
                Task { _ = await run(["type": "setToggle", "setting": "reduceMotion", "value": v]) }
            }
            toggleRow("Increase Contrast", settings?.increaseContrast) { v in
                Task { _ = await run(["type": "setToggle", "setting": "increaseContrast", "value": v]) }
            }
            toggleRow("Reduce Transparency", nil) { _ in }
            toggleRow("Show Borders", nil) { _ in }
            toggleRow("VoiceOver", nil) { _ in }
        }
    }

    private var locationSection: some View {
        let la = Double(lat.trimmingCharacters(in: .whitespaces))
        let lo = Double(lon.trimmingCharacters(in: .whitespaces))
        let valid = la.map { abs($0) <= 90 } == true && lo.map { abs($0) <= 180 } == true
        return section("Location") {
            HStack(spacing: 6) {
                field("Latitude", text: $lat)
                field("Longitude", text: $lon)
            }
            HStack(spacing: 6) {
                select(Self.presets.enumerated().map { (String($0.offset), $0.element.0) }, value: nil, placeholder: "Preset…", width: 128) { v in
                    guard let i = Int(v) else { return }
                    let p = Self.presets[i]
                    lat = String(p.1); lon = String(p.2)
                    Task { _ = await run(["type": "setLocation", "latitude": p.1, "longitude": p.2]) }
                }
                DevOutlineButton(title: "Set", small: true) {
                    guard let la, let lo else { return }
                    Task { _ = await run(["type": "setLocation", "latitude": la, "longitude": lo]) }
                }
                .disabled(!valid || pending)
                DevOutlineButton(title: "Clear", small: true, ghost: true) {
                    lat = ""; lon = ""
                    Task { _ = await run(["type": "clearLocation"]) }
                }
                .disabled(pending)
            }
        }
    }

    private var permissionsSection: some View {
        let app = permApp.trimmingCharacters(in: .whitespaces).isEmpty ? (foreground ?? "") : permApp.trimmingCharacters(in: .whitespaces)
        let decide = { (d: String) in
            Task { _ = await run(["type": "setPermission", "appId": app, "permission": permission, "decision": d]) }
        }
        return section("Permissions") {
            field(foreground ?? "App ID", text: $permApp)
            HStack(spacing: 6) {
                select(Self.permissions, value: permission, width: 104) { permission = $0 }
                DevOutlineButton(title: "Grant", small: true) { decide("grant") }.disabled(app.isEmpty || pending)
                DevOutlineButton(title: "Revoke", small: true) { decide("revoke") }.disabled(app.isEmpty || pending)
                DevOutlineButton(title: "Reset", small: true, ghost: true) { decide("reset") }.disabled(app.isEmpty || pending)
            }
        }
    }

    private var pushSection: some View {
        section("Push notification") {
            form("Alert text", text: $alert, action: "Send", disabled: foreground == nil) { text in
                guard let fg = foreground else { return false }
                return await run(["type": "sendPush", "appId": fg, "payload": text])
            }
            if foreground == nil {
                Text("Open an app first.").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
            }
        }
    }

    private var eventLog: some View {
        VStack(spacing: 0) {
            Button { logOpen.toggle() } label: {
                HStack(spacing: 6) {
                    Text("Event log").font(.system(size: 12, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
                        .rotationEffect(.degrees(logOpen ? 180 : 0))
                }
                .foregroundStyle(FStyle.textMuted(scheme))
                .padding(.horizontal, 12).padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay(alignment: .bottom) { divider }
            if logOpen {
                let events = store.deviceEvents[device.id] ?? []
                VStack(alignment: .leading, spacing: 2) {
                    if events.isEmpty {
                        Text("No events yet.").foregroundStyle(FStyle.textMuted(scheme))
                    } else {
                        ForEach(events.reversed()) { e in
                            HStack(spacing: 8) {
                                Text(Self.clock(e.tsMs)).foregroundStyle(FStyle.textMuted(scheme))
                                Text(e.summary).foregroundStyle(e.ok ? FStyle.text(scheme) : FStyle.removed).lineLimit(1)
                            }
                        }
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
    }

    private static func clock(_ ms: UInt64) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
}

// ── 6c. Mini-fenêtre flottante de l'appareil ("Float device over chat", coin bas droit du chat) ──

public struct FloatingDeviceView: View {
    @Bindable public var store: FondationStoreViewModel
    public let deviceId: String
    @State private var frame: Data?

    public init(store: FondationStoreViewModel, deviceId: String) {
        self.store = store
        self.deviceId = deviceId
    }

    public var body: some View {
        ZStack(alignment: .topTrailing) {
            DevFrameImage(data: frame)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture(count: 2) { returnToPanel() }

            Button { store.floatingDeviceId = nil } label: {
                Circle().stroke(Color.black.opacity(0.55), lineWidth: 1.2)
                    .background(Circle().fill(Color.white.opacity(0.85)))
                    .frame(width: 12, height: 12)
            }
            .buttonStyle(.plain)
            .padding(5)
            .help("Close device preview")
        }
        .frame(width: 220, height: 320)
        .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
        .contextMenu {
            Button("Return device to the panel") { returnToPanel() }
            Button("Close device preview") { store.floatingDeviceId = nil }
        }
        .task(id: deviceId) {
            while !Task.isCancelled {
                if let d = await store.fetchDeviceScreenshot(deviceId) { frame = d }
                try? await Task.sleep(for: .milliseconds(900))
            }
        }
    }

    /// Renvoie l'appareil dans le panneau Device (vue ouverte avec le rail).
    private func returnToPanel() {
        store.openDeviceId = deviceId
        store.floatingDeviceId = nil
    }
}

