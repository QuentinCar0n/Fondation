import Foundation

// VM routes of the bots (docs/bots/SPEC.md, P4; crates/fondation-bots/src/vm.rs `vm_router`):
//
//   GET    /api/bots/vms/host            200 VmHost
//   GET    /api/bots/vms                 200 [VmInfo]
//   POST   /api/bots/vms                 body VmSpec; 200 VmInfo
//   GET    /api/bots/vms/{vm_id}         200 VmInfo
//   PATCH  /api/bots/vms/{vm_id}         body {"name"?, "cpuCount"?, "memoryBytes"?}; 200 VmInfo
//   DELETE /api/bots/vms/{vm_id}         204; 409 vm_in_use while a bot works in it
//   POST   /api/bots/vms/{vm_id}/install body {"kind":"latest"} | {"kind":"file","path":...}; 200 VmInfo
//   POST   /api/bots/vms/{vm_id}/start   200 VmInfo
//   POST   /api/bots/vms/{vm_id}/stop    200 VmInfo
//   POST   /api/bots/vms/{vm_id}/show    204
//   PATCH  /api/bots/{id}                body {"workspace": {"kind":"session"} | {"kind":"vm","vmId":...}}
//
// Every request goes through `daemonData` with the daemon's local API token (one retry after a
// 401), the writes need it. Nothing is cached: each call reads the daemon. A refusal is the bots
// error JSON {"error", "code"} (every code in docs/bots/error-codes.json); the apps decide on
// `code` only, never on the text.

/// Session the VM requests go through instead of the store's (tests).
enum BotVMTransport {
    @TaskLocal static var session: URLSession?
}

/// The helper's VM state (`VmState`, snake_case on the wire). A state this app does not know
/// (a newer daemon) decodes as `unknown`: the VM still shows, with no action offered.
public enum BotVMState: String, Codable, Sendable {
    case created, downloading, installing, stopped, starting, running, stopping, failed, unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = BotVMState(rawValue: raw) ?? .unknown
    }
}

/// One virtual machine (`VmInfo`, serde camelCase): the helper's status plus the bot it is the
/// workspace of.
public struct BotVM: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var state: BotVMState
    /// `download` or `install` while the image is fetched or installed.
    public var phase: String?
    /// 0 to 1 during a download or an install.
    public var progress: Double?
    public var cpuCount: Int
    public var memoryBytes: UInt64
    public var diskBytes: UInt64
    public var ipswBuild: String?
    public var installed: Bool
    public var guestConnected: Bool
    /// The guest helper was set up with its permissions (kept while the VM is stopped).
    public var guestReady: Bool
    public var guestOutdated: Bool
    public var accessibility: Bool?
    public var screenRecording: Bool?
    /// Nil until a guest helper that reports it connects (older guests never do); the daemon
    /// leaves the key out then.
    public var inputMonitoring: Bool?
    /// Fixed text of a failure (safe to show).
    public var error: String?
    /// The bot whose workspace this VM is, if any.
    public var boundBotId: String?

    public init(id: String, name: String, state: BotVMState, phase: String? = nil, progress: Double? = nil,
                cpuCount: Int, memoryBytes: UInt64, diskBytes: UInt64, ipswBuild: String? = nil,
                installed: Bool = false, guestConnected: Bool = false, guestReady: Bool = false,
                guestOutdated: Bool = false, accessibility: Bool? = nil, screenRecording: Bool? = nil,
                inputMonitoring: Bool? = nil, error: String? = nil, boundBotId: String? = nil) {
        self.id = id
        self.name = name
        self.state = state
        self.phase = phase
        self.progress = progress
        self.cpuCount = cpuCount
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
        self.ipswBuild = ipswBuild
        self.installed = installed
        self.guestConnected = guestConnected
        self.guestReady = guestReady
        self.guestOutdated = guestOutdated
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.inputMonitoring = inputMonitoring
        self.error = error
        self.boundBotId = boundBotId
    }

    /// One line for a list row: "Downloading macOS 42%", "Running, guest not connected",
    /// "Failed: <error>"...
    public var statusText: String {
        switch state {
        case .created: return "Created"
        case .downloading: return "Downloading macOS" + percentSuffix
        case .installing: return "Installing macOS" + percentSuffix
        case .stopped: return "Stopped"
        case .starting: return "Starting"
        case .running: return guestConnected ? "Running" : "Running, guest not connected"
        case .stopping: return "Stopping"
        case .failed:
            if let error, !error.isEmpty { return "Failed: \(error)" }
            return "Failed"
        case .unknown: return "Unknown state"
        }
    }

    /// False for a state this app does not know: offer no action (start, stop, install, delete,
    /// setup) on such a VM, only its row.
    public var allowsActions: Bool { state != .unknown }

    /// Installed, but the guest helper is not set up yet (the guided setup in the VM).
    public var needsSetup: Bool { installed && !guestReady }

    private var percentSuffix: String {
        guard let progress, progress.isFinite else { return "" }
        return " \(Int((min(max(progress, 0), 1) * 100).rounded()))%"
    }
}

/// What this Mac allows for a VM (`VmHost`, serde camelCase).
public struct BotVMHost: Codable, Equatable, Sendable {
    public var supported: Bool
    /// Why VMs are off ("Virtual machines need a Mac with Apple silicon."), when not supported.
    public var reason: String?
    public var maxCpu: Int
    public var maxMemoryBytes: UInt64
    public var defaultCpu: Int
    public var defaultMemoryBytes: UInt64
    public var defaultDiskBytes: UInt64
    public var minDiskBytes: UInt64

    public init(supported: Bool, reason: String? = nil, maxCpu: Int, maxMemoryBytes: UInt64, defaultCpu: Int,
                defaultMemoryBytes: UInt64, defaultDiskBytes: UInt64, minDiskBytes: UInt64) {
        self.supported = supported
        self.reason = reason
        self.maxCpu = maxCpu
        self.maxMemoryBytes = maxMemoryBytes
        self.defaultCpu = defaultCpu
        self.defaultMemoryBytes = defaultMemoryBytes
        self.defaultDiskBytes = defaultDiskBytes
        self.minDiskBytes = minDiskBytes
    }

    static let gib: UInt64 = 1 << 30
    static let minMemoryGB = 4

    /// Memory sizes in GiB: from 4 to the host's maximum, by 2. Empty when the host allows less.
    public var memoryChoicesGB: [Int] {
        let maxGB = Int(maxMemoryBytes / Self.gib)
        guard maxGB >= Self.minMemoryGB else { return [] }
        return Array(stride(from: Self.minMemoryGB, through: maxGB, by: 2))
    }

    /// Disk sizes in GiB: 64, 80, 128 and 256, none under the host's minimum (which leads the
    /// list when it is not one of them).
    public var diskChoicesGB: [Int] {
        let minGB = Int((minDiskBytes + Self.gib - 1) / Self.gib)
        var choices = [64, 80, 128, 256].filter { $0 >= minGB }
        if minGB > 0, choices.first != minGB { choices.insert(minGB, at: 0) }
        return choices
    }
}

/// Body of `POST /api/bots/vms` (`VmSpec`).
public struct BotVMSpec: Codable, Equatable, Sendable {
    public var name: String
    public var cpuCount: Int
    public var memoryBytes: UInt64
    public var diskBytes: UInt64

    public init(name: String, cpuCount: Int, memoryBytes: UInt64, diskBytes: UInt64) {
        self.name = name
        self.cpuCount = cpuCount
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
    }

    public static let defaultName = "Bot VM"

    /// The host's defaults (4 CPU, 8 GiB, 80 GiB on most Macs).
    public static func defaults(_ host: BotVMHost) -> BotVMSpec {
        BotVMSpec(name: defaultName, cpuCount: host.defaultCpu, memoryBytes: host.defaultMemoryBytes,
                  diskBytes: host.defaultDiskBytes)
    }
}

/// The macOS image to install (`ImageSource`): `{"kind":"latest"}` or
/// `{"kind":"file","path":...}` (a restore image on the Mac).
public enum BotVMImage: Codable, Equatable, Sendable {
    case latest
    case file(String)

    private enum CodingKeys: String, CodingKey { case kind, path }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "latest": self = .latest
        case "file": self = .file(try c.decode(String.self, forKey: .path))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown image kind \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .latest:
            try c.encode("latest", forKey: .kind)
        case .file(let path):
            try c.encode("file", forKey: .kind)
            try c.encode(path, forKey: .path)
        }
    }
}

/// A bot's workspace (`BotWorkspace`): `{"kind":"session"}` or `{"kind":"vm","vmId":...}`.
public enum BotWorkspaceValue: Codable, Equatable, Sendable {
    case session
    case vm(String)

    private enum CodingKeys: String, CodingKey { case kind, vmId }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "session": self = .session
        case "vm": self = .vm(try c.decode(String.self, forKey: .vmId))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown workspace kind \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .session:
            try c.encode("session", forKey: .kind)
        case .vm(let id):
            try c.encode("vm", forKey: .kind)
            try c.encode(id, forKey: .vmId)
        }
    }

    /// The workspace of a `Bot` as the bots list carries it; nil for a kind this app does not know.
    public init?(_ dto: BotWorkspaceDTO) {
        switch dto.kind {
        case "session": self = .session
        case "vm":
            guard let id = dto.vmId else { return nil }
            self = .vm(id)
        default: return nil
        }
    }
}

/// A refused VM request. `code` is the daemon's stable code (docs/bots/error-codes.json), or one
/// of the client codes below when the daemon gave none. `message` is chosen on the code: a fixed
/// text, or the daemon's text for codes whose text is fixed on the daemon side and says more
/// (`vm_failed`, `bad_request`, `guest_unavailable`...). A body that is not the bots error JSON
/// is never shown.
public struct BotVMAPIError: Error, Equatable, Sendable {
    public var code: String
    public var message: String
    /// HTTP status; 0 when the daemon did not answer.
    public var status: Int

    public init(code: String, message: String, status: Int = 0) {
        self.code = code
        self.message = message
        self.status = status
    }

    /// Client code: the daemon did not answer.
    public static let unreachable = "unreachable"
    /// Client code: 404 without a code, a daemon without the VM routes.
    public static let routesMissing = "vm_routes_missing"
    /// Client code: an answer without a code, or a 2xx the app cannot read.
    public static let unexpected = "unexpected_response"
    /// Client code: the store switched to another daemon during the request.
    public static let daemonChanged = "daemon_changed"
    /// Client code: a VM or bot id the daemon would refuse; never sent.
    public static let invalidId = "invalid_id"

    /// The refusal of a VM route from its status and body.
    static func from(status: Int, data: Data) -> BotVMAPIError {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = (obj?["code"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let text = (obj?["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return from(status: status, code: code, daemonText: text)
    }

    static func from(status: Int, code: String?, daemonText: String?) -> BotVMAPIError {
        if status == 0 {
            return BotVMAPIError(code: unreachable, message: "Could not reach the Mac.", status: 0)
        }
        guard let code else {
            // A daemon from before the VM routes: a bare 404, or a bare 405 where
            // `/api/bots/vms` falls on `/api/bots/{id}`.
            if status == 404 || status == 405 {
                return BotVMAPIError(code: routesMissing,
                                     message: "This Mac runs an older Fondation without virtual machines. Update Fondation.",
                                     status: status)
            }
            return BotVMAPIError(code: unexpected, message: "The Mac refused the request (\(status)).", status: status)
        }
        return BotVMAPIError(code: code, message: message(for: code, daemonText: daemonText), status: status)
    }

    /// The text shown for `code`.
    static func message(for code: String, daemonText: String?) -> String {
        switch code {
        case "local_token_required": return NativeRefusal.localTokenRequired.message
        case "operate_required": return "This connection cannot change bots."
        case "not_found": return "This bot no longer exists."
        case "invalid_bot_id": return "This bot id is not valid."
        case "helper_unavailable": return "The Fondation Computer Helper is not responding."
        case "vm_not_found": return "This virtual machine no longer exists."
        case "vm_in_use": return "This virtual machine is a bot's workspace."
        case "vm_not_ready": return "The virtual machine is not installed."
        case "vm_not_running": return "The virtual machine is not running."
        case "vm_busy": return "The virtual machine is busy. Try again when it is done."
        case "vm_limit": return "Two virtual machines already run on this Mac. Stop one first."
        case "unsupported_host": return "Virtual machines need a Mac with Apple silicon."
        case "guest_outdated": return "The guest helper in the virtual machine is outdated. Run the setup in the VM again."
        case "guest_unavailable": return daemonText ?? "The guest helper in the virtual machine does not answer."
        case "too_large": return "The request is too large."
        case "internal": return "The Mac failed to do it. See the daemon log."
        default: return daemonText ?? "The Mac refused the request."
        }
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// `GET /api/bots/vms/host`; nil on any failure.
    func botVMHost() async -> BotVMHost? {
        try? await vmCall("api/bots/vms/host", as: BotVMHost.self).get()
    }

    /// `GET /api/bots/vms`; empty on any failure. Decoded VM by VM: one entry this app cannot
    /// read drops out alone.
    func botVMs() async -> [BotVM] {
        (try? await vmCall("api/bots/vms", as: LossyVMList.self).get())?.items ?? []
    }

    /// `GET /api/bots/vms/{id}`; nil on any failure.
    func botVM(_ id: String) async -> BotVM? {
        guard Self.isVMId(id) else { return nil }
        return try? await vmCall("api/bots/vms/\(id)", as: BotVM.self).get()
    }

    /// `POST /api/bots/vms`: the created VM (state `created`).
    func createBotVM(_ spec: BotVMSpec) async -> Result<BotVM, BotVMAPIError> {
        await vmCall("api/bots/vms", method: "POST", body: spec, as: BotVM.self)
    }

    /// `PATCH /api/bots/vms/{id}`: only the fields given change.
    func updateBotVM(_ id: String, name: String?, cpuCount: Int?, memoryBytes: UInt64?) async -> Result<BotVM, BotVMAPIError> {
        guard Self.isVMId(id) else { return .failure(Self.invalidVMId) }
        return await vmCall("api/bots/vms/\(id)", method: "PATCH",
                            body: VMPatchBody(name: name, cpuCount: cpuCount, memoryBytes: memoryBytes), as: BotVM.self)
    }

    /// `POST /api/bots/vms/{id}/install`: the VM, downloading or installing.
    func installBotVM(_ id: String, image: BotVMImage) async -> Result<BotVM, BotVMAPIError> {
        guard Self.isVMId(id) else { return .failure(Self.invalidVMId) }
        return await vmCall("api/bots/vms/\(id)/install", method: "POST", body: image, as: BotVM.self)
    }

    /// `POST /api/bots/vms/{id}/start`.
    func startBotVM(_ id: String) async -> Result<BotVM, BotVMAPIError> {
        guard Self.isVMId(id) else { return .failure(Self.invalidVMId) }
        return await vmCall("api/bots/vms/\(id)/start", method: "POST", as: BotVM.self)
    }

    /// `POST /api/bots/vms/{id}/stop`.
    func stopBotVM(_ id: String) async -> Result<BotVM, BotVMAPIError> {
        guard Self.isVMId(id) else { return .failure(Self.invalidVMId) }
        return await vmCall("api/bots/vms/\(id)/stop", method: "POST", as: BotVM.self)
    }

    /// `DELETE /api/bots/vms/{id}`; `vm_in_use` while a bot works in it.
    func deleteBotVM(_ id: String) async -> Result<Void, BotVMAPIError> {
        guard Self.isVMId(id) else { return .failure(Self.invalidVMId) }
        return await vmCall("api/bots/vms/\(id)", method: "DELETE", as: VMNoContent.self).map { _ in () }
    }

    /// `POST /api/bots/vms/{id}/show`: opens the VM's window on the Mac.
    func showBotVM(_ id: String) async -> Result<Void, BotVMAPIError> {
        guard Self.isVMId(id) else { return .failure(Self.invalidVMId) }
        return await vmCall("api/bots/vms/\(id)/show", method: "POST", as: VMNoContent.self).map { _ in () }
    }

    /// `PATCH /api/bots/{id}` with the workspace; `vm_in_use` when another bot works in that VM.
    /// Updates the bot in `bots` like any bot change.
    func setBotWorkspace(_ botId: String, _ ws: BotWorkspaceValue) async -> Result<Void, BotVMAPIError> {
        guard Self.isTeamBotId(botId) else { return .failure(Self.invalidVMId) }
        if case .vm(let id) = ws, !Self.isVMId(id) { return .failure(Self.invalidVMId) }
        // Same request path as the VM routes: a refusal's text comes from the JSON `error` only.
        let sent = await vmSend("api/bots/\(botId)", method: "PATCH", body: WorkspacePatchBody(workspace: ws))
        switch sent {
        case .failure(let e): return .failure(e)
        case .success(let data):
            // `vmSend` checked that the store still talks to the daemon that answered, so the
            // bot below is that daemon's.
            if var bot = try? JSONDecoder().decode(Bot.self, from: data),
               let i = bots.firstIndex(where: { $0.id == botId }) {
                bot.pending = bot.pending ?? bots[i].pending
                bot.screenHolder = bots[i].screenHolder
                bots[i] = bot
            }
            return .success(())
        }
    }

    /// The daemon's VM id rule (`vm::valid_vm_id`): 1 to 64 ASCII letters, digits, `_` or `-`.
    /// Anything else never reaches a path.
    nonisolated static func isVMId(_ id: String) -> Bool {
        let bytes = id.utf8
        return (1...64).contains(bytes.count)
            && bytes.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2D
            }
    }

    nonisolated static var invalidVMId: BotVMAPIError {
        BotVMAPIError(code: BotVMAPIError.invalidId, message: "This id is not valid.", status: 0)
    }

    nonisolated static var daemonChangedError: BotVMAPIError {
        BotVMAPIError(code: BotVMAPIError.daemonChanged, message: "The Mac changed during the request. Try again.", status: 0)
    }

    /// One VM request, decoded: a 2xx as `T` (`VMNoContent` takes any body).
    internal func vmCall<T: Decodable>(_ path: String, method: String = "GET", body: (any Encodable)? = nil,
                                       as type: T.Type) async -> Result<T, BotVMAPIError> {
        let data: Data
        switch await vmSend(path, method: method, body: body) {
        case .failure(let e): return .failure(e)
        case .success(let d): data = d
        }
        if T.self == VMNoContent.self, let none = VMNoContent() as? T { return .success(none) }
        guard let value = try? JSONDecoder().decode(T.self, from: data) else {
            return .failure(BotVMAPIError(code: BotVMAPIError.unexpected, message: "Unexpected answer from the Mac.",
                                          status: 200))
        }
        return .success(value)
    }

    /// One request with the local token: the body of a 2xx, else a `BotVMAPIError`. An answer
    /// from a daemon the store left during the request is dropped (`daemon_changed`).
    internal func vmSend(_ path: String, method: String = "GET", body: (any Encodable)? = nil) async -> Result<Data, BotVMAPIError> {
        var payload: Data?
        if let body {
            guard let data = try? JSONEncoder().encode(body) else {
                return .failure(BotVMAPIError(code: BotVMAPIError.unexpected, message: "Could not encode the request."))
            }
            payload = data
        }
        let base = baseURL
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 70 // the daemon waits up to 60 s on the helper for a `vm_*` request
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let payload {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = payload
        }
        let answer = try? await daemonData(for: req, via: BotVMTransport.session)
        guard baseURL == base else { return .failure(Self.daemonChangedError) }
        guard let (data, resp) = answer, let http = resp as? HTTPURLResponse else {
            return .failure(BotVMAPIError.from(status: 0, data: Data()))
        }
        guard (200..<300).contains(http.statusCode) else {
            return .failure(BotVMAPIError.from(status: http.statusCode, data: data))
        }
        return .success(data)
    }
}

/// `GET /api/bots/vms`, decoded entry by entry: an entry that fails to decode is skipped.
struct LossyVMList: Decodable {
    let items: [BotVM]

    /// Always decodes, so the array moves past an entry it cannot read.
    private struct Slot: Decodable {
        let value: BotVM?
        init(from decoder: Decoder) throws { value = try? BotVM(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        items = try [Slot](from: decoder).compactMap(\.value)
    }
}

/// Body of `PATCH /api/bots/{id}` that changes only the workspace.
private struct WorkspacePatchBody: Encodable {
    let workspace: BotWorkspaceValue
}

/// A 204 answer (`DELETE`, `show`).
struct VMNoContent: Decodable {
    init() {}
}

/// Body of `PATCH /api/bots/vms/{id}` (`VmPatch`): nil fields are left out.
private struct VMPatchBody: Encodable {
    let name: String?
    let cpuCount: Int?
    let memoryBytes: UInt64?
}
