import XCTest
import SwiftUI
@testable import FondationKit

/// Réponses de /api/memories (crates/fondation-remote/src/memory_backup/central/api.rs) décodées
/// telles que le démon les envoie.
@MainActor
final class CentralMemoryTests: XCTestCase {
    static let list = """
    {"memories":[
      {"id":"m1","scope":"user","kind":"semantic","text":"Prefers French answers","subject":"language","source":"user",
       "status":"active","validFrom":1765706400000,"validTo":null,"supersededBy":null,"pinned":true,"confidence":1.0,
       "sensitivity":"normal","createdAt":1765706400000,"updatedAt":1765706400000,"lastUsedAt":null,"useCount":3},
      {"id":"m2","scope":"project:p1","kind":"procedural","text":"Run cargo test before commit","subject":"tests","source":"extraction",
       "status":"active","validFrom":1765706500000,"validTo":null,"supersededBy":null,"pinned":false,"confidence":0.8,
       "sensitivity":"normal","createdAt":1765706500000,"updatedAt":1765706500000,"lastUsedAt":null,"useCount":0},
      {"id":"m3","scope":"agent:b1","kind":"semantic","text":"Bot speaks briefly","subject":"","source":"mcp",
       "status":"active","validFrom":1,"validTo":null,"supersededBy":null,"pinned":false,"confidence":0.8,
       "sensitivity":"normal","createdAt":1,"updatedAt":1,"lastUsedAt":null,"useCount":0}],
     "counts":{"active":3,"pending":2},
     "projects":{"p1":"Fondation"},
     "model":{"phase":{"state":"downloading","done":50,"total":200},"totalBytes":118346824},
     "config":{"inject":true,"budgetTokens":1500,"extract":false}}
    """

    func testDecodesList() throws {
        let obj = try JSONDecoder().decode([String: AnyCodableValue].self, from: Data(Self.list.utf8))
        let m = CentralMemoryModel()
        m.apply(obj)
        XCTAssertEqual(m.memories.count, 3)
        XCTAssertEqual(m.activeCount, 3)
        XCTAssertEqual(m.pendingCount, 2)
        XCTAssertEqual(m.config, CentralMemoryConfig(inject: true, budgetTokens: 1500, extract: false))
        XCTAssertEqual(m.phase, .downloading(done: 50, total: 200))
        XCTAssertEqual(m.phase.progress, 0.25)
        XCTAssertFalse(m.phase.canDownload)
        XCTAssertEqual(m.modelBytes, 118_346_824)
        XCTAssertTrue(m.memories[0].pinned)
        XCTAssertFalse(m.memories[0].isHistory)
    }

    func testGroupsUserFirstThenProjects() throws {
        let obj = try JSONDecoder().decode([String: AnyCodableValue].self, from: Data(Self.list.utf8))
        let m = CentralMemoryModel()
        m.apply(obj)
        XCTAssertEqual(m.grouped.map(\.scope), ["user", "project:p1", "agent:b1"])
        XCTAssertEqual(m.scopeLabel("user"), "You")
        XCTAssertEqual(m.scopeLabel("project:p1"), "Project · Fondation")
        XCTAssertEqual(m.scopeLabel("project:zz"), "Removed project")
        XCTAssertEqual(m.scopeLabel("thread:t1"), "One chat")
        XCTAssertEqual(m.sourceLabel("user"), "Added by you")
        XCTAssertEqual(m.sourceLabel("mcp"), "Saved by an agent")
    }

    func testModelPhases() {
        XCTAssertEqual(CentralMemoryModelPhase(.object(["state": .string("ready")])), .ready)
        XCTAssertEqual(CentralMemoryModelPhase(nil), .missing)
        let failed = CentralMemoryModelPhase(.object(["state": .string("failed"), "error": .string("offline")]))
        XCTAssertEqual(failed, .failed("offline"))
        XCTAssertTrue(failed.canDownload)
        XCTAssertTrue(CentralMemoryModelPhase.missing.line(totalBytes: 118_346_824).contains("118 MB"))
    }

    func testImportReport() {
        let r = CentralMemoryModel.report([
            "byOrigin": .object(["claude-memory": .number(4), "agents-md": .number(2)]),
            "added": .number(0), "already": .number(7), "refused": .number(1),
        ])
        XCTAssertEqual(r.total, 6)
        XCTAssertEqual(r.already, 7)
        XCTAssertEqual(CentralMemoryImportPreview.origin("claude-memory"), "Claude Code memory")
    }

    /// The optional fields of a pending correction and of a hidden memory; both absent on an older daemon.
    func testReplacesAndHidden() throws {
        let json = #"[{"id":"old","scope":"user","text":"The office is in Paris","validFrom":1},{"id":"h1","scope":"user","text":"Unused","validFrom":1,"hiddenAt":1766500000000,"validTo":null},{"id":"h2","scope":"user","text":"Closed","validFrom":1,"hiddenAt":5,"validTo":9}]"#
        let list = try JSONDecoder().decode([CentralMemory].self, from: Data(json.utf8))
        let m = CentralMemoryModel()
        m.applyHistory(list)
        XCTAssertEqual(m.hidden.map(\.id), ["h1"], "a replaced memory is history, not hidden")
        XCTAssertNil(list[0].hiddenAt)
        XCTAssertTrue(CentralMemoryHistorySheet.when(list[1]).hasPrefix("Hidden since "))
        XCTAssertTrue(CentralMemoryHistorySheet.when(list[0]).hasPrefix("Since "))
        let fix = try JSONDecoder().decode(CentralMemory.self, from: Data(#"{"id":"p","scope":"user","text":"The office is in Lyon","status":"pending","replaces":"old"}"#.utf8))
        XCTAssertEqual(m.replacedText(fix), "The office is in Paris")
        XCTAssertNil(m.replacedText(list[0]))
        XCTAssertNil(m.replacedText(CentralMemory(id: "q", scope: "user", text: "t", replaces: "gone")))
    }

    /// Captures de la section Memories (liste et Pending), largeur Mac et iPhone, clair et sombre.
    /// Ne s'exécute que si FONDATION_RENDER_DIR est posé (preuves).
    func testRenderSection() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] else { return }
        let obj = try JSONDecoder().decode([String: AnyCodableValue].self, from: Data(Self.list.utf8))
        let list = CentralMemoryModel()
        list.apply(obj)
        list.loaded = true
        let pending = CentralMemoryModel()
        pending.apply(obj)
        pending.loaded = true
        pending.tab = .pending
        pending.pending = [CentralMemory(id: "p1", scope: "project:p1", text: "The daemon listens on port 50338", source: "extraction", status: "pending"),
                           CentralMemory(id: "p2", scope: "user", text: "The office is in Lyon", source: "extraction", status: "pending", replaces: "old")]
        pending.applyHistory([CentralMemory(id: "old", scope: "user", text: "The office is in Paris")])
        list.applyHistory([CentralMemory(id: "h1", scope: "user", text: "The demo is on Friday", source: "extraction", hiddenAt: 1_766_500_000_000)])
        list.past = [CentralMemory(id: "o1", scope: "user", text: "The office is in Paris", validTo: 2), CentralMemory(id: "o2", scope: "user", text: "The demo is on Monday", validTo: 1)]
        pending.importPreview = CentralMemoryImportPreview(byOrigin: ["claude-memory": 4, "agents-md": 2], added: 0, already: 7, refused: 0)
        let base = URL(string: "http://127.0.0.1:9")!
        for dark in [true, false] {
            let scheme: ColorScheme = dark ? .dark : .light
            for (name, model, width, compact) in [("mac-list", list, 720.0, false), ("mac-pending", pending, 720.0, false),
                                                  ("ios-list", list, 393.0, true), ("ios-pending", pending, 393.0, true)] {
                let view = CentralMemorySection(model: model, baseURL: base, projects: [], compact: compact)
                    .padding(compact ? 16 : 28)
                    .frame(width: width)
                    .background(FStyle.canvas(scheme))
                    .environment(\.colorScheme, scheme)
                let r = ImageRenderer(content: view)
                r.scale = 2
                guard let img = r.cgImage else { continue }
                let url = URL(fileURLWithPath: dir).appendingPathComponent("central-memory-\(name)-\(dark ? "dark" : "light").png")
                let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
                CGImageDestinationAddImage(dest, img, nil)
                CGImageDestinationFinalize(dest)
            }
        }
    }
}
