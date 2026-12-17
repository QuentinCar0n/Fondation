import Foundation

// Wire format shared with the daemon. Source of truth: `crates/fondation-bots/src/computer/
// protocol.rs` (`HelperRequest`, `HelperResponse`, `HelperErrorBody`, `HelperStatus`,
// `InspectResult`, serde `rename_all = "camelCase"`) and `crates/fondation-bots/src/model.rs`
// (`BotWorkspace`, serde `tag = "kind"`). One JSON object per line.

/// Any JSON value, used for tool arguments and results.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    /// Integers above `Int64.max` (a Rust `u64`), kept exact.
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let u = try? c.decode(UInt64.self) {
            self = .uint(u)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .uint(let u): try c.encode(u)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public static let emptyObject = JSONValue.object([:])

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }
}

/// `BotWorkspace` on the Rust side: `{"kind":"session"}` (always in P1) or
/// `{"kind":"vm","vmId":"..."}` (P4).
public enum HelperWorkspace: Codable, Sendable, Equatable {
    case session
    case vm(vmId: String)

    private enum CodingKeys: String, CodingKey { case kind, vmId }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "session": self = .session
        case "vm": self = .vm(vmId: try c.decode(String.self, forKey: .vmId))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown workspace kind \(other)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .session:
            try c.encode("session", forKey: .kind)
        case .vm(let id):
            try c.encode("vm", forKey: .kind)
            try c.encode(id, forKey: .vmId)
        }
    }
}

/// One request line from the daemon. The Rust client always sends every field; decoding is
/// lenient on `token` (absent: refused as a bad token), `args` (absent: `{}`) and `workspace`
/// (absent: session) so that a malformed request still gets a reply carrying its id.
public struct HelperRequest: Codable, Sendable, Equatable {
    public var id: String
    public var token: String?
    public var tool: String
    public var args: JSONValue
    public var workspace: HelperWorkspace

    public init(
        id: String, token: String?, tool: String, args: JSONValue = .emptyObject,
        workspace: HelperWorkspace = .session
    ) {
        self.id = id
        self.token = token
        self.tool = tool
        self.args = args
        self.workspace = workspace
    }

    private enum CodingKeys: String, CodingKey { case id, token, tool, args, workspace }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        token = try c.decodeIfPresent(String.self, forKey: .token)
        tool = try c.decode(String.self, forKey: .tool)
        args = try c.decodeIfPresent(JSONValue.self, forKey: .args) ?? .emptyObject
        workspace = try c.decodeIfPresent(HelperWorkspace.self, forKey: .workspace) ?? .session
    }
}

/// Error codes the daemon maps in `HelperError::from_body`.
public enum HelperErrorCode: String, Codable, Sendable, CaseIterable {
    case permissionMissing = "permission_missing"
    case helperUnavailable = "helper_unavailable"
    case screenLocked = "screen_locked"
    case userTookControl = "user_took_control"
    case stopped = "stopped"
    case notFound = "not_found"
    case invalidArgs = "invalid_args"
    /// The request token does not match `computer.token` (another daemon rewrote it). The
    /// daemon reads it as `helper_unavailable`, never as an argument error.
    case unauthorized = "unauthorized"
    /// Before a step of `click`, `drag`, `type` or `key`, the active app was not the one the
    /// daemon judged (`expectPid`, `expectApp`, `expectApps`).
    case targetChanged = "target_changed"
}

/// `HelperErrorBody` on the Rust side. `code` stays a string on the wire.
public struct HelperErrorBody: Codable, Sendable, Equatable {
    public var code: String
    public var message: String

    public init(code: HelperErrorCode, message: String) {
        self.code = code.rawValue
        self.message = message
    }

    /// A code outside `HelperErrorCode`: the VM codes of the P4 relay (`vm_not_found`,
    /// `vm_not_running`, `guest_unavailable`, ..., `VMError.code`).
    public init(rawCode: String, message: String) {
        self.code = rawCode
        self.message = message
    }
}

/// One reply line. `nil` fields are left out, like `skip_serializing_if = "Option::is_none"`.
public struct HelperResponse: Codable, Sendable, Equatable {
    public var id: String
    public var ok: Bool
    public var result: JSONValue?
    public var screenshotJpegB64: String?
    public var thumbJpegB64: String?
    public var durationMs: UInt64?
    public var error: HelperErrorBody?

    public init(
        id: String, ok: Bool, result: JSONValue? = nil, screenshotJpegB64: String? = nil,
        thumbJpegB64: String? = nil, durationMs: UInt64? = nil, error: HelperErrorBody? = nil
    ) {
        self.id = id
        self.ok = ok
        self.result = result
        self.screenshotJpegB64 = screenshotJpegB64
        self.thumbJpegB64 = thumbJpegB64
        self.durationMs = durationMs
        self.error = error
    }

    public static func success(id: String, result: JSONValue = .emptyObject) -> HelperResponse {
        HelperResponse(id: id, ok: true, result: result)
    }

    public static func failure(id: String, _ code: HelperErrorCode, _ message: String)
        -> HelperResponse
    {
        HelperResponse(id: id, ok: false, error: HelperErrorBody(code: code, message: message))
    }

    public static func failure(id: String, rawCode: String, _ message: String) -> HelperResponse {
        HelperResponse(id: id, ok: false, error: HelperErrorBody(rawCode: rawCode, message: message))
    }
}

/// Result of `status` (`HelperStatus` on the Rust side, every field defaulted there).
public struct HelperStatusDTO: Codable, Sendable, Equatable {
    public var running: Bool
    public var accessibility: Bool
    public var screenRecording: Bool
    public var version: String
    public var screenLocked: Bool
    public var frontmostApp: String?
    public var takeover: Bool
    public var lastUserEventMs: Int64?
    public var stopped: Bool
    public var resumeRequested: Bool
    public var stopRequested: Bool
    /// Input Monitoring granted and the takeover tap running. The daemon lifts a bot's
    /// "input monitoring permission missing" block once it reads true.
    public var inputMonitoring: Bool
    /// `HelperState.bootId`: random per helper process. A change tells the daemon to resync
    /// (`reset_banners`, `set_stopped`, banners).
    public var bootId: String?

    public init(
        running: Bool = true, accessibility: Bool = false, screenRecording: Bool = false,
        version: String = "", screenLocked: Bool = false, frontmostApp: String? = nil,
        takeover: Bool = false, lastUserEventMs: Int64? = nil, stopped: Bool = false,
        resumeRequested: Bool = false, stopRequested: Bool = false, inputMonitoring: Bool = false,
        bootId: String? = nil
    ) {
        self.running = running
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.version = version
        self.screenLocked = screenLocked
        self.frontmostApp = frontmostApp
        self.takeover = takeover
        self.lastUserEventMs = lastUserEventMs
        self.stopped = stopped
        self.resumeRequested = resumeRequested
        self.stopRequested = stopRequested
        self.inputMonitoring = inputMonitoring
        self.bootId = bootId
    }
}

/// Result of `inspect` (`InspectResult` on the Rust side). Frames are `[x, y, w, h]`, sizes
/// `[w, h]`: Rust reads `[f64; 4]` and `[f64; 2]`, so an array of another length is left out
/// when encoding rather than failing the daemon's whole decode.
public struct InspectDTO: Codable, Sendable, Equatable {
    public var frontmostApp: String?
    public var elementApp: String?
    public var elementRole: String?
    public var elementFrame: [Double]?
    public var focusedRole: String?
    public var screenSize: [Double]?
    /// Process of `frontmostApp`; the daemon sends it back as `expectPid`.
    public var frontmostPid: Int32?
    /// True when the focus was read: nothing has it, or `focusedRole` is its role. Left out
    /// when the read failed (the daemon then treats the focus as a password field).
    public var focusKnown: Bool?
    /// `click`, `scroll`, `drag`: owner of the topmost window under each point, in argument
    /// order; `nil` (JSON `null`) when the owner has no bundle ID.
    public var pointApps: [String?]?
    /// Area the last capture shows, in global screen points (main display before any).
    public var captureFrame: [Double]?
    /// A point of `click`, `scroll` or `drag` lands in the menu bar (owner Window Server, or
    /// a menu bar, status item or open menu window layer), or the `ax_press` / `ax_set_value`
    /// element has a menu role. The daemon always cards such a click, drag or press.
    public var menuBar: Bool?

    public init(
        frontmostApp: String? = nil, elementApp: String? = nil, elementRole: String? = nil,
        elementFrame: [Double]? = nil, focusedRole: String? = nil, screenSize: [Double]? = nil,
        frontmostPid: Int32? = nil, focusKnown: Bool? = nil, pointApps: [String?]? = nil,
        captureFrame: [Double]? = nil, menuBar: Bool? = nil
    ) {
        self.frontmostApp = frontmostApp
        self.elementApp = elementApp
        self.elementRole = elementRole
        self.elementFrame = elementFrame
        self.focusedRole = focusedRole
        self.screenSize = screenSize
        self.frontmostPid = frontmostPid
        self.focusKnown = focusKnown
        self.pointApps = pointApps
        self.captureFrame = captureFrame
        self.menuBar = menuBar
    }

    private enum CodingKeys: String, CodingKey {
        case frontmostApp, elementApp, elementRole, elementFrame, focusedRole, screenSize
        case frontmostPid, focusKnown, pointApps, captureFrame, menuBar
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(frontmostApp, forKey: .frontmostApp)
        try c.encodeIfPresent(elementApp, forKey: .elementApp)
        try c.encodeIfPresent(elementRole, forKey: .elementRole)
        if let f = elementFrame, f.count == 4 { try c.encode(f, forKey: .elementFrame) }
        try c.encodeIfPresent(focusedRole, forKey: .focusedRole)
        if let s = screenSize, s.count == 2 { try c.encode(s, forKey: .screenSize) }
        try c.encodeIfPresent(frontmostPid, forKey: .frontmostPid)
        try c.encodeIfPresent(focusKnown, forKey: .focusKnown)
        try c.encodeIfPresent(pointApps, forKey: .pointApps)
        if let f = captureFrame, f.count == 4 { try c.encode(f, forKey: .captureFrame) }
        try c.encodeIfPresent(menuBar, forKey: .menuBar)
    }
}

/// What a tool returns on success.
public struct ToolOutput: Sendable, Equatable {
    public var result: JSONValue
    public var screenshotJpegB64: String?
    public var thumbJpegB64: String?

    public init(
        result: JSONValue = .emptyObject, screenshotJpegB64: String? = nil,
        thumbJpegB64: String? = nil
    ) {
        self.result = result
        self.screenshotJpegB64 = screenshotJpegB64
        self.thumbJpegB64 = thumbJpegB64
    }
}

/// A refusal or failure with a protocol code. Backends throw it; the router turns it into
/// an error reply.
public struct HelperFailure: Error, Sendable, Equatable {
    public var code: HelperErrorCode
    public var message: String

    public init(_ code: HelperErrorCode, _ message: String) {
        self.code = code
        self.message = message
    }

    public static let badToken = HelperFailure(.unauthorized, "bad token")
    public static let badRequest = HelperFailure(.invalidArgs, "bad request")
    public static let stopped = HelperFailure(.stopped, "bots are stopped")
    public static let screenLocked = HelperFailure(.screenLocked, "screen is locked")
    public static let userTookControl = HelperFailure(.userTookControl, "user input detected")
    public static let neverCaptured = HelperFailure(.notFound, "app is never captured")
    public static let targetChanged = HelperFailure(
        .targetChanged, "the active app is not the one the action was checked for")
}

/// Names of the requests, as in `protocol.rs` and `tools.rs`.
public enum HelperTools {
    public static let status = "status"
    public static let setBanner = "set_banner"
    public static let setStopped = "set_stopped"
    public static let neverCapture = "never_capture"
    public static let inspect = "inspect"
    /// Sent by the daemon once an approval card is answered (approve once, approve for the
    /// session, deny): the user's input that answered it is not a takeover. No args.
    public static let ackUserEvents = "ack_user_events"
    /// Sent by the daemon before it resyncs the helper: drop every banner, the takeover mark
    /// and the pending Resume and Stop requests. No args.
    public static let resetBanners = "reset_banners"

    public static let control: Set<String> = [
        status, setBanner, setStopped, neverCapture, inspect, ackUserEvents, resetBanners,
    ]

    /// Reads (`READ_TOOLS` in `policy.rs`); every other tool is an action.
    public static let reads: Set<String> = ["screenshot", "ax_tree", "app_list"]

    /// The twelve tools of `computer_tool_specs()`.
    public static let all: [String] = [
        "screenshot", "ax_tree", "app_list", "ax_press", "ax_set_value", "click", "type", "key",
        "scroll", "drag", "app_open", "window_focus",
    ]

    /// What a request with `workspace.kind == "vm"` sends to the VM's guest helper (P4): the
    /// twelve tools and `inspect`, plus `status`, `set_banner` and `reset_banners` (controller
    /// ruling T9: the takeover detection runs in the guest; the guest uses the banner only to
    /// arm it and shows none). Never `set_stopped`, `never_capture`, `ack_user_events` (the
    /// global stop and approvals stay on the host), never an extra request (`imessage_*`),
    /// never `app_register_child`.
    public static let vmRelayed: Set<String> = Set(all).union([inspect, status, setBanner, resetBanners])

    public static func isAction(_ tool: String) -> Bool { !reads.contains(tool) }

    /// VM control requests (P4), served by the host helper's `VMControl` with the token like
    /// the other control requests; never relayed to a guest, never tools a model can call.
    public static let vmControl: Set<String> = [
        "vm_host", "vm_list", "vm_status", "vm_create", "vm_update", "vm_install", "vm_start",
        "vm_stop", "vm_delete", "vm_show",
    ]
}
