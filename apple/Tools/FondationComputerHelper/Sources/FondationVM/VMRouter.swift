import ComputerHelperCore
import Foundation

/// Sends the tool requests of a VM bot to the guest helper of its VM (P4).
///
/// Rules: only `HelperTools.vmRelayed` is relayed (the twelve tools, `inspect`, and `status`,
/// `set_banner`, `reset_banners` so the takeover detection runs in the guest), never
/// `imessage_*`, `app_register_child` or another control request. The line sent keeps `id`,
/// `tool` and `args`, drops `token` (and any other field) and says
/// `workspace: {"kind":"session"}`. VM unknown: `vm_not_found`; not `running`:
/// `vm_not_running`; no live link: `guest_unavailable`. Every answer is a P1 reply line with
/// the request's `id`.
///
/// The guest is not trusted (`GuestReply.clean`): its error codes are kept only when they mean
/// something for a VM bot; any other code (`helper_unavailable`, `unauthorized`, ...) becomes
/// `guest_unavailable`, so a guest can never make the daemon resync or relaunch the host
/// helper. `permission_missing` gets a fixed host text naming the VM permission, every other
/// kept message is cut to `GuestProtocol.maxMessageChars`, on one line.
///
/// Links: `accept` runs the handshake, reports the guest to `VMManager.setGuest` (first hello,
/// later hello updates, disconnection) and attaches the link. One handshake per VM at a time:
/// a new connection closes the pending one (the newest wins), and a handshake that finishes
/// after a newer connection arrived is dropped. A new link replaces and closes the old one.
public actor VMRouter {
    public typealias NeverCaptureSource = @Sendable () async -> [String]

    private let manager: VMManager
    private let hostHelperVersion: String
    private let neverCapture: NeverCaptureSource
    private var links: [String: GuestLink] = [:]
    /// The pending handshake of each VM, with the connection number that started it.
    private var handshakes: [String: (generation: UInt64, link: GuestLink)] = [:]
    private var generation: UInt64 = 0

    public init(
        manager: VMManager, hostHelperVersion: String = "", neverCapture: @escaping NeverCaptureSource = { [] }
    ) {
        self.manager = manager
        self.hostHelperVersion = hostHelperVersion
        self.neverCapture = neverCapture
    }

    /// Makes `link` the guest link of `vmId` (handshake already done).
    public func attach(vmId: String, link: GuestLink) {
        let old = links[vmId]
        links[vmId] = link
        if let old, old !== link { Task { await old.close() } }
        Task { [weak self] in
            await link.waitClosed()
            await self?.linkClosed(vmId: vmId, link: link)
        }
    }

    /// A new guest connection of `vmId`: handshake, guest state, attach. Throws the handshake
    /// error (`guestOutdated` for another protocol version, `guestUnavailable`).
    public func accept(
        vmId: String, read: FileHandle, write: FileHandle, timeout: Duration = .seconds(120),
        helloTimeout: Duration = GuestProtocol.helloTimeout,
        helloUpdateInterval: Duration = GuestProtocol.helloUpdateInterval
    ) async throws {
        let link = GuestLink(
            read: read, write: write, timeout: timeout, helloTimeout: helloTimeout,
            helloUpdateInterval: helloUpdateInterval)
        generation &+= 1
        let mine = generation
        // Recorded before any suspension: an `accept` interleaved at the `close` below sees
        // this one as the pending handshake, so exactly one stays tracked per VM.
        if let previous = handshakes.updateValue((mine, link), forKey: vmId) {
            GuestProtocol.log.notice("guest_handshake_replaced")
            await previous.link.close()
        }
        let hello: GuestHello
        do {
            hello = try await link.handshake(
                vmId: vmId, neverCapture: await neverCapture(), hostHelperVersion: hostHelperVersion)
        } catch let error as VMError {
            if handshakes[vmId]?.generation == mine { handshakes[vmId] = nil }
            if error == .guestOutdated {
                await manager.setGuest(vmId, connected: false, accessibility: nil, screenRecording: nil, outdated: true)
            }
            throw error
        }
        // A newer connection arrived meanwhile: it wins.
        guard handshakes[vmId]?.generation == mine else {
            await link.close()
            throw VMError.guestUnavailable
        }
        handshakes[vmId] = nil
        let outdated = await link.outdated
        await manager.setGuest(
            vmId, connected: true, accessibility: hello.accessibility, screenRecording: hello.screenRecording,
            outdated: outdated)
        let manager = self.manager
        await link.setOnHello { update in
            Task {
                await manager.setGuest(
                    vmId, connected: true, accessibility: update.accessibility,
                    screenRecording: update.screenRecording, outdated: outdated)
            }
        }
        attach(vmId: vmId, link: link)
    }

    /// Accepts the guest connections of a started VM on `GuestProtocol.port`.
    public func listen(vmId: String, handle: any VMHandle) {
        handle.listen(port: GuestProtocol.port) { [weak self] connection in
            Task { try? await self?.accept(vmId: vmId, read: connection, write: connection) }
        }
    }

    /// The link of the pending handshake of `vmId`, if any (tests).
    func pendingHandshake(_ vmId: String) -> GuestLink? { handshakes[vmId]?.link }

    public func isAttached(_ vmId: String) async -> Bool {
        guard let link = links[vmId] else { return false }
        return await link.isConnected
    }

    /// The P1 reply line for `requestLine`, always under its `id`.
    public func forward(requestLine: Data, vmId: String) async -> Data {
        guard case .object(let request)? = try? JSONDecoder().decode(JSONValue.self, from: requestLine) else {
            return Self.errorLine(id: "", .invalidArgs("bad request"))
        }
        let id = request["id"]?.stringValue ?? ""
        guard let tool = request["tool"]?.stringValue, HelperTools.vmRelayed.contains(tool) else {
            return Self.errorLine(id: id, .invalidArgs("This request is not sent to a virtual machine."))
        }
        do {
            guard try await manager.status(vmId).state == .running else { throw VMError.notRunning }
        } catch {
            return Self.errorLine(id: id, (error as? VMError) ?? .notFound)
        }
        guard let link = links[vmId], await link.isConnected else {
            return Self.errorLine(id: id, .guestUnavailable)
        }
        let relayed = JSONValue.object([
            "id": .string(id),
            "tool": .string(tool),
            "args": request["args"] ?? .emptyObject,
            "workspace": .object(["kind": .string("session")]),
        ])
        do {
            return GuestReply.clean(try await link.forward(LineIO.encode(relayed)), id: id)
        } catch {
            return Self.errorLine(id: id, (error as? VMError) ?? .guestUnavailable)
        }
    }

    private func linkClosed(vmId: String, link: GuestLink) async {
        guard let current = links[vmId], current === link else { return }
        links[vmId] = nil
        await manager.setGuest(
            vmId, connected: false, accessibility: nil, screenRecording: nil, outdated: await link.outdated)
    }

    /// `{"id":..,"ok":false,"error":{"code":..,"message":..}}`.
    static func errorLine(id: String, _ error: VMError) -> Data {
        LineIO.encode(HelperResponse.failure(id: id, rawCode: error.code, error.message))
    }
}

/// Filters what a guest helper answers before it reaches the daemon.
enum GuestReply {
    /// Guest error codes passed on: refusals a VM bot can act on. Anything else, including
    /// `helper_unavailable` and `unauthorized` (the daemon would resync or relaunch the host
    /// helper) and the VM codes (only the host speaks for a VM), becomes `guest_unavailable`.
    static let keptCodes: Set<String> = [
        "screen_locked", "user_took_control", "stopped", "not_found", "invalid_args",
        "target_changed", "permission_missing",
    ]

    /// Fixed host texts for the guest's `permission_missing`, keyed on its fixed messages
    /// (`Permissions.failure`).
    static let permissionTexts: [String: String] = [
        "accessibility permission missing": "VM accessibility permission missing",
        "screen recording permission missing": "VM screen recording permission missing",
        "input monitoring permission missing": "VM input monitoring permission missing",
    ]
    static let otherPermissionText = "VM permission missing"

    /// The reply line to give the daemon. A success passes as is; an error keeps a known code
    /// with a bounded message, else becomes `guest_unavailable`; an unreadable line too.
    static func clean(_ line: Data, id: String) -> Data {
        guard let response = try? JSONDecoder().decode(HelperResponse.self, from: line) else {
            return VMRouter.errorLine(id: id, .guestUnavailable)
        }
        if response.ok, response.error == nil { return line }
        guard let error = response.error, keptCodes.contains(error.code) else {
            return VMRouter.errorLine(id: id, .guestUnavailable)
        }
        let message =
            error.code == "permission_missing"
            ? permissionTexts[error.message] ?? otherPermissionText
            : bounded(error.message)
        return LineIO.encode(HelperResponse.failure(id: id, rawCode: error.code, message))
    }

    /// One line of at most `GuestProtocol.maxMessageChars` characters.
    static func bounded(_ text: String) -> String {
        let oneLine = String(
            String.UnicodeScalarView(
                text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : $0 }))
        return String(oneLine.prefix(GuestProtocol.maxMessageChars))
    }
}
