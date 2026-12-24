import Foundation
import FondationWidgetCore
import Testing
@testable import FondationKit

/// What Shortcuts lists, finds and answers (#3).
struct ShortcutDirectoryTests {
    private static let base = URL(string: "http://127.0.0.1:52001")!

    private static func thread(_ id: String, _ title: String, project: String = "p1", at: Int, run: String = "idle", _ more: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "project_id": project, "title": title, "provider_instance_id": "claude", "runtime_mode": "auto",
         "interaction_mode": "default", "run_state": ["kind": run], "updated_at_ms": at, "last_seq": 0, "pending_approvals": 0,
         "diff_added": 0, "diff_removed": 0].merging(more) { _, new in new }
    }

    private static func directory(_ threads: [[String: Any]]) throws -> ShortcutDirectory {
        func project(_ id: String, _ name: String) -> [String: Any] {
            ["id": id, "name": name, "monogram": "A", "root_path": "/code/\(name)", "default_runtime_mode": "auto",
             "default_provider_instance_id": "claude", "updated_at_ms": 1]
        }
        let projects = try JSONDecoder().decode([Project].self, from: JSONSerialization.data(withJSONObject: [
            project("p1", "Fondation"), project("p2", "Café"), project(Project.noProjectId, "No project"),
        ]))
        let list = try JSONDecoder().decode([ThreadSummary].self, from: JSONSerialization.data(withJSONObject: threads))
        let env = try JSONDecoder().decode(EnvironmentDescriptor.self, from: JSONSerialization.data(withJSONObject: Self.environment))
        return ShortcutDirectory(base: base, shell: ShellSnapshot(environment: env, projects: projects, activeThreads: list, settledCount: 0, cursorSeq: 0))
    }

    private static var environment: [String: Any] {[
        "environment_id": "env_1", "name": "MacBook Pro", "hostname": "mbp", "os": "macos", "arch": "arm64", "always_on": false,
        "protocol_version": 1, "daemon_version": "0.2.0", "idle_rss_kb": 0, "routes": [String](),
    ]}

    private static var sample: [[String: Any]] {[
        thread("old-pin", "Release notes", at: 10, ["pinned": true]),
        thread("new", "Fix the login", at: 90, run: "running", ["branch": "fix/login", "worktree_path": "/wt/login"]),
        thread("ask", "Écrire les tests", project: "p2", at: 50, run: "awaiting_input", ["pending_approvals": 1, "pending_request_kind": "approval"]),
        thread("wt-old", "First try", at: 40, ["branch": "fix/login", "worktree_path": "/wt/login"]),
        thread("side", "Side question", at: 99, ["is_side_chat": true]),
        thread("gone", "Archived", at: 98, ["archived_at_ms": 5]),
        thread("none", "  ", project: Project.noProjectId, at: 5),
    ]}

    @Test func suggestionsPutPinnedFirstThenTheLatest() throws {
        let d = try Self.directory(Self.sample)
        #expect(d.chats.map(\.id) == ["old-pin", "new", "ask", "wt-old", "none"])
        #expect(d.chats.last?.title == "Chat") // an empty title still has a name
        #expect(d.projects.map(\.name) == ["Fondation", "Café"])
    }

    @Test func filtersByStateAndProject() throws {
        let d = try Self.directory(Self.sample)
        #expect(d.chats(.recent, limit: 2).map(\.id) == ["new", "ask"])
        #expect(d.chats(.pinned).map(\.id) == ["old-pin"])
        #expect(d.chats(.working).map(\.id) == ["new"])
        #expect(d.chats(.needsYou).map(\.id) == ["ask"])
        #expect(d.chats(.recent, projectId: "p2").map(\.id) == ["ask"])
        #expect(d.chats(.recent, projectId: "unknown").isEmpty)
        #expect(d.chats(.recent, limit: -1).isEmpty)
    }

    @Test func searchReadsTitleProjectAndBranchWithoutAccents() throws {
        let d = try Self.directory(Self.sample)
        #expect(d.chats(matching: "ecrire TESTS").map(\.id) == ["ask"])
        #expect(d.chats(matching: "cafe").map(\.id) == ["ask"])
        #expect(d.chats(matching: "login fix/").map(\.id) == ["new", "wt-old"])
        #expect(d.chats(matching: "login nothing").isEmpty)
        #expect(d.chats(matching: "   ").isEmpty)
        #expect(d.projects(matching: "café").map(\.id) == ["p2"])
    }

    @Test func aChatThatLeftIsMissingNotReplaced() throws {
        let d = try Self.directory(Self.sample)
        #expect(d.chats(ids: ["ask", "deleted", "new"]).map(\.id) == ["ask", "new"])
    }

    /// A shortcut set on a chat still opens it once the chat settled and left the active list.
    @MainActor
    @Test func aChosenChatThatSettledIsReadByItself() async throws {
        let d = try Self.directory(Self.sample)
        let settled = try JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject:
            Self.thread("settled", "Old plan", project: "p2", at: 3, ["settled_at_ms": 4])))
        var asked: [String] = []
        let found = try await ShortcutDirectory.chosenChats(["settled", "ask", "deleted"], saved: d) { id in
            asked.append(id)
            guard id == "settled" else { throw ShortcutFailure.chatGone }
            return settled
        }
        #expect(found.map(\.id) == ["settled", "ask"])
        #expect(found.first?.projectName == "Café")
        #expect(asked == ["settled", "deleted"]) // the saved chat did not wait for the Mac
        await #expect(throws: ShortcutFailure.unreachable) {
            _ = try await ShortcutDirectory.chosenChats(["settled"], saved: d) { _ in throw ShortcutFailure.unreachable }
        }
    }

    /// New Chat with a project and an agent opens at once while the Mac sleeps.
    @MainActor
    @Test func aChosenProjectDoesNotWaitForTheMac() async throws {
        let d = try Self.directory(Self.sample)
        var loads = 0
        func load() async throws -> [ShortcutDirectory.Item] { loads += 1; return d.projects + [.init(id: "p9", name: "New")] }
        #expect(try await ShortcutDirectory.chosenItems(["p2"], saved: d.projects, load: load).map(\.id) == ["p2"])
        #expect(loads == 0)
        #expect(try await ShortcutDirectory.chosenItems(["p9"], saved: d.projects, load: load).map(\.id) == ["p9"])
        #expect(try await ShortcutDirectory.chosenItems(["p2"], saved: nil, load: load).map(\.id) == ["p2"])
        #expect(loads == 2)
    }

    @Test func aWorktreeOpensItsNewestChat() throws {
        let d = try Self.directory(Self.sample)
        #expect(d.worktrees == [.init(id: "/wt/login", name: "fix/login", detail: "Fondation")])
        #expect(d.newestChat(inWorktree: "/wt/login")?.id == "new")
        #expect(d.newestChat(inWorktree: "/wt/other") == nil)
    }

    @Test func theSavedCopyBelongsToItsMac() throws {
        let defaults = UserDefaults(suiteName: "ShortcutDirectoryTests.\(UUID().uuidString)")!
        let d = try Self.directory(Self.sample)
        d.save(defaults)
        #expect(ShortcutDirectory.saved(for: Self.base, defaults) == d)
        #expect(ShortcutDirectory.saved(for: URL(string: "http://127.0.0.1:52002")!, defaults) == nil)
    }

    // MARK: Requests

    @Test func onlyOpenApprovalsAreOffered() throws {
        let items = [
            ThreadStatusLineTests.item("a", ordinal: 1, ["type": "approval_request", "request_id": "r1", "title": "Run a command",
                                                         "command": "ls", "decision": "approve_once"]),
            ThreadStatusLineTests.item("b", ordinal: 2, ["type": "approval_request", "request_id": "r2", "title": "Run a command",
                                                         "command": "rm -rf build"]),
            ThreadStatusLineTests.item("c", ordinal: 3, ["type": "approval_request", "request_id": "r3", "title": "Run a command",
                                                         "command": "git status"]),
        ]
        let open = ShortcutRequest.open(in: items, threadId: "t1", chatTitle: "Fix tests")
        #expect(open.map(\.requestId) == ["r2", "r3"])
        #expect(open.first?.target == "rm -rf build")
        #expect(open.first?.spokenSummary.contains("rm -rf build") == true)
        #expect(open.first?.risk == "Can't be undone")
    }

    @Test func aRequestIdNamesItsChatAndItself() {
        let r = ShortcutRequest(threadId: "t1", requestId: "r|2", chatTitle: "", headline: "Run a command", target: nil, risk: nil)
        #expect(ShortcutRequest.split(r.id)?.threadId == "t1")
        #expect(ShortcutRequest.split(r.id)?.requestId == "r|2")
        #expect(ShortcutRequest.split("t1") == nil)
        #expect(ShortcutRequest.split("|r1") == nil)
    }

    // MARK: Errors

    @Test func aMacThatDoesNotAnswerIsAnError() {
        #expect(ShortcutFailure.of(status: 200) == nil)
        #expect(ShortcutFailure.of(status: nil) == .unreachable)
        #expect(ShortcutFailure.of(status: 503) == .unreachable)
        #expect(ShortcutFailure.of(status: 401) == .removed)
        #expect(ShortcutFailure.of(status: 404) == .chatGone)
    }

    @Test func onlyAConfirmedAnswerIsASuccess() {
        #expect(ShortcutFailure.of(.confirmed) == nil)
        #expect(ShortcutFailure.of(.alreadyAnswered) == .requestClosed)
        #expect(ShortcutFailure.of(.retry) == .answerUnconfirmed)
        #expect(ShortcutFailure.of(.refused) != nil)
    }

    @Test func everyFailureHasItsOwnWords() {
        let all: [ShortcutFailure] = [.unreachable, .signedOut, .notPaired, .removed, .savedForLater, .refused("no."), .requestClosed,
                                      .answerUnconfirmed, .notConfirmedByOwner, .dictationOff, .dictationBusy, .emptyMessage, .chatGone, .noProject]
        let words = all.map { String(localized: $0.localizedStringResource) }
        #expect(Set(words).count == all.count)
        #expect(words.allSatisfy { !$0.isEmpty && !$0.contains("!") })
    }
}
