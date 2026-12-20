import Foundation
import Testing
@testable import FondationKit

/// An iPhone and a Mac on different releases: the golden payloads of the Rust protocol crate
/// (crates/fondation-protocol/tests/fixtures/wire) read by this app in the current shape, the
/// previous one (fields missing) and the next one (fields and enum values added).
struct WireCompatibilityTests {
    // MARK: Fixtures

    private static let fixtures: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // FondationKitTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // FondationKit
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // apple
        .deletingLastPathComponent() // repository
        .appendingPathComponent("crates/fondation-protocol/tests/fixtures/wire")

    private func json(_ name: String) throws -> Any {
        let data = try Data(contentsOf: Self.fixtures.appendingPathComponent(name))
        return try JSONSerialization.jsonObject(with: data)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// What a newer peer adds: an unknown key in every object.
    private func withFutureFields(_ v: Any) -> Any {
        if var dict = v as? [String: Any] {
            for (k, child) in dict { dict[k] = withFutureFields(child) }
            dict["zz_added_by_a_newer_peer"] = ["nested": [1, "two", NSNull()]]
            return dict
        }
        if let array = v as? [Any] { return array.map(withFutureFields) }
        return v
    }

    /// What an older peer leaves out: every key whose value is null.
    private func withoutNulls(_ v: Any) -> Any {
        if let dict = v as? [String: Any] {
            return dict.filter { !($0.value is NSNull) }.mapValues(withoutNulls)
        }
        if let array = v as? [Any] { return array.map(withoutNulls) }
        return v
    }

    private func environment(protocol p: Int, min: Int?) -> [String: Any] {
        var env: [String: Any] = ["environment_id": "env_1", "name": "Studio", "hostname": "studio", "os": "macos",
                                  "arch": "aarch64", "always_on": false, "protocol_version": p,
                                  "daemon_version": "9.9.0", "idle_rss_kb": 1, "routes": []]
        if let min { env["min_protocol_version"] = min }
        return env
    }

    // MARK: Shell

    @Test func currentShellDecodesInEveryShape() throws {
        let fixture = try json("shell.v2.json")
        let shell = try decode(ShellSnapshot.self, fixture)
        #expect(shell.activeThreads.map(\.id) == ["thr_1", "thr_2"])
        #expect(shell.environment.minProtocolVersion == 1)
        #expect(shell.environment.extensions == [ExtensionDescriptor(id: "simulators", version: "1.2.0", enabled: true, builtin: false)])
        #expect(shell.activeThreads[1].runState.isAwaitingInput)
        #expect(ProtocolCompatibility(environment: shell.environment) == .compatible)
        #expect(try decode(ShellSnapshot.self, withFutureFields(fixture)) == shell)
        #expect(try decode(ShellSnapshot.self, withoutNulls(fixture)) == shell)
    }

    @Test func shellOfAProtocol1DaemonDecodes() throws {
        let shell = try decode(ShellSnapshot.self, try json("shell.v1.json"))
        #expect(shell.environment.protocolVersion == 1)
        #expect(shell.environment.minProtocolVersion == nil)
        #expect(shell.environment.capabilities == nil)
        #expect(shell.activeThreads.first?.pinned == nil)
        #expect(shell.projects.first?.autoPull == nil)
        #expect(ProtocolCompatibility(environment: shell.environment) == .compatible)
    }

    @Test func unknownEnumValuesOfANewerDaemonKeepTheirText() throws {
        var shell = try json("shell.v2.json") as! [String: Any]
        var threads = shell["active_threads"] as! [[String: Any]]
        threads[0]["run_state"] = ["kind": "hibernating", "run_id": "run_1", "until_ms": 5]
        threads[0]["runtime_mode"] = "sandboxed_cloud"
        threads[0]["interaction_mode"] = "pair"
        threads[0]["pending_request_kind"] = "hologram"
        shell["active_threads"] = threads
        let decoded = try decode(ShellSnapshot.self, shell)
        let t = decoded.activeThreads[0]
        #expect(t.runState.kind == "hibernating")
        #expect(!t.runState.isWorking)
        #expect(t.runtimeMode == "sandboxed_cloud")
        #expect(t.interactionMode == "pair")
        #expect(t.pendingRequestKind == "hologram")
    }

    @Test func anUnreadableThreadOrProjectIsSkippedNotTheWholeShell() throws {
        var shell = try json("shell.v2.json") as! [String: Any]
        var threads = shell["active_threads"] as! [[String: Any]]
        threads[1]["diff_added"] = "many" // another type than this app reads
        shell["active_threads"] = threads
        var projects = shell["projects"] as! [[String: Any]]
        projects.append(["id": "prj_broken"])
        shell["projects"] = projects
        let decoded = try decode(ShellSnapshot.self, shell)
        #expect(decoded.activeThreads.map(\.id) == ["thr_1"])
        #expect(decoded.projects.map(\.id) == ["prj_1"])
    }

    @Test func environmentWithChangedFieldsStillSaysWhatToUpdate() throws {
        // A daemon that dropped fields this app used to require: the id and the version suffice.
        let env = try decode(EnvironmentDescriptor.self, ["environment_id": "env_1", "protocol_version": 3,
                                                          "min_protocol_version": 3, "name": "Studio"])
        #expect(env.routes.isEmpty && env.daemonVersion.isEmpty)
        #expect(ProtocolCompatibility(environment: env) == .updateThisApp(machine: "Studio", daemonVersion: ""))
    }

    // MARK: Compatibility

    @Test func compatibilityFollowsBothRanges() throws {
        let check = { (p: Int, min: Int?) in
            ProtocolCompatibility(environment: try self.decode(EnvironmentDescriptor.self, self.environment(protocol: p, min: min)))
        }
        // Same version, or a newer daemon that still accepts this app.
        #expect(try check(2, 1) == .compatible)
        #expect(try check(3, 1) == .compatible)
        #expect(try check(3, 2) == .compatible)
        #expect(try check(1, nil) == .compatible)
        // The daemon dropped this app's protocol.
        let tooNew = try check(4, 3)
        #expect(tooNew == .updateThisApp(machine: "Studio", daemonVersion: "9.9.0"))
        #expect(tooNew.title == "Update this app")
        #expect(tooNew.message?.contains("Update this app") == true)
        // The daemon is older than this app reads.
        let tooOld = try check(0, nil)
        #expect(tooOld == .updateDaemon(machine: "Studio", daemonVersion: "9.9.0"))
        #expect(tooOld.title == "Update Fondation on Studio")
        #expect(ProtocolCompatibility(environment: nil) == .compatible)
        #expect(WireProtocol.version == 2)
    }

    // MARK: Timeline and frames

    @Test func turnItemsDecodeInEveryShape() throws {
        let fixture = try json("turn_items.v2.json")
        let items = try decode([TurnItem].self, fixture)
        #expect(items.map(\.kind.type) == ["user_message", "assistant_message", "reasoning", "command_execution",
                                           "file_change", "todo_list", "proposed_plan", "web_search"])
        #expect(try decode([TurnItem].self, withFutureFields(fixture)) == items)
        #expect(try decode([TurnItem].self, withoutNulls(fixture)) == items)
    }

    @Test func aTimelineItemOfANewerKindDecodesAsItsType() throws {
        var items = try json("turn_items.v2.json") as! [[String: Any]]
        items[1]["kind"] = ["type": "hologram", "frames": 24]
        let decoded = try decode([TurnItem].self, items)
        #expect(decoded[1].kind.type == "hologram")
        #expect(decoded[1].id == "itm_2")
    }

    @Test func framesCarryTheirTypeAndTheWelcomeEnvironmentDecodes() throws {
        let frames = try json("frames.v2.json") as! [[String: Any]]
        let types = frames.compactMap { ($0["payload"] as? [String: Any])?["frame"] as? String }
        #expect(types.count == frames.count)
        let welcome = frames.first { ($0["payload"] as? [String: Any])?["frame"] as? String == "welcome" }
        let env = try decode(EnvironmentDescriptor.self, (welcome?["payload"] as! [String: Any])["environment"]!)
        #expect(env.protocolVersion == 2 && env.minProtocolVersion == 1)
    }

    // MARK: Settings and bots of another version

    @Test func settingsOfAnOlderDaemonDecode() throws {
        let older: [String: Any] = [
            "keep_awake_while_working": true, "stream_reasoning": true, "auto_capture_checkpoints": true,
            "require_device_approval": false, "worktree_cleanup_after_days": 14, "preferred_editor": "cursor",
            "max_runtime_mode_ceiling": NSNull(), "theme": "system", "translucent_sidebar": true,
            "default_provider_instance_id": "claude", "default_runtime_mode": "auto",
        ]
        let s = try decode(ServerSettings.self, older)
        #expect(s.deviceApproval == nil && s.deviceApprovalMode == "always")
        #expect(s.enablePreviewTunnel == nil)
        var newer = older
        newer["device_approval"] = "outside_local_network"
        newer["hologram_mode"] = true
        #expect(try decode(ServerSettings.self, newer).deviceApprovalMode == "outside_local_network")
    }

    @Test func botValuesFromANewerDaemonDecode() throws {
        let vm = try JSONDecoder().decode([BotVMState].self, from: Data(#"["running","hibernating"]"#.utf8))
        #expect(vm == [.running, .unknown])
        let loop = try JSONDecoder().decode(BotLoop.self, from: Data(#"{"id":"l1","status":"archived","zz":1}"#.utf8))
        #expect(loop.status == .open)
        let settings = try JSONDecoder().decode(BotProactiveSettings.self,
                                                from: Data(#"{"sources":["web","satellite"],"delivery":"pigeon"}"#.utf8))
        #expect(settings.sources == [.web])
        #expect(settings.delivery == .app)
        let needs = try JSONDecoder().decode(LossyArray<BotNeedsYouItem>.self, from: Data(
            #"[{"kind":"hologram","id":"h1"},{"kind":"loop","id":"l2","title":"Call back"}]"#.utf8))
        #expect(needs.items.map(\.id) == ["loop:l2"])
    }
}
