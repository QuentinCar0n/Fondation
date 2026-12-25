import Foundation
import UserNotifications
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// Viewer of the daemon's server browser, :
// - packages/client-runtime/src/preview/serverBrowserStream.ts (protocol, control labels, host setup),
// - apps/mobile/src/features/browser/PreviewStreamWebView.tsx 366-385 (control row, "Take control"),
//   560-620 (page dialog panel, "Take control to respond."), 621-664 (connecting, error, Copy command).
// Paints JPEG frames in a WebView canvas; Fondation decodes them into a native image.

/// Stable id of this device as a stream viewer (same id the REST control route uses).
public enum PreviewViewerIdentity {
    public static var id: String {
        #if os(iOS)
        let k = "fondation.mobile.previewViewerId", prefix = "ios:"
        #else
        let k = "fondation.mac.previewViewerId", prefix = "mac:"
        #endif
        if let v = UserDefaults.standard.string(forKey: k) { return v }
        let v = prefix + UUID().uuidString
        UserDefaults.standard.set(v, forKey: k)
        return v
    }
}

/// Apps register how they open the viewer for a tab (Mac panel, iPhone browser screen).
@MainActor
public enum PreviewStreamRouter {
    public static var open: ((String) -> Void)?
}

public struct PreviewStreamDialog: Equatable, Sendable {
    public let type: String
    public let message: String
    public let defaultValue: String
    public let authChallengeId: String?
}

public struct PreviewStreamControlState: Equatable, Sendable {
    public let canOperate: Bool
    /// "agent" | "you" | "another-viewer" | "unclaimed"
    public let controller: String
    public let generation: Int
    public let dialog: PreviewStreamDialog?

    /// `previewStreamControlLabel`.
    public var label: String {
        if !canOperate { return "Read-only" }
        switch controller {
        case "you": return "You have control"
        case "agent": return "Agent has control"
        case "another-viewer": return "Another viewer has control"
        default: return "Watching"
        }
    }
}

public struct PreviewStreamSelectMenu: Identifiable, Equatable, Sendable {
    public let id: String
    public let options: [(label: String, disabled: Bool)]
    public let selectedIndex: Int
    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

public struct PreviewStreamFileChooser: Equatable, Sendable {
    public let id: String
    public let multiple: Bool
    public let accept: String
}

@MainActor
@Observable
public final class PreviewStreamClient {
    public enum Status: Equatable { case connecting, streaming, error(String) }

    public private(set) var status: Status = .connecting
    public private(set) var frame: CGImage?
    public private(set) var viewport = CGSize(width: 1280, height: 800)
    public private(set) var control: PreviewStreamControlState?
    public private(set) var hostSetupCommand: String?
    public private(set) var fileChooser: PreviewStreamFileChooser?
    public var selectMenu: PreviewStreamSelectMenu?
    public private(set) var lastDownload: (name: String, url: URL)?
    /// Host of the page that sent the download.
    public private(set) var lastDownloadHost: String?
    /// The tab answers (control arrived) but no frame came: "is not drawing it" notice.
    public private(set) var notDrawing = false
    private var drawWatch: Task<Void, Never>?
    public private(set) var editableProbe = false
    /// [chat-ui] Incrémenté à chaque réponse "probe" : la vue ouvre le clavier seulement sur un champ éditable.
    public private(set) var probeTick = 0
    public private(set) var gone = false
    /// [chat-ui] Actions de navigation demandées sans la main : envoyées dès que la main est prise.
    private var pendingAfterControl: [[String: Any]] = []

    private let base: URL
    private let threadId: String
    private let tabId: String
    private let viewer = PreviewViewerIdentity.id
    private var task: URLSessionWebSocketTask?
    private var stopped = false
    private var failures = 0
    /// [browser] Pane size (CSS points) and backing scale the tab fills, resent on every reconnect.
    private var pane: (size: CGSize, scale: CGFloat)?
    private var paneDebounce: Task<Void, Never>?

    public init(base: URL, threadId: String, tabId: String) {
        self.base = base
        self.threadId = threadId
        self.tabId = tabId
    }

    public func start(maxWidth: Int, maxHeight: Int) {
        stopped = false
        connect(maxWidth: maxWidth, maxHeight: maxHeight)
    }

    public func stop() {
        stopped = true
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    private func connect(maxWidth: Int, maxHeight: Int) {
        guard !stopped else { return }
        var comps = URLComponents(url: base.appendingPathComponent("api/preview-stream/ws"), resolvingAgainstBaseURL: false)!
        comps.scheme = base.scheme == "https" ? "wss" : "ws"
        comps.queryItems = [
            .init(name: "threadId", value: threadId), .init(name: "tabId", value: tabId),
            .init(name: "maxWidth", value: String(max(1, maxWidth))), .init(name: "maxHeight", value: String(max(1, maxHeight))),
            .init(name: "viewer", value: viewer),
        ]
        guard let url = comps.url else { return }
        let t = DaemonClient.shared.webSocketTask(with: url)
        t.maximumMessageSize = 16 << 20
        task = t
        t.resume()
        if pane != nil { sendPane() }
        receive(t, maxWidth: maxWidth, maxHeight: maxHeight)
    }

    /// [browser] The tab fills the pane like a real browser: CSS viewport = pane size, device scale =
    /// the screen's backing scale (2 on Retina), frames at device pixels. Debounced during a resize.
    public func fitPane(_ size: CGSize, scale: CGFloat) {
        guard size.width >= 64, size.height >= 64 else { return }
        let rounded = CGSize(width: size.width.rounded(.down), height: size.height.rounded(.down))
        if let p = pane, p.size == rounded, p.scale == scale { return }
        pane = (rounded, scale)
        paneDebounce?.cancel()
        paneDebounce = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            self?.sendPane()
        }
    }

    private func sendPane() {
        guard let task, let p = pane else { return }
        let o: [String: Any] = ["type": "viewerSize", "width": Int(p.size.width), "height": Int(p.size.height),
                                "deviceScaleFactor": Double(p.scale)]
        guard let data = try? JSONSerialization.data(withJSONObject: o), let s = String(data: data, encoding: .utf8) else { return }
        task.send(.string(s)) { _ in }
    }

    private func receive(_ t: URLSessionWebSocketTask, maxWidth: Int, maxHeight: Int) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.task === t else { return }
                switch result {
                case .success(let msg):
                    self.handle(msg, t)
                    self.receive(t, maxWidth: maxWidth, maxHeight: maxHeight)
                case .failure:
                    self.closed(t, maxWidth: maxWidth, maxHeight: maxHeight)
                }
            }
        }
    }

    private func closed(_ t: URLSessionWebSocketTask, maxWidth: Int, maxHeight: Int) {
        control = nil
        fileChooser = nil
        selectMenu = nil
        let code = t.closeCode.rawValue
        if stopped { return }
        if code == 4404 { gone = true; status = .error("This browser tab was closed."); return }
        if code == 4500 || code == 4503 {
            let reason = t.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if case .error = status {} else { status = .error(reason.isEmpty ? "The server's browser cannot start." : reason) }
            return
        }
        status = .connecting
        let delay = min(0.5 * pow(2, Double(failures)), 10)
        failures += 1
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.connect(maxWidth: maxWidth, maxHeight: maxHeight)
        }
    }

    private func handle(_ msg: URLSessionWebSocketTask.Message, _ t: URLSessionWebSocketTask) {
        switch msg {
        case .data(let d):
            failures = 0
            t.send(.string(#"{"type":"ack"}"#)) { _ in }
            guard !d.isEmpty, let src = CGImageSourceCreateWithData(d as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
            frame = img
            notDrawing = false
            status = .streaming
        case .string(let s):
            guard let data = s.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = o["type"] as? String else { return }
            switch type {
            case "viewport":
                if let w = o["width"] as? Double, let h = o["height"] as? Double { viewport = CGSize(width: w, height: h) }
            case "control":
                var dialog: PreviewStreamDialog?
                if let d = o["dialog"] as? [String: Any], let dt = d["type"] as? String {
                    dialog = PreviewStreamDialog(type: dt, message: d["message"] as? String ?? "",
                                                 defaultValue: d["defaultValue"] as? String ?? "",
                                                 authChallengeId: d["authChallengeId"] as? String)
                }
                if drawWatch == nil, frame == nil {
                    drawWatch = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(8))
                        guard let self, !Task.isCancelled else { return }
                        self.notDrawing = self.frame == nil && self.control != nil
                    }
                }
                control = PreviewStreamControlState(canOperate: o["canOperate"] as? Bool ?? false,
                                                    controller: o["controller"] as? String ?? "unclaimed",
                                                    generation: o["generation"] as? Int ?? 0, dialog: dialog)
                if control?.controller != "you" { selectMenu = nil }
                if control?.controller == "you", !pendingAfterControl.isEmpty {
                    let queued = pendingAfterControl
                    pendingAfterControl = []
                    for q in queued { send(q) }
                }
            case "unavailable":
                let m = o["message"] as? String ?? "The server's browser cannot start."
                if let r = m.range(of: "then try again: ") { hostSetupCommand = String(m[r.upperBound...]) }
                status = .error(m)
            case "hostSetup":
                hostSetupCommand = o["command"] as? String
            case "fileChooser":
                if let id = o["id"] as? String {
                    fileChooser = PreviewStreamFileChooser(id: id, multiple: o["multiple"] as? Bool ?? false, accept: o["accept"] as? String ?? "")
                }
            case "fileChooserClosed":
                fileChooser = nil
            case "selectMenu":
                if let id = o["id"] as? String, let opts = o["options"] as? [[String: Any]] {
                    selectMenu = PreviewStreamSelectMenu(id: id,
                                                         options: opts.map { ($0["label"] as? String ?? "", $0["disabled"] as? Bool ?? false) },
                                                         selectedIndex: o["selectedIndex"] as? Int ?? -1)
                }
            case "selectMenuClosed":
                selectMenu = nil
            case "download":
                if let id = o["id"] as? String, let name = o["fileName"] as? String {
                    var c = URLComponents(url: base.appendingPathComponent("api/preview-stream/download"), resolvingAgainstBaseURL: false)!
                    c.queryItems = [.init(name: "threadId", value: threadId), .init(name: "tabId", value: tabId), .init(name: "id", value: id)]
                    if let u = c.url { lastDownload = (name, u) }
                    lastDownloadHost = (o["url"] as? String).flatMap { URL(string: $0)?.host }
                }
            case "probe":
                editableProbe = o["editable"] as? Bool ?? false
                probeTick &+= 1
            default: break
            }
        @unknown default: break
        }
    }

    /// Client rule: page input only while "you" control; takeControl whenever allowed.
    @discardableResult
    public func send(_ input: [String: Any]) -> Bool {
        guard let task, let c = control, c.canOperate else { return false }
        if (input["type"] as? String) != "takeControl" && c.controller != "you" { return false }
        guard let data = try? JSONSerialization.data(withJSONObject: input), let s = String(data: data, encoding: .utf8) else { return false }
        task.send(.string(s)) { _ in }
        return true
    }

    public func takeControl() { send(["type": "takeControl"]) }

    /// [chat-ui] Action qui demande la main : envoyée tout de suite si on l'a, sinon la main est prise
    /// ("Take control") et l'action part au message `control` suivant.
    @discardableResult
    public func operate(_ input: [String: Any]) -> Bool {
        guard let c = control, c.canOperate else { return false }
        if c.controller == "you" { return send(input) }
        guard c.controller != "another-viewer" else { return false }
        pendingAfterControl.append(input)
        takeControl()
        return true
    }

    /// [chat-ui] Barre d'adresse, précédent / suivant et recharger de l'onglet distant.
    public func navigate(_ url: String) { operate(["type": "navigate", "url": url]) }
    public func goBack() { operate(["type": "history", "delta": -1]) }
    public func goForward() { operate(["type": "history", "delta": 1]) }
    public func reload() { operate(["type": "reload", "ignoreCache": false]) }
    public var isAgentControlling: Bool { control?.controller == "agent" }
    public var hasControl: Bool { control?.controller == "you" }
    public func releaseControl() { send(["type": "releaseControl"]) }

    /// Page point (CSS px) for a point in a view of `size` showing the frame aspect-fit.
    public func pagePoint(_ p: CGPoint, in size: CGSize) -> CGPoint? {
        let vw = viewport.width, vh = viewport.height
        guard vw > 0, vh > 0, size.width > 0, size.height > 0 else { return nil }
        let scale = min(size.width / vw, size.height / vh)
        let ox = (size.width - vw * scale) / 2, oy = (size.height - vh * scale) / 2
        let x = (p.x - ox) / scale, y = (p.y - oy) / scale
        guard x >= 0, y >= 0, x <= vw, y <= vh else { return nil }
        return CGPoint(x: x, y: y)
    }

    public func click(_ p: CGPoint) {
        for (action, buttons) in [("down", 1), ("up", 0)] {
            send(["type": "mouse", "action": action, "x": p.x, "y": p.y, "button": "left", "buttons": buttons, "clickCount": 1, "modifiers": 0])
        }
        send(["type": "probe", "x": p.x, "y": p.y])
    }

    public func scroll(at p: CGPoint, dx: CGFloat, dy: CGFloat) {
        send(["type": "wheel", "x": p.x, "y": p.y, "deltaX": dx, "deltaY": dy, "modifiers": 0])
    }

    public func type(_ text: String) { send(["type": "text", "text": text]) }

    public func key(_ key: String, code: String, keyCode: Int) {
        for a in ["down", "up"] {
            var k: [String: Any] = ["type": "key", "action": a, "key": key, "code": code, "keyCode": keyCode, "modifiers": 0]
            if key == "Enter", a == "down" { k["text"] = "\r" }
            send(k)
        }
    }

    public func answerDialog(accept: Bool, promptText: String? = nil, username: String? = nil, password: String? = nil) {
        var d: [String: Any] = ["type": "dialog", "accept": accept]
        if let p = promptText { d["promptText"] = p }
        if let id = control?.dialog?.authChallengeId { d["authChallengeId"] = id }
        if let u = username { d["username"] = u }
        if let p = password { d["password"] = p }
        send(d)
    }

    public func answerSelect(_ index: Int) {
        guard let m = selectMenu else { return }
        send(["type": "selectMenu", "id": m.id, "index": index])
        selectMenu = nil
    }

    /// Empty `files` cancels the page's picker.
    public func upload(_ files: [URL]) async -> String? {
        guard let fc = fileChooser else { return nil }
        var c = URLComponents(url: base.appendingPathComponent("api/preview-stream/upload"), resolvingAgainstBaseURL: false)!
        c.queryItems = [.init(name: "threadId", value: threadId), .init(name: "tabId", value: tabId), .init(name: "chooser", value: fc.id)]
        guard let url = c.url else { return "The upload was refused." }
        let boundary = "fondation-\(UUID().uuidString)"
        var body = Data()
        for f in files {
            let ok = f.startAccessingSecurityScopedResource()
            defer { if ok { f.stopAccessingSecurityScopedResource() } }
            guard let bytes = try? Data(contentsOf: f) else { continue }
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(f.lastPathComponent)\"\r\nContent-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
            body.append(bytes)
            body.append("\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), let http = r as? HTTPURLResponse else { return "The upload was refused." }
        if (200..<300).contains(http.statusCode) { fileChooser = nil; return nil }
        return String(data: d, encoding: .utf8) ?? "The upload was refused."
    }
}

/// [chat-ui] Poignée vers le flux affiché, pour une barre d'adresse posée hors de la vue (écran Browser iPhone).
@MainActor
@Observable
public final class PreviewStreamRemote {
    public var client: PreviewStreamClient?
    public init() {}
}

/// The stream with its control row, dialog panel, and connecting/error states.
public struct PreviewStreamView: View {
    @State private var client: PreviewStreamClient
    @State private var promptText = ""
    @State private var password = ""
    @State private var typing = ""
    @FocusState private var keyboard: Bool
    @State private var picking = false
    @State private var uploadError: String?
    private let compact: Bool

    private let remote: PreviewStreamRemote?
    @State private var lastDrag: CGSize = .zero
    /// [browser] Mac panel: the remote tab takes the pane's size and Retina scale.
    private let fillsPane: Bool
    @Environment(\.displayScale) private var displayScale

    /// Page address, for the frame's accessibility name.
    private let pageURL: String?

    /// [browser] iPhone chrome (PreviewStreamMobile.swift): floating driving bar, zoomable page that
    /// fills the pane, watching hint. The top control row is not shown then.
    private let mobileChrome: Bool
    @State private var nudge = 0
    @State private var hintVisible = false
    @State private var hintTask: Task<Void, Never>?

    public init(base: URL, threadId: String, tabId: String, compact: Bool = false, remote: PreviewStreamRemote? = nil, pageURL: String? = nil, fillsPane: Bool = false, mobileChrome: Bool = false) {
        _client = State(initialValue: PreviewStreamClient(base: base, threadId: threadId, tabId: tabId))
        self.fillsPane = fillsPane
        self.mobileChrome = mobileChrome
        self.pageURL = pageURL
        self.compact = compact
        self.remote = remote
    }

    public var body: some View {
        VStack(spacing: 0) {
            // With control, "Release control" stays reachable.
            if !compact && !mobileChrome { controlRow }
            GeometryReader { geo in
                ZStack {
                    Color.black.opacity(0.04)
                    #if os(iOS)
                    if mobileChrome {
                        mobileCanvas(size: geo.size)
                    } else {
                        framePicture
                        inputLayer(size: geo.size)
                    }
                    #else
                    framePicture
                    inputLayer(size: geo.size)
                    #endif
                    keyboardField
                    if client.status != .streaming { statusOverlay }
                    if client.notDrawing && client.frame == nil && !compact {
                        Text("The server's browser loaded this page but is not drawing it. Try reloading, or open the page in a browser on this computer.")
                            .textFont(13).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .frame(maxWidth: 360).padding(24)
                    }
                    if mobileChrome { mobileOverlay }
                }
                .onAppear {
                    #if canImport(UIKit)
                    let scale = UIScreen.main.scale
                    #else
                    let scale = NSScreen.main?.backingScaleFactor ?? 2
                    #endif
                    client.start(maxWidth: Int(geo.size.width * scale), maxHeight: Int(geo.size.height * scale))
                    if fillsPane { client.fitPane(geo.size, scale: displayScale) }
                }
                .onChange(of: geo.size) { _, size in if fillsPane { client.fitPane(size, scale: displayScale) } }
                .onChange(of: displayScale) { _, scale in if fillsPane { client.fitPane(geo.size, scale: scale) } }
            }
            if let d = client.control?.dialog, !compact { dialogPanel(d) }
            if client.fileChooser != nil, !compact { fileChooserPanel }
            if let dl = client.lastDownload, !compact {
                HStack(spacing: 8) {
                    if let host = client.lastDownloadHost {
                        Text("\(Text(dl.name).bold()) from \(host) was downloaded instead.")
                            .textFont(12).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    Link(destination: dl.url) { Label("Download \(dl.name)", systemImage: "arrow.down.circle") }
                        #if os(macOS)
                        .buttonStyle(.link) // The button style of the window would draw a bordered button.
                        #endif
                        .textFont(12)
                }
                .padding(8)
            }
        }
        .onAppear { remote?.client = client }
        .onDisappear { client.stop(); if remote?.client === client { remote?.client = nil } }
        .onChange(of: client.probeTick) { keyboard = client.editableProbe && client.hasControl }
        .sheet(item: $client.selectMenu) { menu in selectSheet(menu) }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: client.fileChooser?.multiple ?? false) { r in
            let urls = (try? r.get()) ?? []
            Task { uploadError = await client.upload(urls) }
        }
    }

    /// Frame pixels per CSS point: 2 on a Retina pane, so the picture maps 1:1 to device pixels
    /// instead of a 1x image stretched up.
    private var framePixelScale: CGFloat {
        guard let img = client.frame, client.viewport.width > 0 else { return 1 }
        return max(1, CGFloat(img.width) / client.viewport.width)
    }

    @ViewBuilder private var framePicture: some View {
        if let img = client.frame {
            Image(decorative: img, scale: framePixelScale).resizable().interpolation(.high).antialiased(true)
                .aspectRatio(contentMode: .fit)
                .accessibilityLabel(isPDF ? "PDF document" : "Browser page")
        }
    }


    private var driveMode: PreviewDriveMode { PreviewDriveMode(client.control) }

    #if os(iOS)
    private func mobileCanvas(size: CGSize) -> some View {
        PreviewStreamZoomCanvas(
            image: client.frame, pixelScale: framePixelScale, driving: client.hasControl,
            accessibilityName: isPDF ? "PDF document" : "Browser page",
            onTap: { pt, pane in if let p = client.pagePoint(pt, in: pane) { client.click(p) } },
            onScroll: { pt, pane, dx, dy in
                guard let p = client.pagePoint(pt, in: pane) else { return }
                let vw = client.viewport.width, vh = client.viewport.height
                guard vw > 0, vh > 0 else { return }
                // Pane points to page CSS pixels: the page follows the finger.
                let k = 1 / min(pane.width / vw, pane.height / vh)
                client.scroll(at: p, dx: dx * k, dy: dy * k)
            },
            onBlockedTap: showWatchHint)
    }
    #endif

    private func showWatchHint() {
        guard client.status == .streaming else { return }
        nudge &+= 1
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { hintVisible = true }
        hintTask?.cancel()
        hintTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { hintVisible = false }
        }
    }

    /// Floating driving bar, the watching hint, and an accent edge while the user drives.
    private var mobileOverlay: some View {
        ZStack {
            if driveMode == .you {
                RoundedRectangle(cornerRadius: 0)
                    .strokeBorder(PreviewDriveMode.driveTint.opacity(0.85), lineWidth: 2)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            if hintVisible && driveMode != .you {
                PreviewWatchHint(mode: driveMode).allowsHitTesting(false)
            }
            VStack {
                Spacer()
                PreviewDriveBar(mode: driveMode, nudge: nudge,
                                onTake: { client.takeControl() },
                                onGiveBack: { client.releaseControl() })
                    .padding(.horizontal, 12).padding(.bottom, 10)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: driveMode)
        .onChange(of: driveMode) { _, m in if m == .you { hintVisible = false } }
    }

    private var isPDF: Bool {
        guard let p = pageURL.flatMap(URL.init(string:))?.path.lowercased() else { return false }
        return p.hasSuffix(".pdf")
    }

    private var controlRow: some View {
        HStack(spacing: 8) {
            if client.control?.controller == "agent" {
                // [chat-ui] "Agent has control" : pastille animée, le spectateur voit que l'agent pilote la page.
                Image(systemName: "sparkles").glyphFont(11, weight: .semibold).foregroundStyle(FondationPalette.workingBlue)
                    .symbolEffect(.pulse, options: .repeating)
            } else if client.control?.controller == "you" {
                Image(systemName: "hand.tap").glyphFont(11).foregroundStyle(FondationPalette.doneGreen)
            }
            Text(client.control?.label ?? "Connecting...").textFont(12, weight: client.control?.controller == "agent" ? .medium : .regular)
                .foregroundStyle(client.control?.controller == "agent" ? Color.primary : Color.secondary)
                .accessibilityIdentifier("previewStreamControlLabel")
            Spacer()
            if let c = client.control, c.canOperate {
                if c.controller == "you" {
                    Button("Release control") { client.releaseControl() }
                        .fBorderedButton().controlSize(.small)
                        .accessibilityIdentifier("previewStreamRelease")
                } else {
                    Button("Take control") { client.takeControl() }
                        .fAccentProminentButton(glass: false).controlSize(.small)
                        .disabled(c.controller == "another-viewer")
                        .accessibilityIdentifier("previewStreamTake")
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1) }
    }

    @ViewBuilder private func inputLayer(size: CGSize) -> some View {
        let mine = client.control?.controller == "you"
        Color.clear.contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        // [chat-ui] Défilement continu : la page suit le doigt pendant le geste.
                        guard mine, hypot(v.translation.width, v.translation.height) >= 6,
                              let p = client.pagePoint(v.startLocation, in: size) else { return }
                        let dx = v.translation.width - lastDrag.width, dy = v.translation.height - lastDrag.height
                        guard abs(dx) + abs(dy) > 4 else { return }
                        lastDrag = v.translation
                        client.scroll(at: p, dx: -dx * 2, dy: -dy * 2)
                    }
                    .onEnded { v in
                        defer { lastDrag = .zero }
                        guard mine else { return }
                        let moved = hypot(v.translation.width, v.translation.height)
                        if moved < 6, let p = client.pagePoint(v.location, in: size) {
                            // Le clavier s'ouvre si la page dit que le point est éditable (réponse "probe").
                            client.click(p)
                        } else if let p = client.pagePoint(v.startLocation, in: size) {
                            let dx = v.translation.width - lastDrag.width, dy = v.translation.height - lastDrag.height
                            if abs(dx) + abs(dy) > 0.5 { client.scroll(at: p, dx: -dx * 2, dy: -dy * 2) }
                        }
                    }
            )
            #if os(macOS)
            .onContinuousHover { _ in }
            #endif
    }

    /// Hidden field that turns the device keyboard into page text and keys.
    private var keyboardField: some View {
        let mine = client.control?.controller == "you"
        return TextField("", text: $typing)
            .focused($keyboard)
            .opacity(0.01).frame(width: 1, height: 1)
            .autocorrectionDisabled()
            #if canImport(UIKit)
            .textInputAutocapitalization(.never)
            #endif
            .onChange(of: typing) { old, new in
                guard mine else { typing = ""; return }
                if new.count > old.count, new.hasPrefix(old) {
                    client.type(String(new.dropFirst(old.count)))
                } else if new.count < old.count {
                    for _ in 0..<(old.count - new.count) { client.key("Backspace", code: "Backspace", keyCode: 8) }
                }
                if new.count > 200 { typing = "" }
            }
            .onSubmit {
                client.key("Enter", code: "Enter", keyCode: 13)
                typing = ""
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder private var statusOverlay: some View {
        VStack(spacing: 14) {
            switch client.status {
            case .connecting:
                ProgressView()
                if !compact { Text("Connecting to browser...").textFont(14).foregroundStyle(.secondary) }
            case .error(let e):
                if !compact {
                    Text(e).textFont(14).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
                    if let cmd = client.hostSetupCommand {
                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = cmd
                            #else
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(cmd, forType: .string)
                            #endif
                        } label: {
                            HStack { Text(cmd).textFont(13, design: .monospaced); Spacer(); Text("Copy").textFont(12).foregroundStyle(.secondary) }
                                .padding(12).background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
                        }
                        .buttonStyle(.plain).accessibilityLabel("Copy \(cmd)")
                    }
                    if !client.gone {
                        Button(client.hostSetupCommand != nil ? "Try again" : "Reconnect") { client.stop(); client.start(maxWidth: 1280, maxHeight: 1280) }
                            .fBorderedButton()
                    }
                }
            case .streaming: EmptyView()
            }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
    }

    private func dialogPanel(_ d: PreviewStreamDialog) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(d.message.isEmpty ? (d.type == "auth" ? "Sign in" : "The page shows a dialog.") : d.message)
                .textFont(14).textSelection(.enabled)
            if client.control?.controller == "you" {
                if d.type == "prompt" || d.type == "auth" {
                    TextField(d.type == "auth" ? "Username" : "", text: $promptText).textFieldStyle(.roundedBorder)
                        .onAppear { promptText = d.defaultValue }
                }
                if d.type == "auth" {
                    SecureField("Password", text: $password).textFieldStyle(.roundedBorder)
                }
                HStack {
                    Spacer()
                    Button("Dismiss") { client.answerDialog(accept: false); password = "" }.buttonStyle(.plain)
                    Button("Accept") {
                        client.answerDialog(accept: true,
                                            promptText: d.type == "prompt" ? promptText : nil,
                                            username: d.type == "auth" ? promptText : nil,
                                            password: d.type == "auth" ? password : nil)
                        password = ""
                    }
                    .fBorderedButton()
                }
            } else {
                Text("Take control to respond.").textFont(12).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1) }
    }

    private var fileChooserPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(client.fileChooser?.multiple == true ? "The page asks for files." : "The page asks for a file.").textFont(14)
            if let e = uploadError { Text(e).textFont(12).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { Task { uploadError = await client.upload([]) } }.buttonStyle(.plain)
                Button(client.fileChooser?.multiple == true ? "Choose files" : "Choose file") { picking = true }.fBorderedButton()
                    .accessibilityHint("Choose files for the page")
            }
        }
        .padding(12)
        .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1) }
    }

    private func selectSheet(_ m: PreviewStreamSelectMenu) -> some View {
        NavigationStack {
            List(Array(m.options.enumerated()), id: \.offset) { i, o in
                Button {
                    client.answerSelect(i)
                } label: {
                    HStack { Text(o.label); Spacer(); if i == m.selectedIndex { Image(systemName: "checkmark") } }
                }
                .disabled(o.disabled)
            }
            .navigationTitle("Choose an option")
            .accessibilityLabel("Page select options")
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - EXTRA Fondation: "This website needs you"

/// Timeline card for `browser_intervention` items. Not: the app shows the stream and the control
/// row but does not detect captchas or sign-in pages. The card appears on every connected device.
struct BrowserInterventionCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    let item: TurnItem
    let callbacks: TurnItemCallbacks

    private var reasons: [String] { item.kind.reasons ?? [] }
    private var resolved: Bool { item.kind.status == "resolved" }

    /// Same looks and order as the buttons of an approval (ApprovalActions).
    @ViewBuilder private func actions(_ tab: String) -> some View {
        if ApprovalActions.stacks(size: .regular, typeSize: typeSize) {
            VStack(spacing: 8) {
                takeButton(tab)
                handBackButton(tab)
            }
        } else {
            HStack(spacing: 8) {
                if ApprovalActions.hugs(size: .regular) { Spacer(minLength: 0) }
                handBackButton(tab)
                takeButton(tab)
            }
        }
    }

    private func takeButton(_ tab: String) -> some View {
        actionButton("Take control", tab: tab, take: true).accessibilityIdentifier("browserInterventionTake")
    }

    private func handBackButton(_ tab: String) -> some View {
        actionButton("Hand back", tab: tab, take: false).accessibilityIdentifier("browserInterventionRelease")
    }

    private func actionButton(_ title: String, tab: String, take: Bool) -> some View {
        Button { callbacks.onRequestAction(.browserControl(tabId: tab, take: take)) } label: {
            Text(title).lineLimit(1).minimumScaleFactor(0.85)
                .frame(maxWidth: ApprovalActions.hugs(size: .regular) ? nil : .infinity)
        }
        .buttonStyle(ApprovalButtonStyle(kind: take ? .primary : .secondary, size: .regular))
    }

    private func reasonText(_ r: String) -> String {
        switch r {
        case "captcha": return "Captcha"
        case "password": return "Password"
        case "two_factor": return "Verification code (2FA)"
        case "dialog": return "Dialog"
        case "onepass": return "Saved in OnePass"
        default: return r
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: resolved ? "checkmark.shield" : "hand.raised.fill")
                    .foregroundStyle(resolved ? Color.secondary : Color.orange)
                Text(resolved ? "Done, thank you" : "This website needs you")
                    .textFont(14, weight: .medium)
                    .accessibilityIdentifier("browserInterventionTitle")
            }
            if !item.kind.title.isNilOrEmpty || !(item.kind.url ?? "").isEmpty {
                Text(item.kind.title.isNilOrEmpty ? (item.kind.url ?? "") : (item.kind.title ?? ""))
                    .textFont(12).foregroundStyle(.secondary).lineLimit(1)
            }
            if !reasons.isEmpty {
                HStack(spacing: 6) {
                    ForEach(reasons, id: \.self) { r in
                        Text(reasonText(r)).textFont(11, weight: .medium)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color.orange.opacity(0.14)))
                    }
                }
            }
            if !resolved, let tab = item.kind.tabId {
                actions(tab)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FondationPalette.surfaceCard(scheme))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(resolved ? Color.primary.opacity(0.1) : Color.orange.opacity(0.45)))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private extension Optional where Wrapped == String {
    var isNilOrEmpty: Bool { self?.isEmpty ?? true }
}

// MARK: - EXTRA Fondation: notification when a site needs the user

/// Polls the daemon's pending interventions and posts one local notification per request, on the
/// Mac and the iPhone alike (both reach the daemon directly or through Fondation Connect).
/// Secret cards need nothing here: they put the thread in "awaiting input", which the apps'
/// existing thread notifiers already announce.
@MainActor
public final class BrowserInterventionNotifier {
    public static let shared = BrowserInterventionNotifier()
    private var task: Task<Void, Never>?
    private var seen: Set<String> = []
    /// Request ids still pending, for badges.
    public private(set) var pending: [String] = []

    public func start(_ store: FondationStoreViewModel) {
        task?.cancel()
        task = Task { [weak self, weak store] in
            var first = true
            var watch: LongPoll?
            // Long polled: the daemon answers when the list changes (LongPoll).
            while !Task.isCancelled {
                guard let url = store?.baseURL.appendingPathComponent("api/preview-stream/interventions") else { return }
                if watch?.url != url { watch = LongPoll(url, fallback: .seconds(4)); first = true }
                guard let d = await watch?.next() else { return }
                if let store { await self?.apply(d, quiet: first, store: store) }
                first = false
            }
        }
    }

    private func apply(_ d: Data, quiet: Bool, store: FondationStoreViewModel) async {
        guard let list = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
        pending = list.compactMap { $0["request_id"] as? String }
        for item in list {
            guard let rid = item["request_id"] as? String, !seen.contains(rid) else { continue }
            seen.insert(rid)
            if quiet { continue }
            let tid = item["thread_id"] as? String ?? ""
            let title = store.shell?.activeThreads.first(where: { $0.id == tid })?.title ?? ""
            let reasons = (item["reasons"] as? [String] ?? []).map {
                switch $0 { case "captcha": "captcha"; case "password": "password"; case "two_factor": "verification code"; case "dialog": "dialog"; case "onepass": "saved in OnePass"; default: $0 }
            }
            let c = UNMutableNotificationContent()
            c.title = "A website needs you"
            c.body = [title.isEmpty ? nil : title, reasons.isEmpty ? nil : reasons.joined(separator: ", ")].compactMap { $0 }.joined(separator: " · ")
            c.sound = .default
            c.userInfo = ["threadId": tid, "tabId": item["tab_id"] as? String ?? ""]
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "browser.\(rid)", content: c, trigger: nil))
        }
    }
}
