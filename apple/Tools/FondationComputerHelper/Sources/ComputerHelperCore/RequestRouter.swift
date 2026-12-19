import Foundation

/// Turns one request line into one reply line.
///
/// Order: decode, `app_register_child` (the only request without the token: it is
/// authenticated by the peer's code signature, `AppChildRegistrar`), token (every other
/// request, control ones included), control requests, then the twelve tools with the stop,
/// lock, takeover and never captured checks. Control requests are handled here without the
/// backend, except `status` and `inspect`.
///
/// A name that is none of those goes to `extra` (the `imessage_*` requests of P3) before
/// the "unknown tool" refusal. Extra requests are not tools a model can call: they skip the
/// lock, takeover and never captured checks, and can never shadow one of the twelve. They
/// get an `ExtraContext`: whether the connection comes from the daemon (`peerCheck`) and
/// whether the global stop is on; the handler decides what each one allows.
///
/// VM workspace (P4): after the token, a request with `workspace.kind == "vm"` whose name is
/// in `HelperTools.vmRelayed` (the twelve tools, `inspect`, `status`, `set_banner`,
/// `reset_banners`) goes to `vmForward` once the global stop is checked (actions refused, as
/// on the local path). The lock, takeover and never captured checks then run in the guest's
/// own helper, armed by the relayed banner; the guest's `status` reports its takeover, with
/// the host's global stop laid over it. Every other request (`set_stopped`, `never_capture`,
/// `ack_user_events`, `imessage_*`, `app_register_child`) is always handled here.
///
/// VM control (P4): `vm_*` requests (`HelperTools.vmControl`) go to `vmControl` after the token,
/// whatever their workspace; without it (stdio, guest) they are unknown tools. Each accepted
/// `never_capture` also calls `neverCaptureChanged`, so the host pushes the list to the guests.
public final class RequestRouter: Sendable {
    /// Reply of an extra request.
    public enum ExtraReply: Sendable, Equatable {
        case ok(JSONValue)
        case failure(HelperErrorCode, String)
    }

    /// What an extra request knows about its caller and the helper.
    public struct ExtraContext: Sendable, Equatable {
        /// The socket peer is the Fondation daemon (`DaemonPeerCheck.isDaemon`). Always false
        /// on stdio.
        public var fromDaemon: Bool
        /// The global stop is on, or the user asked to stop and the daemon has not answered.
        public var stopped: Bool
        /// The socket peer holds the app daemon's `daemon.lock`
        /// (`DaemonPeerCheck.holdsDaemonLock`). Checked only for a peer that is the daemon.
        public var holdsDaemonLock: Bool
        /// The socket peer is the app's daemon: the process of its launchd job, or the app's
        /// own child (`DaemonPeerCheck.isAppDaemon`). Checked only for a daemon peer holding
        /// the lock.
        public var isAppDaemon: Bool

        public init(
            fromDaemon: Bool, stopped: Bool, holdsDaemonLock: Bool = false, isAppDaemon: Bool = false
        ) {
            self.fromDaemon = fromDaemon
            self.stopped = stopped
            self.holdsDaemonLock = holdsDaemonLock
            self.isAppDaemon = isAppDaemon
        }
    }

    /// `nil`: not an extra request (the router then answers "unknown tool").
    public typealias ExtraHandler =
        @Sendable (_ tool: String, _ args: JSONValue, _ context: ExtraContext) async -> ExtraReply?

    /// Sends a request line to the guest helper of VM `vmId` and returns its reply line
    /// (`VMRouter.forward`, which strips the token and rewrites the workspace).
    public typealias VMForward = @Sendable (_ requestLine: Data, _ vmId: String) async -> Data

    /// Answers a `vm_*` control request (`VMControl.handle`), under the request's `id`.
    public typealias VMControlHandler =
        @Sendable (_ id: String, _ tool: String, _ args: JSONValue) async -> HelperResponse

    /// Code and text of a VM request on a helper without VMs (stdio, guest, no backend yet).
    public static let noVMCode = "vm_not_found"
    public static let noVMMessage = "No such virtual machine."
    /// The guest's reply is not a protocol reply line.
    public static let badGuestReplyCode = "guest_unavailable"
    public static let badGuestReplyMessage = "The guest helper sent a bad reply."

    private let backend: any ToolBackend
    private let state: HelperState
    private let auth: HelperAuth
    private let extra: ExtraHandler?
    private let peerCheck: DaemonPeerCheck
    private let registrar: AppChildRegistrar
    private let vmForward: VMForward?
    private let vmControl: VMControlHandler?
    private let neverCaptureChanged: (@Sendable () async -> Void)?

    /// Socket mode: `token` gives the expected token at each request (the file may be
    /// rewritten by a restarted daemon). `nil` or `""` refuses every request.
    public convenience init(
        backend: any ToolBackend, state: HelperState, token: @escaping @Sendable () -> String?
    ) {
        self.init(backend: backend, state: state, auth: .token(token))
    }

    public init(
        backend: any ToolBackend, state: HelperState, auth: HelperAuth, extra: ExtraHandler? = nil,
        peerCheck: DaemonPeerCheck = .refuseAll, registrar: AppChildRegistrar = .refuseAll,
        vmForward: VMForward? = nil, vmControl: VMControlHandler? = nil,
        neverCaptureChanged: (@Sendable () async -> Void)? = nil
    ) {
        self.backend = backend
        self.state = state
        self.auth = auth
        self.extra = extra
        self.peerCheck = peerCheck
        self.registrar = registrar
        self.vmForward = vmForward
        self.vmControl = vmControl
        self.neverCaptureChanged = neverCaptureChanged
    }

    /// `peer`: the socket connection's peer; `nil` on stdio (never the daemon for `extra`).
    public func handle(line: String, peer: ConnectionPeer? = nil) async -> String {
        encode(await respond(to: line, peer: peer))
    }

    func respond(to line: String, peer: ConnectionPeer? = nil) async -> HelperResponse {
        let data = Data(line.utf8)
        let decoder = JSONDecoder()
        guard let req = try? decoder.decode(HelperRequest.self, from: data) else {
            let id = (try? decoder.decode(IdOnly.self, from: data))?.id ?? ""
            return .failure(id: id, HelperFailure.badRequest.code, HelperFailure.badRequest.message)
        }
        if req.tool == AppChildRegistrar.tool {
            return await registerAppChild(req, peer: peer)
        }
        guard auth.accepts(req.token) else {
            return fail(req.id, .badToken)
        }
        if case .vm(let vmId) = req.workspace, HelperTools.vmRelayed.contains(req.tool) {
            return await relayToVM(req, line: data, vmId: vmId)
        }
        if let vmControl, HelperTools.vmControl.contains(req.tool) {
            var reply = await vmControl(req.id, req.tool, req.args)
            reply.id = req.id
            return reply
        }
        do {
            switch req.tool {
            case HelperTools.status:
                return .success(id: req.id, result: try toJSON(await status()))
            case HelperTools.inspect:
                let inner = req.args["tool"]?.stringValue ?? ""
                let args = req.args["args"] ?? .emptyObject
                return .success(
                    id: req.id, result: try toJSON(await backend.inspect(tool: inner, args: args)))
            case HelperTools.setStopped:
                let value = req.args["stopped"]?.boolValue ?? true
                await state.setStopped(value)
                return .success(id: req.id, result: .object(["stopped": .bool(value)]))
            case HelperTools.setBanner:
                guard let raw = req.args["state"]?.stringValue,
                    let phase = BannerState.Phase(rawValue: raw)
                else { return fail(req.id, HelperFailure(.invalidArgs, "bad banner state")) }
                let name = req.args["botName"]?.stringValue ?? ""
                let botId = req.args["botId"]?.stringValue
                let resumable = req.args["resumable"]?.boolValue ?? false
                await state.setBanner(
                    BannerState(botId: botId, botName: name, phase: phase, resumable: resumable))
                return .success(id: req.id)
            case HelperTools.ackUserEvents:
                await state.ackUserEvents()
                return .success(id: req.id)
            case HelperTools.resetBanners:
                await state.resetBanners()
                return .success(id: req.id)
            case HelperTools.neverCapture:
                var list: [String]?
                if let items = req.args["bundleIds"]?.arrayValue {
                    list = items.compactMap(\.stringValue)
                }
                await state.setNeverCapture(list)
                await neverCaptureChanged?()
                return .success(id: req.id)
            default:
                return await runTool(req, peer: peer)
            }
        } catch let failure as HelperFailure {
            return fail(req.id, failure)
        } catch {
            return fail(req.id, HelperFailure(.invalidArgs, "bad result"))
        }
    }

    private func status() async -> HelperStatusDTO {
        var st = await backend.status()
        let snap = await state.snapshot()
        st.running = true
        st.bootId = snap.bootId
        st.stopped = snap.stopped
        st.takeover = snap.takeover
        st.lastUserEventMs = snap.lastUserEventMs
        st.screenLocked = snap.screenLocked
        st.resumeRequested = snap.resumeRequested
        st.stopRequested = snap.stopRequested
        return st
    }

    private func runTool(_ req: HelperRequest, peer: ConnectionPeer?) async -> HelperResponse {
        guard HelperTools.all.contains(req.tool) else {
            if let extra, let reply = await runExtra(extra, req, peer: peer) {
                return reply
            }
            return fail(req.id, HelperFailure(.invalidArgs, "unknown tool"))
        }
        let admission = await state.admit(tool: req.tool, args: req.args)
        if let refusal = admission.refusal {
            return fail(req.id, refusal)
        }
        let tool = req.tool
        let context = ToolContext(
            neverCapture: admission.neverCapture, turnGeneration: admission.turnGeneration
        ) { [state] in
            await state.refusal(forTool: tool)
        }
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let out = try await backend.run(tool: req.tool, args: req.args, context: context)
            let elapsed = clock.now - start
            let ms = elapsed.components.seconds * 1000
                + elapsed.components.attoseconds / 1_000_000_000_000_000
            return HelperResponse(
                id: req.id, ok: true, result: out.result,
                screenshotJpegB64: out.screenshotJpegB64, thumbJpegB64: out.thumbJpegB64,
                durationMs: UInt64(max(0, ms)))
        } catch let failure as HelperFailure {
            return fail(req.id, failure)
        } catch {
            return fail(req.id, HelperFailure(.invalidArgs, "tool failed"))
        }
    }

    /// Runs an extra request: no admission (no lock, takeover or never captured check); the
    /// handler gets the peer verdict and the stop state and applies its own rules.
    private func runExtra(_ extra: ExtraHandler, _ req: HelperRequest, peer: ConnectionPeer?) async
        -> HelperResponse?
    {
        let clock = ContinuousClock()
        let start = clock.now
        let snap = await state.snapshot()
        let fromDaemon = peerCheck.isDaemon(peer)
        let holdsLock = fromDaemon && peerCheck.holdsDaemonLock(peer)
        // Only for a signed daemon holding the lock. It may run `launchctl print`
        // (milliseconds, at most `LaunchdJob.timeout`) and waits on it: done on a global queue,
        // never on a concurrency pool thread.
        var isAppDaemon = false
        if holdsLock {
            let check = peerCheck
            isAppDaemon = await BlockingWork.run { check.isAppDaemon(peer) }
        }
        let context = ExtraContext(
            fromDaemon: fromDaemon, stopped: snap.stopped || snap.stopRequested,
            holdsDaemonLock: holdsLock, isAppDaemon: isAppDaemon)
        guard let reply = await extra(req.tool, req.args, context) else { return nil }
        switch reply {
        case .ok(let result):
            let elapsed = clock.now - start
            let ms = elapsed.components.seconds * 1000
                + elapsed.components.attoseconds / 1_000_000_000_000_000
            return HelperResponse(id: req.id, ok: true, result: result, durationMs: UInt64(max(0, ms)))
        case .failure(let code, let message):
            return .failure(id: req.id, code, message)
        }
    }

    /// A tool or `inspect` for a VM bot: the global stop refuses actions here (reads and
    /// `inspect` pass, as on the local path); then the guest answers. Its reply is decoded and
    /// encoded again, so only protocol fields reach the daemon, under the request's id.
    private func relayToVM(_ req: HelperRequest, line: Data, vmId: String) async -> HelperResponse {
        if HelperTools.all.contains(req.tool), HelperTools.isAction(req.tool) {
            let snap = await state.snapshot()
            if snap.stopped || snap.stopRequested { return fail(req.id, .stopped) }
        }
        guard let vmForward else {
            return .failure(id: req.id, rawCode: Self.noVMCode, Self.noVMMessage)
        }
        let reply = await vmForward(line, vmId)
        guard var response = try? JSONDecoder().decode(HelperResponse.self, from: reply) else {
            return .failure(id: req.id, rawCode: Self.badGuestReplyCode, Self.badGuestReplyMessage)
        }
        response.id = req.id
        if req.tool == HelperTools.status, response.ok {
            guard let result = response.result, let data = try? JSONEncoder().encode(result),
                var guest = try? JSONDecoder().decode(HelperStatusDTO.self, from: data)
            else {
                return .failure(id: req.id, rawCode: Self.badGuestReplyCode, Self.badGuestReplyMessage)
            }
            // The global stop and the Stop button live on the host.
            let snap = await state.snapshot()
            guest.running = true
            guest.stopped = snap.stopped
            guest.stopRequested = snap.stopRequested
            // The guest has no banner, so no Resume button: a `true` would resume every
            // takeover-paused bot in the daemon, host-session ones included.
            guest.resumeRequested = false
            response.result = try? toJSON(guest)
        }
        return response
    }

    /// `app_register_child {"pid": N}` from the signed Fondation app (`AppChildRegistrar`).
    /// Refusals are fixed words: `app_only` (the caller is not the app), `app_child` (the pid
    /// is not its own `fondationd` child). No peer (stdio): `app_only`.
    private func registerAppChild(_ req: HelperRequest, peer: ConnectionPeer?) async -> HelperResponse {
        let pid: pid_t
        switch req.args["pid"] {
        case .int(let value)? where value > 1 && value <= Int64(Int32.max):
            pid = pid_t(value)
        default:
            return fail(req.id, HelperFailure(.invalidArgs, "bad pid"))
        }
        let registrar = self.registrar
        switch await BlockingWork.run({ registrar.register(peer: peer, childPid: pid) }) {
        case .registered:
            return .success(id: req.id, result: .object(["registered": .bool(true)]))
        case .notApp:
            return .failure(id: req.id, .permissionMissing, "app_only")
        case .notChild:
            return .failure(id: req.id, .permissionMissing, "app_child")
        }
    }

    private func fail(_ id: String, _ failure: HelperFailure) -> HelperResponse {
        .failure(id: id, failure.code, failure.message)
    }

    private func toJSON<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    private func encode(_ response: HelperResponse) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(response), let text = String(data: data, encoding: .utf8)
        else {
            return #"{"id":"","ok":false,"error":{"code":"invalid_args","message":"bad reply"}}"#
        }
        return text
    }

    private struct IdOnly: Decodable { var id: String }
}

/// Blocking work (processes, SQLite, AppleScript) runs on this global queue, never on a Swift
/// concurrency thread, which must not wait.
public enum BlockingWork {
    public static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: work()) }
        }
    }
}

/// How requests authenticate.
public enum HelperAuth: Sendable {
    /// Socket transport: the request token must equal the expected one (never empty).
    case token(@Sendable () -> String?)
    /// Stdio transport (`ProcessHelperClient`, which sends `""`): the parent process owns the
    /// pipes, so only an empty or absent token is accepted. Chosen explicitly by the stdio
    /// entry point and by the guest mode (P4: the host helper relays without the token, over
    /// the vsock connection the guest opened), never reached from the socket path.
    case stdioNoToken

    public func accepts(_ given: String?) -> Bool {
        switch self {
        case .token(let expected):
            return TokenAuth.matches(given, expected: expected())
        case .stdioNoToken:
            return given == nil || given == ""
        }
    }
}
