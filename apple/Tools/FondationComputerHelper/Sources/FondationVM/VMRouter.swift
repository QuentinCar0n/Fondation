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
///
/// `never_capture`: the welcome carries the list; later changes are pushed to every attached
/// guest as a P1 `never_capture` request (`pushNeverCapture`), and a link whose welcome went out
/// with an older list gets the new one as soon as it is attached.
public actor VMRouter {
    public typealias NeverCaptureSource = @Sendable () async -> [String]

    private let manager: VMManager
    private let hostHelperVersion: String
    private let neverCapture: NeverCaptureSource
    private var links: [String: GuestLink] = [:]
    /// The pending handshake of each VM, with the connection number that started it.
    private var handshakes: [String: (generation: UInt64, link: GuestLink)] = [:]
    private var generation: UInt64 = 0
    /// The VM handle each VM's guest connections are accepted from (one listener per run).
    /// Held weakly: a stopped run's handle goes away, and a new one may reuse its address.
    private var listening: [String: WeakHandle] = [:]
    private var pushCount: UInt64 = 0
    /// The newest list not yet sent to each link, and the links with a push in flight: one push
    /// at a time per link, each after the previous one's reply, so the guest always ends on the
    /// newest list (an older push can never land after a newer one).
    private var pushQueue: [ObjectIdentifier: [String]] = [:]
    private var pushing: Set<ObjectIdentifier> = []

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
        let sentList = await neverCapture()
        do {
            hello = try await link.handshake(
                vmId: vmId, neverCapture: sentList, hostHelperVersion: hostHelperVersion)
        } catch let error as VMError {
            if handshakes[vmId]?.generation == mine { handshakes[vmId] = nil }
            if error == .guestOutdated {
                await manager.setGuest(
                    vmId, connected: false, accessibility: nil, screenRecording: nil, inputMonitoring: nil,
                    outdated: true)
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
            inputMonitoring: hello.inputMonitoring, outdated: outdated)
        let manager = self.manager
        await link.setOnHello { update in
            Task {
                await manager.setGuest(
                    vmId, connected: true, accessibility: update.accessibility,
                    screenRecording: update.screenRecording, inputMonitoring: update.inputMonitoring,
                    outdated: outdated)
            }
        }
        attach(vmId: vmId, link: link)
        // The list changed during the handshake: this link missed the push.
        let current = await neverCapture()
        if current != sentList { send(neverCapture: current, to: link) }
    }

    /// Accepts the guest connections of a started VM on `GuestProtocol.port`. Called after
    /// each `vm_start`; a second call for the same run (same handle) changes nothing.
    public func listen(vmId: String, handle: any VMHandle) {
        guard listening[vmId]?.value !== handle else { return }
        listening[vmId] = WeakHandle(handle)
        handle.listen(port: GuestProtocol.port) { [weak self] connection in
            Task { try? await self?.accept(vmId: vmId, read: connection, write: connection) }
        }
    }

    /// The VM stopped or was deleted: closes its link and forgets its listener.
    public func forget(_ vmId: String) {
        listening[vmId] = nil
        if let pending = handshakes.removeValue(forKey: vmId) { Task { await pending.link.close() } }
        if let link = links[vmId] { Task { await link.close() } }
    }

    /// Sends the current `never_capture` list to every attached guest (the daemon changed it).
    /// Never waits on a guest: each link's pushes run in their own task, in order, newest list
    /// last; a silent guest times out alone.
    public func pushNeverCapture() async {
        let list = await neverCapture()
        for link in links.values { send(neverCapture: list, to: link) }
    }

    private func send(neverCapture list: [String], to link: GuestLink) {
        let key = ObjectIdentifier(link)
        pushQueue[key] = list
        guard pushing.insert(key).inserted else { return }  // the running push loop takes it
        Task { await self.drainPushes(to: link) }
    }

    private func drainPushes(to link: GuestLink) async {
        let key = ObjectIdentifier(link)
        while let list = pushQueue.removeValue(forKey: key) {
            pushCount &+= 1
            let line = LineIO.encode(
                HelperRequest(
                    id: "host-never-capture-\(pushCount)", token: nil, tool: HelperTools.neverCapture,
                    args: .object(["bundleIds": .array(list.map(JSONValue.string))])))
            do {
                _ = try await link.forward(line)
            } catch {
                // The link is closed; the next connection gets the list in its welcome.
                GuestProtocol.log.notice("guest_never_capture_push_failed")
                pushQueue[key] = nil
            }
        }
        pushing.remove(key)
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
            vmId, connected: false, accessibility: nil, screenRecording: nil, inputMonitoring: nil,
            outdated: await link.outdated)
    }

    /// `{"id":..,"ok":false,"error":{"code":..,"message":..}}`.
    static func errorLine(id: String, _ error: VMError) -> Data {
        LineIO.encode(HelperResponse.failure(id: id, rawCode: error.code, error.message))
    }
}

private final class WeakHandle {
    weak var value: (any VMHandle)?
    init(_ value: any VMHandle) { self.value = value }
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
