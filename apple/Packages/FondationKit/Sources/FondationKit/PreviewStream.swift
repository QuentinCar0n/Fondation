import Foundation
import UserNotifications
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// Viewer of the daemon's server browser, T3 parity:
// - packages/client-runtime/src/preview/serverBrowserStream.ts (protocol, control labels, host setup),
// - apps/mobile/src/features/browser/PreviewStreamWebView.tsx 366-385 (control row, "Take control"),
//   560-620 (page dialog panel, "Take control to respond."), 621-664 (connecting, error, Copy command).
// T3 paints JPEG frames in a WebView canvas; Fondation decodes them into a native image.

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

    /// T3 `previewStreamControlLabel`.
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
    public private(set) var editableProbe = false
    public private(set) var gone = false

    private let base: URL
    private let threadId: String
    private let tabId: String
    private let viewer = PreviewViewerIdentity.id
    private var task: URLSessionWebSocketTask?
    private var stopped = false
    private var failures = 0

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
        let t = URLSession.shared.webSocketTask(with: url)
        t.maximumMessageSize = 16 << 20
        task = t
        t.resume()
        receive(t, maxWidth: maxWidth, maxHeight: maxHeight)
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
                control = PreviewStreamControlState(canOperate: o["canOperate"] as? Bool ?? false,
                                                    controller: o["controller"] as? String ?? "unclaimed",
                                                    generation: o["generation"] as? Int ?? 0, dialog: dialog)
                if control?.controller != "you" { selectMenu = nil }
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
                }
            case "probe":
                editableProbe = o["editable"] as? Bool ?? false
            default: break
            }
        @unknown default: break
        }
    }

    /// T3 client rule: page input only while "you" control; takeControl whenever allowed.
    @discardableResult
    public func send(_ input: [String: Any]) -> Bool {
        guard let task, let c = control, c.canOperate else { return false }
        if (input["type"] as? String) != "takeControl" && c.controller != "you" { return false }
        guard let data = try? JSONSerialization.data(withJSONObject: input), let s = String(data: data, encoding: .utf8) else { return false }
        task.send(.string(s)) { _ in }
        return true
    }

    public func takeControl() { send(["type": "takeControl"]) }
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

    /// Empty `files` cancels the page's picker (T3 `uploadPreviewStreamFiles`).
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
        guard let (d, r) = try? await URLSession.shared.data(for: req), let http = r as? HTTPURLResponse else { return "The upload was refused." }
        if (200..<300).contains(http.statusCode) { fileChooser = nil; return nil }
        return String(data: d, encoding: .utf8) ?? "The upload was refused."
    }
}

/// The stream with T3's control row, dialog panel, and connecting/error states.
public struct PreviewStreamView: View {
    @State private var client: PreviewStreamClient
    @State private var promptText = ""
    @State private var password = ""
    @State private var typing = ""
    @FocusState private var keyboard: Bool
    @State private var picking = false
    @State private var uploadError: String?
    private let compact: Bool

    public init(base: URL, threadId: String, tabId: String, compact: Bool = false) {
        _client = State(initialValue: PreviewStreamClient(base: base, threadId: threadId, tabId: tabId))
        self.compact = compact
    }

    public var body: some View {
        VStack(spacing: 0) {
            // With control, "Release control" stays reachable (T3 keeps it in the bar's menu).
            if !compact { controlRow }
            GeometryReader { geo in
                ZStack {
                    Color.black.opacity(0.04)
                    if let img = client.frame {
                        Image(decorative: img, scale: 1).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                            .accessibilityLabel("Browser page")
                    }
                    inputLayer(size: geo.size)
                    if client.status != .streaming { statusOverlay }
                }
                .onAppear {
                    #if canImport(UIKit)
                    let scale = UIScreen.main.scale
                    #else
                    let scale = NSScreen.main?.backingScaleFactor ?? 2
                    #endif
                    client.start(maxWidth: Int(geo.size.width * scale), maxHeight: Int(geo.size.height * scale))
                }
            }
            if let d = client.control?.dialog, !compact { dialogPanel(d) }
            if client.fileChooser != nil, !compact { fileChooserPanel }
            if let dl = client.lastDownload, !compact {
                Link(destination: dl.url) { Label("Download \(dl.name)", systemImage: "arrow.down.circle") }
                    .font(.system(size: 12)).padding(8)
            }
        }
        .onDisappear { client.stop() }
        .sheet(item: $client.selectMenu) { menu in selectSheet(menu) }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: client.fileChooser?.multiple ?? false) { r in
            let urls = (try? r.get()) ?? []
            Task { uploadError = await client.upload(urls) }
        }
    }

    private var controlRow: some View {
        HStack(spacing: 8) {
            if client.control?.controller == "agent" {
                Image(systemName: "sparkles").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text(client.control?.label ?? "Connecting...").font(.system(size: 12)).foregroundStyle(.secondary)
                .accessibilityIdentifier("previewStreamControlLabel")
            Spacer()
            if let c = client.control, c.canOperate {
                if c.controller == "you" {
                    Button("Release control") { client.releaseControl() }
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityIdentifier("previewStreamRelease")
                } else {
                    Button("Take control") { client.takeControl() }
                        .buttonStyle(.bordered).controlSize(.small)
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
                    .onEnded { v in
                        guard mine else { return }
                        let moved = hypot(v.translation.width, v.translation.height)
                        if moved < 6, let p = client.pagePoint(v.location, in: size) {
                            client.click(p)
                            keyboard = true
                        } else if let p = client.pagePoint(v.startLocation, in: size) {
                            client.scroll(at: p, dx: -v.translation.width * 2, dy: -v.translation.height * 2)
                        }
                    }
            )
            #if os(macOS)
            .onContinuousHover { _ in }
            #endif
        // Hidden field that turns the device keyboard into page text and keys.
        TextField("", text: $typing)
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
                if !compact { Text("Connecting to browser...").font(.system(size: 14)).foregroundStyle(.secondary) }
            case .error(let e):
                if !compact {
                    Text(e).font(.system(size: 14)).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
                    if let cmd = client.hostSetupCommand {
                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = cmd
                            #else
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(cmd, forType: .string)
                            #endif
                        } label: {
                            HStack { Text(cmd).font(.system(size: 13, design: .monospaced)); Spacer(); Text("Copy").font(.system(size: 12)).foregroundStyle(.secondary) }
                                .padding(12).background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
                        }
                        .buttonStyle(.plain).accessibilityLabel("Copy \(cmd)")
                    }
                    if !client.gone {
                        Button(client.hostSetupCommand != nil ? "Try again" : "Reconnect") { client.stop(); client.start(maxWidth: 1280, maxHeight: 1280) }
                            .buttonStyle(.bordered)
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
                .font(.system(size: 14)).textSelection(.enabled)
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
                    .buttonStyle(.bordered)
                }
            } else {
                Text("Take control to respond.").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1) }
    }

    private var fileChooserPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(client.fileChooser?.multiple == true ? "The page asks for files." : "The page asks for a file.").font(.system(size: 14))
            if let e = uploadError { Text(e).font(.system(size: 12)).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { Task { uploadError = await client.upload([]) } }.buttonStyle(.plain)
                Button(client.fileChooser?.multiple == true ? "Choose files" : "Choose file") { picking = true }.buttonStyle(.bordered)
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
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - EXTRA Fondation: "Le site demande ton intervention"

/// Timeline card for `browser_intervention` items. Not in T3: T3 shows the stream and the control
/// row but does not detect captchas or sign-in pages. The card appears on every connected device.
struct BrowserInterventionCard: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem
    let callbacks: TurnItemCallbacks

    private var reasons: [String] { item.kind.reasons ?? [] }
    private var resolved: Bool { item.kind.status == "resolved" }

    private func reasonText(_ r: String) -> String {
        switch r {
        case "captcha": return "Captcha"
        case "password": return "Mot de passe"
        case "two_factor": return "Code de vérification (2FA)"
        case "dialog": return "Boîte de dialogue"
        default: return r
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: resolved ? "checkmark.shield" : "hand.raised.fill")
                    .foregroundStyle(resolved ? Color.secondary : Color.orange)
                Text(resolved ? "Intervention terminée" : "Le site demande ton intervention")
                    .font(.system(size: 14, weight: .medium))
                    .accessibilityIdentifier("browserInterventionTitle")
            }
            if !item.kind.title.isNilOrEmpty || !(item.kind.url ?? "").isEmpty {
                Text(item.kind.title.isNilOrEmpty ? (item.kind.url ?? "") : (item.kind.title ?? ""))
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            }
            if !reasons.isEmpty {
                HStack(spacing: 6) {
                    ForEach(reasons, id: \.self) { r in
                        Text(reasonText(r)).font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color.orange.opacity(0.14)))
                    }
                }
            }
            if !resolved, let tab = item.kind.tabId {
                HStack(spacing: 8) {
                    Button("Prendre la main") { callbacks.onRequestAction(.browserControl(tabId: tab, take: true)) }
                        .buttonStyle(.borderedProminent)
                        // App accent is white on iOS: give the primary action its own readable colors.
                        .tint(.orange)
                        #if os(iOS)
                        .foregroundStyle(.black)
                        #endif
                        .accessibilityIdentifier("browserInterventionTake")
                    Button("Rendre la main") { callbacks.onRequestAction(.browserControl(tabId: tab, take: false)) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("browserInterventionRelease")
                }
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
/// existing thread notifiers already announce, as T3 does for requests.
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
            while !Task.isCancelled {
                if let store { await self?.poll(store.baseURL, quiet: first, store: store) }
                first = false
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func poll(_ base: URL, quiet: Bool, store: FondationStoreViewModel) async {
        guard let (d, r) = try? await URLSession.shared.data(from: base.appendingPathComponent("api/preview-stream/interventions")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
        pending = list.compactMap { $0["request_id"] as? String }
        for item in list {
            guard let rid = item["request_id"] as? String, !seen.contains(rid) else { continue }
            seen.insert(rid)
            if quiet { continue }
            let tid = item["thread_id"] as? String ?? ""
            let title = store.shell?.activeThreads.first(where: { $0.id == tid })?.title ?? ""
            let reasons = (item["reasons"] as? [String] ?? []).map {
                switch $0 { case "captcha": "captcha"; case "password": "mot de passe"; case "two_factor": "code 2FA"; case "dialog": "dialogue"; default: $0 }
            }
            let c = UNMutableNotificationContent()
            c.title = "Le site demande ton intervention"
            c.body = [title.isEmpty ? nil : title, reasons.isEmpty ? nil : reasons.joined(separator: ", ")].compactMap { $0 }.joined(separator: " · ")
            c.sound = .default
            c.userInfo = ["threadId": tid, "tabId": item["tab_id"] as? String ?? ""]
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "browser.\(rid)", content: c, trigger: nil))
        }
    }
}
