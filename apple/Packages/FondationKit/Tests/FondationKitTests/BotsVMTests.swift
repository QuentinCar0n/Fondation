import Foundation
import Testing
@testable import FondationKit

/// VM API of the bots (P4). JSON is what the daemon sends: serde camelCase of `VmInfo` and
/// `VmHost` (`crates/fondation-bots/src/vm.rs`), `inputMonitoring` left out when unknown.
@MainActor
@Suite(.serialized)
struct BotsVMTests {
    static let local = URL(string: "http://127.0.0.1:7481")!
    static let vmId = "vm_0f6c2d1e9a8b4c7d8e5f4a3b2c1d0e9f"

    static func vmJSON(state: String, extra: String = "") -> String {
        """
        {"id":"\(vmId)","name":"Work VM","state":"\(state)","cpuCount":4,"memoryBytes":8589934592,\
        "diskBytes":85899345920,"installed":true,"guestConnected":false,"guestReady":false,\
        "guestOutdated":false\(extra.isEmpty ? "" : "," + extra)}
        """
    }

    static func vm(_ state: BotVMState, progress: Double? = nil, error: String? = nil, connected: Bool = false) -> BotVM {
        BotVM(id: vmId, name: "Work VM", state: state, progress: progress, cpuCount: 4, memoryBytes: 8 << 30,
              diskBytes: 80 << 30, installed: true, guestConnected: connected, error: error)
    }

    // MARK: Models

    @Test func decodesVmInfo() throws {
        let json = """
        {"id":"\(Self.vmId)","name":"Work VM","state":"installing","phase":"install","progress":0.63,\
        "cpuCount":4,"memoryBytes":8589934592,"diskBytes":85899345920,"ipswBuild":"25A354",\
        "installed":false,"guestConnected":false,"guestReady":false,"guestOutdated":false,\
        "accessibility":null,"screenRecording":null,"error":null,"boundBotId":"bot_a"}
        """
        let v = try JSONDecoder().decode(BotVM.self, from: Data(json.utf8))
        #expect(v.id == Self.vmId && v.name == "Work VM")
        #expect(v.state == .installing && v.phase == "install" && v.progress == 0.63)
        #expect(v.cpuCount == 4 && v.memoryBytes == 8_589_934_592 && v.diskBytes == 85_899_345_920)
        #expect(v.ipswBuild == "25A354" && !v.installed && !v.guestConnected && !v.guestReady && !v.guestOutdated)
        #expect(v.accessibility == nil && v.screenRecording == nil && v.inputMonitoring == nil && v.error == nil)
        #expect(v.boundBotId == "bot_a")
        #expect(v.statusText == "Installing macOS 63%")
    }

    @Test func decodesInputMonitoringWhenPresent() throws {
        let extra = #""accessibility":true,"screenRecording":true,"inputMonitoring":false"#
        let v = try JSONDecoder().decode(BotVM.self, from: Data(Self.vmJSON(state: "running", extra: extra).utf8))
        #expect(v.accessibility == true && v.screenRecording == true && v.inputMonitoring == false)
        #expect(v.boundBotId == nil)
    }

    @Test func decodesEveryState() throws {
        let all: [(String, BotVMState)] = [("created", .created), ("downloading", .downloading), ("installing", .installing),
                                           ("stopped", .stopped), ("starting", .starting), ("running", .running),
                                           ("stopping", .stopping), ("failed", .failed)]
        for (wire, state) in all {
            let v = try JSONDecoder().decode(BotVM.self, from: Data(Self.vmJSON(state: wire).utf8))
            #expect(v.state == state, "\(wire)")
            #expect(state.rawValue == wire)
        }
        for wire in ["paused", "Running", "unknown"] {
            let v = try JSONDecoder().decode(BotVM.self, from: Data(Self.vmJSON(state: wire).utf8))
            #expect(v.state == .unknown, "\(wire)")
            #expect(v.statusText == "Unknown state")
            #expect(!v.allowsActions)
        }
        #expect(Self.vm(.running).allowsActions && Self.vm(.failed).allowsActions)
    }

    /// One VM this app cannot read never empties the list: an unknown state is kept as
    /// `unknown`, an entry that does not decode at all drops out alone.
    @Test func listKeepsTheVMsItCanRead() async throws {
        let (s, session) = try store()
        let list = "[\(Self.vmJSON(state: "running")),\(Self.vmJSON(state: "paused")),{\"id\":\"vm_bad\"},42,\(Self.vmJSON(state: "stopped"))]"
        VMStub.reset { _ in (200, Data(list.utf8)) }
        let vms = await run(session) { await s.botVMs() }
        #expect(vms.map(\.state) == [.running, .unknown, .stopped])
        #expect(vms.map(\.allowsActions) == [true, false, true])
    }

    /// Encoding leaves `inputMonitoring` out when nil, like the daemon.
    @Test func encodesLikeTheDaemon() throws {
        let data = try JSONEncoder().encode(Self.vm(.stopped))
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["inputMonitoring"] == nil)
        #expect(obj["state"] as? String == "stopped")
        #expect(obj["cpuCount"] as? Int == 4)
        #expect(try JSONDecoder().decode(BotVM.self, from: data) == Self.vm(.stopped))
    }

    @Test func statusTextShowsProgress() {
        #expect(Self.vm(.created).statusText == "Created")
        #expect(Self.vm(.downloading, progress: 0.42).statusText == "Downloading macOS 42%")
        #expect(Self.vm(.downloading).statusText == "Downloading macOS")
        #expect(Self.vm(.installing, progress: 0.63).statusText == "Installing macOS 63%")
        #expect(Self.vm(.installing, progress: 0.29).statusText == "Installing macOS 29%")
        #expect(Self.vm(.installing, progress: 1.5).statusText == "Installing macOS 100%")
        #expect(Self.vm(.stopped).statusText == "Stopped")
        #expect(Self.vm(.starting).statusText == "Starting")
        #expect(Self.vm(.running, connected: true).statusText == "Running")
        #expect(Self.vm(.running).statusText == "Running, guest not connected")
        #expect(Self.vm(.stopping).statusText == "Stopping")
        #expect(Self.vm(.failed, error: "disk full").statusText == "Failed: disk full")
        #expect(Self.vm(.failed).statusText == "Failed")
    }

    @Test func needsSetupUntilGuestReady() {
        var v = Self.vm(.running, connected: true)
        #expect(v.needsSetup)
        v.guestReady = true
        #expect(!v.needsSetup)
        // A set-up VM stays set up while stopped (the helper keeps guestReady).
        v.state = .stopped
        v.guestConnected = false
        #expect(!v.needsSetup)
        // Not installed yet: install first, no setup.
        var fresh = Self.vm(.created)
        fresh.installed = false
        #expect(!fresh.needsSetup)
    }

    @Test func workspaceCoding() throws {
        let vm = try JSONEncoder().encode(BotWorkspaceValue.vm("vm_1"))
        #expect(try JSONSerialization.jsonObject(with: vm) as? [String: String] == ["kind": "vm", "vmId": "vm_1"])
        let session = try JSONEncoder().encode(BotWorkspaceValue.session)
        #expect(try JSONSerialization.jsonObject(with: session) as? [String: String] == ["kind": "session"])
        #expect(try JSONDecoder().decode(BotWorkspaceValue.self, from: Data(#"{"kind":"session"}"#.utf8)) == .session)
        #expect(try JSONDecoder().decode(BotWorkspaceValue.self, from: Data(#"{"kind":"vm","vmId":"vm_2"}"#.utf8)) == .vm("vm_2"))
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(BotWorkspaceValue.self, from: Data(#"{"kind":"vm"}"#.utf8))
        }
        #expect(BotWorkspaceValue(BotWorkspaceDTO()) == .session)
        #expect(BotWorkspaceValue(BotWorkspaceDTO(kind: "vm", vmId: "vm_3")) == .vm("vm_3"))
        #expect(BotWorkspaceValue(BotWorkspaceDTO(kind: "cloud")) == nil)
    }

    @Test func imageEncoding() throws {
        let file = try JSONEncoder().encode(BotVMImage.file("/x.ipsw"))
        #expect(try JSONSerialization.jsonObject(with: file) as? [String: String] == ["kind": "file", "path": "/x.ipsw"])
        let latest = try JSONEncoder().encode(BotVMImage.latest)
        #expect(try JSONSerialization.jsonObject(with: latest) as? [String: String] == ["kind": "latest"])
        #expect(try JSONDecoder().decode(BotVMImage.self, from: file) == .file("/x.ipsw"))
    }

    static func host(maxMemoryGB: UInt64 = 16, minDiskGB: UInt64 = 64) -> BotVMHost {
        BotVMHost(supported: true, maxCpu: 8, maxMemoryBytes: maxMemoryGB << 30, defaultCpu: 4,
                  defaultMemoryBytes: 8 << 30, defaultDiskBytes: 80 << 30, minDiskBytes: minDiskGB << 30)
    }

    @Test func decodesVmHost() throws {
        let json = #"{"supported":false,"reason":"Virtual machines need a Mac with Apple silicon.","maxCpu":0,"maxMemoryBytes":0,"defaultCpu":4,"defaultMemoryBytes":8589934592,"defaultDiskBytes":85899345920,"minDiskBytes":68719476736}"#
        let h = try JSONDecoder().decode(BotVMHost.self, from: Data(json.utf8))
        #expect(!h.supported && h.reason == "Virtual machines need a Mac with Apple silicon.")
        #expect(h.maxCpu == 0 && h.memoryChoicesGB.isEmpty)
        #expect(h.defaultDiskBytes == 80 << 30 && h.minDiskBytes == 64 << 30)
        let ok = try JSONDecoder().decode(BotVMHost.self, from: Data(#"{"supported":true,"maxCpu":8,"maxMemoryBytes":17179869184,"defaultCpu":4,"defaultMemoryBytes":8589934592,"defaultDiskBytes":85899345920,"minDiskBytes":68719476736}"#.utf8))
        #expect(ok == Self.host())
    }

    @Test func memoryChoicesFollowHost() {
        #expect(Self.host(maxMemoryGB: 16).memoryChoicesGB == [4, 6, 8, 10, 12, 14, 16])
        #expect(Self.host(maxMemoryGB: 9).memoryChoicesGB == [4, 6, 8])
        #expect(Self.host(maxMemoryGB: 4).memoryChoicesGB == [4])
        #expect(Self.host(maxMemoryGB: 3).memoryChoicesGB == [])
    }

    @Test func diskChoicesStartAtTheMinimum() {
        #expect(Self.host(minDiskGB: 64).diskChoicesGB == [64, 80, 128, 256])
        #expect(Self.host(minDiskGB: 80).diskChoicesGB == [80, 128, 256])
        #expect(Self.host(minDiskGB: 100).diskChoicesGB == [100, 128, 256])
    }

    @Test func specDefaultsFollowHost() {
        let s = BotVMSpec.defaults(Self.host())
        #expect(s == BotVMSpec(name: "Bot VM", cpuCount: 4, memoryBytes: 8 << 30, diskBytes: 80 << 30))
    }

    @Test func vmIdRuleMatchesTheDaemon() {
        #expect(FondationStoreViewModel.isVMId(Self.vmId))
        #expect(FondationStoreViewModel.isVMId("vm_A-9_z"))
        #expect(FondationStoreViewModel.isVMId(String(repeating: "x", count: 64)))
        #expect(!FondationStoreViewModel.isVMId(String(repeating: "x", count: 65)))
        #expect(!FondationStoreViewModel.isVMId(""))
        #expect(!FondationStoreViewModel.isVMId("vm_1/start"))
        #expect(!FondationStoreViewModel.isVMId("../host"))
        #expect(!FondationStoreViewModel.isVMId("vm_é"))
    }

    // MARK: Requests

    func store() throws -> (FondationStoreViewModel, URLSession) {
        let (s, session, _) = try storeWithDir()
        return (s, session)
    }

    func storeWithDir() throws -> (FondationStoreViewModel, URLSession, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bvm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("t0k3n\n".utf8).write(to: dir.appendingPathComponent("api-token"))
        let auth = LocalDaemonAuth()
        let base = Self.local
        auth.setProvider { LocalDaemonRegistration(baseURL: base, dataDirectory: dir) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [VMStub.self]
        return (FondationStoreViewModel(baseURL: base, localAuth: auth), URLSession(configuration: cfg), dir)
    }

    func run<T>(_ session: URLSession, _ body: () async -> T) async -> T {
        await BotVMTransport.$session.withValue(session) { await body() }
    }

    func json(_ body: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    @Test func readsHostListAndOneVM() async throws {
        let (s, session) = try store()
        let one = Self.vmJSON(state: "stopped", extra: #""boundBotId":"bot_a""#)
        VMStub.reset { sent in
            switch sent.path {
            case "/api/bots/vms/host":
                return (200, Data(#"{"supported":true,"maxCpu":8,"maxMemoryBytes":17179869184,"defaultCpu":4,"defaultMemoryBytes":8589934592,"defaultDiskBytes":85899345920,"minDiskBytes":68719476736}"#.utf8))
            case "/api/bots/vms": return (200, Data("[\(one)]".utf8))
            default: return (200, Data(one.utf8))
            }
        }
        let host = await run(session) { await s.botVMHost() }
        let list = await run(session) { await s.botVMs() }
        let vm = await run(session) { await s.botVM(Self.vmId) }
        #expect(host == Self.host())
        #expect(list.count == 1 && list.first?.boundBotId == "bot_a")
        #expect(vm?.state == .stopped)
        #expect(VMStub.requests.map(\.path) == ["/api/bots/vms/host", "/api/bots/vms", "/api/bots/vms/\(Self.vmId)"])
        for sent in VMStub.requests {
            #expect(sent.method == "GET")
            #expect(sent.authorization == "Bearer t0k3n")
            #expect(sent.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        }
    }

    @Test func readsAreNilOnFailure() async throws {
        let (s, session) = try store()
        VMStub.reset { _ in (503, Data(#"{"error":"x","code":"helper_unavailable"}"#.utf8)) }
        #expect(await run(session) { await s.botVMHost() } == nil)
        #expect(await run(session) { await s.botVMs() }.isEmpty)
        #expect(await run(session) { await s.botVM(Self.vmId) } == nil)
        VMStub.reset { _ in (200, Data("not json".utf8)) }
        #expect(await run(session) { await s.botVMs() }.isEmpty)
    }

    @Test func writesSendTheirBodiesWithTheToken() async throws {
        let (s, session) = try store()
        let answer = Self.vmJSON(state: "created")
        VMStub.reset { sent in
            sent.path.hasSuffix("/show") || sent.method == "DELETE" ? (204, Data()) : (200, Data(answer.utf8))
        }
        let spec = BotVMSpec(name: "Work VM", cpuCount: 4, memoryBytes: 8 << 30, diskBytes: 80 << 30)
        let created = await run(session) { await s.createBotVM(spec) }
        let updated = await run(session) { await s.updateBotVM(Self.vmId, name: "Renamed", cpuCount: nil, memoryBytes: 12 << 30) }
        let installed = await run(session) { await s.installBotVM(Self.vmId, image: .file("/Users/me/x.ipsw")) }
        let latest = await run(session) { await s.installBotVM(Self.vmId, image: .latest) }
        let started = await run(session) { await s.startBotVM(Self.vmId) }
        let stopped = await run(session) { await s.stopBotVM(Self.vmId) }
        let shown = await run(session) { await s.showBotVM(Self.vmId) }
        let deleted = await run(session) { await s.deleteBotVM(Self.vmId) }
        for r in [created, updated, installed, latest, started, stopped] {
            #expect((try? r.get())?.state == .created)
        }
        #expect((try? shown.get()) != nil)
        #expect((try? deleted.get()) != nil)

        let p = "/api/bots/vms/\(Self.vmId)"
        let sent = VMStub.requests
        #expect(sent.map { "\($0.method) \($0.path)" } == [
            "POST /api/bots/vms", "PATCH \(p)", "POST \(p)/install", "POST \(p)/install",
            "POST \(p)/start", "POST \(p)/stop", "POST \(p)/show", "DELETE \(p)",
        ])
        for r in sent {
            #expect(r.authorization == "Bearer t0k3n", "\(r.method) \(r.path)")
            #expect(r.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        }
        let createBody = try json(sent[0].body)
        #expect(Set(createBody.keys) == ["name", "cpuCount", "memoryBytes", "diskBytes"])
        #expect(createBody["name"] as? String == "Work VM" && createBody["cpuCount"] as? Int == 4)
        #expect((createBody["memoryBytes"] as? NSNumber)?.uint64Value == 8 << 30)
        #expect((createBody["diskBytes"] as? NSNumber)?.uint64Value == 80 << 30)
        #expect(sent[0].contentType == "application/json")
        let patchBody = try json(sent[1].body)
        #expect(Set(patchBody.keys) == ["name", "memoryBytes"])
        #expect(patchBody["name"] as? String == "Renamed")
        #expect(try json(sent[2].body) as? [String: String] == ["kind": "file", "path": "/Users/me/x.ipsw"])
        #expect(try json(sent[3].body) as? [String: String] == ["kind": "latest"])
        #expect(sent[4].body.isEmpty && sent[7].body.isEmpty)
    }

    @Test func setsTheBotWorkspace() async throws {
        let (s, session) = try store()
        VMStub.reset { _ in (200, Data("{}".utf8)) }
        let r = await run(session) { await s.setBotWorkspace("bot_a", .vm(Self.vmId)) }
        let back = await run(session) { await s.setBotWorkspace("bot_a", .session) }
        #expect((try? r.get()) != nil && (try? back.get()) != nil)
        let sent = VMStub.requests
        #expect(sent.map { "\($0.method) \($0.path)" } == ["PATCH /api/bots/bot_a", "PATCH /api/bots/bot_a"])
        #expect(sent.allSatisfy { $0.authorization == "Bearer t0k3n" })
        #expect(try json(sent[0].body) as? [String: [String: String]] == ["workspace": ["kind": "vm", "vmId": Self.vmId]])
        #expect(try json(sent[1].body) as? [String: [String: String]] == ["workspace": ["kind": "session"]])
    }

    @Test func badIdsNeverReachThePath() async throws {
        let (s, session) = try store()
        VMStub.reset { _ in (200, Data(Self.vmJSON(state: "running").utf8)) }
        #expect(await run(session) { await s.botVM("../host") } == nil)
        let results: [Result<Void, BotVMAPIError>] = [
            await run(session) { await s.startBotVM("vm_1/stop") }.map { _ in () },
            await run(session) { await s.stopBotVM("") }.map { _ in () },
            await run(session) { await s.updateBotVM("a b", name: "x", cpuCount: nil, memoryBytes: nil) }.map { _ in () },
            await run(session) { await s.installBotVM("vm_1?x", image: .latest) }.map { _ in () },
            await run(session) { await s.deleteBotVM("vm_1#") },
            await run(session) { await s.showBotVM("vm_é") },
            await run(session) { await s.setBotWorkspace("../bots", .session) },
            await run(session) { await s.setBotWorkspace("bot_a", .vm("vm_1/x")) },
        ]
        for r in results {
            guard case .failure(let e) = r else {
                Issue.record("bad id accepted")
                continue
            }
            #expect(e.code == BotVMAPIError.invalidId)
        }
        #expect(VMStub.requests.isEmpty)
    }

    // MARK: Refusals

    /// Every code the VM routes and the workspace PATCH can return (docs/bots/error-codes.json)
    /// keeps its code; the text is chosen on the code.
    @Test func everyRouteCodeIsMapped() async throws {
        let (s, session) = try store()
        let cases: [(Int, String, String)] = [
            (401, "local_token_required", NativeRefusal.localTokenRequired.message),
            (403, "operate_required", "This connection cannot change bots."),
            (404, "not_found", "This bot no longer exists."),
            (400, "invalid_bot_id", "This bot id is not valid."),
            (400, "bad_request", "daemon text"),
            (413, "too_large", "The request is too large."),
            (500, "internal", "The Mac failed to do it. See the daemon log."),
            (503, "helper_unavailable", "The Fondation Computer Helper is not responding."),
            (404, "vm_not_found", "This virtual machine no longer exists."),
            (409, "vm_in_use", "This virtual machine is a bot's workspace."),
            (409, "vm_not_ready", "The virtual machine is not installed."),
            (409, "vm_not_running", "The virtual machine is not running."),
            (409, "vm_busy", "The virtual machine is busy. Try again when it is done."),
            (409, "vm_limit", "Two virtual machines already run on this Mac. Stop one first."),
            (409, "vm_failed", "daemon text"),
            (409, "guest_unavailable", "daemon text"),
            (409, "guest_outdated", "The guest helper in the virtual machine is outdated. Run the setup in the VM again."),
            (409, "unsupported_host", "Virtual machines need a Mac with Apple silicon."),
        ]
        for (status, code, text) in cases {
            VMStub.reset { _ in (status, Data(#"{"error":"daemon text","code":"\#(code)"}"#.utf8)) }
            let results: [Result<Void, BotVMAPIError>] = [
                await run(session) { await s.createBotVM(BotVMSpec.defaults(Self.host())) }.map { _ in () },
                await run(session) { await s.startBotVM(Self.vmId) }.map { _ in () },
                await run(session) { await s.deleteBotVM(Self.vmId) },
                await run(session) { await s.setBotWorkspace("bot_a", .vm(Self.vmId)) },
            ]
            for r in results {
                guard case .failure(let e) = r else {
                    Issue.record("\(code) succeeded")
                    continue
                }
                #expect(e == BotVMAPIError(code: code, message: text, status: status))
            }
        }
    }

    /// Each VM code of the route list in docs/bots/error-codes.json is one of the codes above.
    @Test func vmCodesOfTheContractAreCovered() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/bots/error-codes.json")
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let codes = try #require(obj["codes"] as? [[String: Any]]).compactMap { $0["code"] as? String }
        let vm = ["helper_unavailable", "vm_not_found", "vm_in_use", "vm_not_ready", "vm_not_running", "vm_busy",
                  "vm_limit", "vm_failed", "guest_unavailable", "guest_outdated", "unsupported_host"]
        for c in vm { #expect(codes.contains(c), "\(c)") }
        // Fixed texts never fall back to the daemon's text, except where the daemon's is the point.
        for c in vm where !["vm_failed", "guest_unavailable"].contains(c) {
            #expect(BotVMAPIError.message(for: c, daemonText: "daemon text") != "daemon text", "\(c)")
        }
    }

    @Test func refusalsWithoutACodeNeverShowTheBody() async throws {
        let (s, session) = try store()
        let cases: [(Int, String, String, String)] = [
            (404, "", BotVMAPIError.routesMissing,
             "This Mac runs an older Fondation without virtual machines. Update Fondation."),
            (405, "", BotVMAPIError.routesMissing,
             "This Mac runs an older Fondation without virtual machines. Update Fondation."),
            (502, "<html>proxy echo of the request</html>", BotVMAPIError.unexpected, "The Mac refused the request (502)."),
            (409, #"{"error":"no code here"}"#, BotVMAPIError.unexpected, "The Mac refused the request (409)."),
        ]
        for (status, body, code, text) in cases {
            VMStub.reset { _ in (status, Data(body.utf8)) }
            for r in [await run(session) { await s.startBotVM(Self.vmId) }.map { _ in () },
                      await run(session) { await s.setBotWorkspace("bot_a", .session) }] {
                guard case .failure(let e) = r else {
                    Issue.record("\(status) succeeded")
                    continue
                }
                #expect(e == BotVMAPIError(code: code, message: text, status: status), "\(body)")
            }
        }
        // A coded refusal without its text (or with an empty one) gets the fixed fallback, never
        // the raw JSON, on the VM routes and on the workspace PATCH alike.
        for body in [#"{"code":"vm_failed"}"#, #"{"code":"guest_unavailable","error":""}"#] {
            VMStub.reset { _ in (409, Data(body.utf8)) }
            for r in [await run(session) { await s.startBotVM(Self.vmId) }.map { _ in () },
                      await run(session) { await s.setBotWorkspace("bot_a", .vm(Self.vmId)) }] {
                guard case .failure(let e) = r else {
                    Issue.record("succeeded")
                    continue
                }
                #expect(!e.message.contains("{"), "\(body)")
                #expect(e.message == "The Mac refused the request."
                        || e.message == "The guest helper in the virtual machine does not answer.", "\(body)")
            }
        }
        #expect(BotVMAPIError.from(status: 0, data: Data()) ==
                BotVMAPIError(code: BotVMAPIError.unreachable, message: "Could not reach the Mac.", status: 0))
    }

    @Test func unreadableSuccessIsAnError() async throws {
        let (s, session) = try store()
        VMStub.reset { _ in (200, Data(#"{"id":"vm_1"}"#.utf8)) }
        let r = await run(session) { await s.startBotVM(Self.vmId) }
        guard case .failure(let e) = r else {
            Issue.record("succeeded")
            return
        }
        #expect(e.code == BotVMAPIError.unexpected && e.status == 200)
    }

    @Test func answerFromALeftDaemonIsDropped() async throws {
        let (s, session) = try store()
        // The stub switches the store to another daemon before it answers: `main.sync` returns
        // only once the main actor (suspended in the request) has run the switch. No timing.
        VMStub.reset { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { s.baseURL = URL(string: "http://127.0.0.1:9999")! } }
            return (200, Data(Self.vmJSON(state: "running").utf8))
        }
        let r = await run(session) { await s.startBotVM(Self.vmId) }
        guard case .failure(let e) = r else {
            Issue.record("succeeded")
            return
        }
        #expect(e.code == BotVMAPIError.daemonChanged)
    }

    /// The workspace PATCH updates the bot in `bots`, but never with the answer of a daemon the
    /// store left during the request.
    @Test func workspaceAnswerUpdatesTheBotOfTheSameDaemonOnly() async throws {
        let (s, session) = try store()
        let bot = try JSONDecoder().decode(Bot.self, from: Data(#"{"id":"bot_a","pending":2}"#.utf8))
        let answer = #"{"id":"bot_a","workspace":{"kind":"vm","vmId":"\#(Self.vmId)"}}"#
        s.bots = [bot]
        VMStub.reset { _ in (200, Data(answer.utf8)) }
        let ok = await run(session) { await s.setBotWorkspace("bot_a", .vm(Self.vmId)) }
        #expect((try? ok.get()) != nil)
        #expect(BotWorkspaceValue(s.bots[0].workspace) == .vm(Self.vmId))
        #expect(s.bots[0].pending == 2)

        s.bots = [bot]
        VMStub.reset { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { s.baseURL = URL(string: "http://127.0.0.1:9999")! } }
            return (200, Data(answer.utf8))
        }
        let left = await run(session) { await s.setBotWorkspace("bot_a", .vm(Self.vmId)) }
        guard case .failure(let e) = left else {
            Issue.record("succeeded")
            return
        }
        #expect(e.code == BotVMAPIError.daemonChanged)
        #expect(BotWorkspaceValue(s.bots[0].workspace) == .session)
    }

    /// A VM write refused with 401 (the daemon's token changed) is sent again once with the
    /// token read anew, as Task 11 makes the VM writes need it.
    @Test func vmWriteRetriesOnceAfter401WithTheNewToken() async throws {
        let (s, session, dir) = try storeWithDir()
        let tokenFile = dir.appendingPathComponent("api-token")
        VMStub.reset { sent in
            if sent.authorization == "Bearer n3w" { return (200, Data(Self.vmJSON(state: "starting").utf8)) }
            try? Data("n3w\n".utf8).write(to: tokenFile)
            return (401, Data(#"{"error":"needs the token","code":"local_token_required"}"#.utf8))
        }
        let r = await run(session) { await s.startBotVM(Self.vmId) }
        #expect((try? r.get())?.state == .starting)
        #expect(VMStub.requests.map(\.authorization) == ["Bearer t0k3n", "Bearer n3w"])
        #expect(VMStub.requests.allSatisfy { $0.method == "POST" && $0.path == "/api/bots/vms/\(Self.vmId)/start" })

        // Still refused after the retry: the refusal comes back with its code, no third try.
        VMStub.reset { _ in (401, Data(#"{"error":"x","code":"local_token_required"}"#.utf8)) }
        let refused = await run(session) { await s.deleteBotVM(Self.vmId) }
        guard case .failure(let e) = refused else {
            Issue.record("succeeded")
            return
        }
        #expect(e.code == "local_token_required" && e.message == NativeRefusal.localTokenRequired.message)
        #expect(VMStub.requests.count == 2)
    }
}

/// Stub of the VM routes. Separate from the other stubs: suites run in parallel.
final class VMStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (StubProtocol.Sent) -> (Int, Data) = { _ in (500, Data()) }
    nonisolated(unsafe) static var requests: [StubProtocol.Sent] = []
    static let lock = NSLock()

    static func reset(_ handler: @escaping (StubProtocol.Sent) -> (Int, Data)) {
        lock.withLock {
            self.handler = handler
            requests = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sent = StubProtocol.Sent(method: request.httpMethod ?? "GET", path: request.url?.path ?? "",
                                     authorization: request.value(forHTTPHeaderField: "Authorization"),
                                     contentType: request.value(forHTTPHeaderField: "Content-Type"),
                                     cachePolicy: request.cachePolicy, body: StubProtocol.body(of: request))
        let (code, data) = Self.lock.withLock {
            Self.requests.append(sent)
            return Self.handler(sent)
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
