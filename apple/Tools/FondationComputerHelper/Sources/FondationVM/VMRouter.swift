import ComputerHelperCore
import Foundation

/// Sends the tool requests of a VM bot to the guest helper of its VM (P4).
///
/// Rules: only the twelve tools and `inspect` (`HelperTools.vmRelayed`) are relayed, never a
/// control request (`set_banner`, ...) nor `imessage_*`. The line sent keeps `id`, `tool` and
/// `args`, drops `token` (and any other field) and says `workspace: {"kind":"session"}`. VM
/// unknown: `vm_not_found`; not `running`: `vm_not_running`; no live link: `guest_unavailable`.
/// Every answer is a P1 reply line with the request's `id`; the guest's reply goes back as is.
///
/// Links: `accept` runs the handshake, reports the guest to `VMManager.setGuest` (first hello,
/// later hello updates, disconnection) and attaches the link. A new link for a VM replaces and
/// closes the old one.
public actor VMRouter {
    public typealias NeverCaptureSource = @Sendable () async -> [String]

    private let manager: VMManager
    private let hostHelperVersion: String
    private let neverCapture: NeverCaptureSource
    private var links: [String: GuestLink] = [:]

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
        vmId: String, read: FileHandle, write: FileHandle, timeout: Duration = .seconds(120)
    ) async throws {
        let link = GuestLink(read: read, write: write, timeout: timeout)
        let hello: GuestHello
        do {
            hello = try await link.handshake(
                vmId: vmId, neverCapture: await neverCapture(), hostHelperVersion: hostHelperVersion)
        } catch let error as VMError {
            if error == .guestOutdated {
                await manager.setGuest(vmId, connected: false, accessibility: nil, screenRecording: nil, outdated: true)
            }
            throw error
        }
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
            return try await link.forward(LineIO.encode(relayed))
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
