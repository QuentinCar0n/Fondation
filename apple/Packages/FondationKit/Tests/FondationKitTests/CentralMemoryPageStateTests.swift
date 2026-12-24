import Foundation
import Testing
@testable import FondationKit

/// What the Memory page and the Memory row of Settings say (#15).
@MainActor
@Suite(.serialized)
struct CentralMemoryPageStateTests {
    typealias Page = CentralMemoryPageTests

    @Test func theEditorGetsTheReasonOfARefusal() async {
        let (base, _) = Page.daemon { method, _ in
            method == "GET" ? (200, Page.list()) : (400, #"{"error":"This looks like a password or a key, so it was not saved."}"#)
        }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        #expect(await m.add(text: "a line", scope: "user") == "This looks like a password or a key, so it was not saved.")
        guard let first = m.memories.first else { Issue.record("no list"); return }
        #expect(await m.edit(first, text: "a line") == "This looks like a password or a key, so it was not saved.")
        #expect(m.error == nil, "the editor shows it, not the page behind")
    }

    @Test func aSavedMemoryGivesNoReason() async {
        let (base, daemon) = Page.daemon { _, _ in (200, Page.list()) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        #expect(await m.add(text: " A new line ", scope: "user") == nil)
        #expect(daemon.requests.contains("POST /api/memories"))
    }

    @Test func eachFailureHasItsOwnReason() async {
        for (answer, problem) in [((404, ""), CentralMemoryModel.Problem.outdated),
                                  ((403, #"{"error":"x","code":"scope_required"}"#), .limited),
                                  ((503, #"{"error":"The memory store could not open."}"#), .failed("The memory store could not open."))] {
            let (base, _) = Page.daemon { _, _ in answer }
            let m = CentralMemoryModel(session: MemoryStub.session)
            await m.load(base)
            #expect(m.problem == problem)
            #expect(m.rowValue == nil)
        }
        let (asleep, _) = Page.daemon { _, _ in nil }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(asleep)
        await m.refresh()
        #expect(m.problem == .unreachable, "a second try does not turn into an empty list")
        #expect(!m.loaded)
    }

    @Test func aListAlreadyThereStaysWhenTheMacStopsAnswering() async {
        let up = Flag()
        let (base, _) = Page.daemon { _, _ in up.on ? (200, Page.list()) : nil }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        up.on = false
        await m.refresh()
        #expect(m.memories.count == 1)
        #expect(m.problem == nil)
        #expect(m.error == "Your Mac cannot be reached.")
        up.on = true
        await m.refresh()
        #expect(m.error == nil)
    }

    @Test func eachMemorySaysWhereItComesFrom() throws {
        let m = CentralMemoryModel(session: MemoryStub.session)
        m.apply(try Self.object(Page.list(more: #","names":{"thread:t1":"Release notes","agent:b1":"Karla"}"#)))
        #expect(m.sourceLabel("user") == "Added by you")
        #expect(m.sourceLabel("import:claude-md") == "Imported from CLAUDE.md")
        #expect(m.sourceLabel("t1") == "From Release notes")
        #expect(m.sourceLabel("t2") == "Saved by an agent")
        #expect(m.scopeLabel("agent:b1") == "Bot · Karla")
        #expect(m.scopeLabel("thread:t1") == "Chat · Release notes")
        #expect(m.chat(of: CentralMemory(id: "a", scope: "user", text: "t", source: "t1")) == "t1")
        #expect(m.chat(of: CentralMemory(id: "a", scope: "user", text: "t", source: "t2")) == nil)
    }

    @Test func settingsSayWhatWaits() async {
        let (base, _) = Page.daemon { _, _ in
            (200, #"{"memories":[],"counts":{"active":4,"pending":3},"config":{"inject":true,"budgetTokens":1500,"extract":true}}"#)
        }
        let m = CentralMemoryModel(session: MemoryStub.session)
        #expect(m.rowValue == nil)
        await m.loadSummary(base)
        #expect(m.rowValue == "3 to review")
        #expect(!m.loaded, "the page still loads its lists")
        m.pendingCount = 0
        #expect(m.rowValue == "On")
        m.config = CentralMemoryConfig(inject: false, extract: false)
        #expect(m.rowValue == "Off")
    }

    @Test func moreThanOnePageCanBeShown() async {
        let rows = (0..<CentralMemoryModel.page).map { #"{"id":"m\#($0)","scope":"user","text":"t","validFrom":1}"# }.joined(separator: ",")
        let (base, daemon) = Page.daemon { _, _ in (200, Page.list(rows)) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        #expect(m.hasMore)
        await m.showMore()
        #expect(!m.hasMore)
        #expect(daemon.requests.contains("GET /api/memories?status=active&limit=600"))
    }

    @Test func anOpenPageReadsItsListsAgainWhenTheMacSaysTheyChanged() async throws {
        let waiting = #"{"id":"p1","scope":"user","text":"Prefers tea.","status":"pending","source":"t1","validFrom":1}"#
        let later = Flag()
        later.on = false
        let (base, daemon) = Page.daemon { _, path in (200, Page.list(path.contains("status=pending") && later.on ? waiting : "")) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        let page = Task { await m.follow(base) }
        try await until { m.loaded }
        #expect(m.pending.isEmpty)
        later.on = true
        m.changed(on: URL(string: "http://another.test")!, ["pending": 9])
        #expect(m.pendingCount == 0, "another Mac")
        m.changed(on: base, ["type": "memories.updated", "active": 1, "pending": 1])
        #expect(m.pendingCount == 1)
        try await until { m.pending.map(\.id) == ["p1"] }
        page.cancel()
        await page.value
        let asked = daemon.requests.count
        m.changed(on: base, ["pending": 2])
        #expect(m.pendingCount == 2, "the Settings row still follows")
        try await Task.sleep(for: .milliseconds(200))
        #expect(daemon.requests.count == asked, "a closed page asks for nothing")
    }

    @Test func thePageHearsTheEventOfItsMac() async throws {
        let (base, _) = Page.daemon { _, _ in (200, Page.list()) }
        let shared = CentralMemoryModel.shared
        let store = FondationStoreViewModel(baseURL: base)
        await shared.loadSummary(base)
        shared.apply(["counts": .object(["active": .number(1), "pending": .number(0)])])
        let line = #"{"payload":{"frame":"event_delta","seq":0,"event":{"type":"memories.updated","active":3,"pending":2}}}"#
        await store.applyWireFrame(try #require(DecodedWireFrame.decode(Data(line.utf8))))
        #expect(shared.pendingCount == 2)
        #expect(shared.rowValue == "2 to review")
    }

    @Test func aPastMemorySaysWhatReplacedItAndComesBack() async {
        let old = #"{"id":"o1","scope":"user","text":"Lives in Lyon.","validFrom":1,"validTo":5,"supersededBy":"m1"}"#
        let (base, daemon) = Page.daemon { _, path in
            path.contains("closed=true") ? (200, Page.list(old, more: #","newer":{"o1":"Lives in Nantes."}"#)) : (200, Page.list())
        }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        #expect(m.past.map(\.id) == ["o1"])
        #expect(m.newer["o1"] == "Lives in Nantes.")
        await m.useAgain(m.past[0])
        #expect(daemon.requests.contains("POST /api/memories/o1/approve"))
    }

    @Test func anOlderMacHasNoPastMemories() async {
        let (base, _) = Page.daemon { _, _ in (200, Page.list()) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        #expect(m.past.isEmpty)
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }

    @Test func learningThatCannotRunIsSaid() throws {
        let m = CentralMemoryModel(session: MemoryStub.session)
        m.apply(try Self.object(Page.list(more: #","learning":{"failedAt":1,"reason":"The account is at its limit."}"#)))
        #expect(m.learningProblem == "The account is at its limit.")
        m.apply(try Self.object(Page.list(more: #","learning":null"#)))
        #expect(m.learningProblem == nil)
    }

    @Test func aModelThatIsNotLoadedIsNotOn() {
        #expect(CentralMemoryModelPhase.downloaded.line(totalBytes: 1) == "Loading the meaning model…")
        #expect(CentralMemoryModelPhase.ready.line(totalBytes: 1).contains("is on"))
    }

    @Test func anImportSaysWhatItLeftOut() {
        let r = CentralMemoryModel.report(["added": .number(12), "refused": .number(2), "skipped": .number(3), "closed": .number(0)])
        #expect(r.leftOut == "2 refused · 3 left out")
        #expect(CentralMemoryModel.report(["added": .number(12)]).leftOut == nil)
    }

    @Test func everythingOfAProjectIsForgottenAtOnce() async {
        let (base, daemon) = Page.daemon { _, _ in (200, Page.list()) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        await m.forget(scope: "project:p&1")
        #expect(daemon.requests.contains("DELETE /api/memories?scope=project%3Ap%261"))
    }

    @Test func theExportIsWhatTheDaemonGives() async {
        let (base, _) = Page.daemon { _, path in (200, path == "/api/memories/export" ? #"{"version":1,"memories":[]}"# : Page.list()) }
        let m = CentralMemoryModel(session: MemoryStub.session)
        await m.load(base)
        #expect(await m.export() == Data(#"{"version":1,"memories":[]}"#.utf8))
    }

    static func object(_ json: String) throws -> [String: AnyCodableValue] {
        try JSONDecoder().decode([String: AnyCodableValue].self, from: Data(json.utf8))
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        var on: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }
}
