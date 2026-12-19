import XCTest
@testable import FondationKit

/// Réponse de GET /api/memory (memory_backup/mod.rs, status_json) décodée telle que le démon l'envoie.
@MainActor
final class ConversationMemoryTests: XCTestCase {
    static let sample = """
    {"config":{"enabled":true,"remoteUrl":"https://github.com/me/fondation-memory.git","repoFullName":"me/fondation-memory",
     "webUrl":"https://github.com/me/fondation-memory","visibilityChecked":true,"branch":"main","intervalMinutes":5,
     "includeJson":false,"excludeSensitiveConnectors":true,"excludedProjects":[],"excludedThreads":["t_1"],
     "agentMemory":true,"injectMemory":false},
     "state":{"lastSyncMs":1765706400000,"lastPushMs":1765706400000,"lastAttemptMs":1765706400000,"lastCommit":"abc",
      "lastError":null,"offline":false,"pendingCommits":0,"threadsInBackup":3,"lastBackupThreads":1,"importedExistingAtMs":null},
     "dirtyThreads":0,"repoReady":true,"localPath":"/tmp/x","defaultRepoName":"fondation-memory",
     "github":{"signedIn":true,"login":"me","fallback":{"kind":"gh"}},
     "accessLog":[{"atMs":1765706400000,"threadId":"t_2","tool":"memory_search","detail":"zstd","results":2}]}
    """

    func testDecodesDaemonStatus() throws {
        let s = try JSONDecoder().decode(MemoryBackupStatus.self, from: Data(Self.sample.utf8))
        XCTAssertEqual(s.config.repoFullName, "me/fondation-memory")
        XCTAssertEqual(s.config.intervalMinutes, 5)
        XCTAssertFalse(s.config.injectMemory)
        XCTAssertEqual(s.state.threadsInBackup, 3)
        XCTAssertEqual(s.accessLog.first?.tool, "memory_search")
        XCTAssertEqual(s.github.login, "me")
    }

    func testStatusLineAndExclusions() throws {
        let m = ConversationMemoryModel()
        XCTAssertEqual(m.statusLine, "Loading…")
        var s = try JSONDecoder().decode(MemoryBackupStatus.self, from: Data(Self.sample.utf8))
        m.status = s
        XCTAssertTrue(m.statusLine.hasPrefix("Backed up"))
        XCTAssertEqual(m.statusTone, .ok)
        XCTAssertTrue(m.isThreadExcluded("t_1"))
        XCTAssertFalse(m.isThreadExcluded("t_2"))
        s.state.offline = true
        s.state.pendingCommits = 2
        m.status = s
        XCTAssertEqual(m.statusLine, "2 commits waiting for the network")
        XCTAssertEqual(m.statusTone, .pending)
        s.config.enabled = false
        m.status = s
        XCTAssertEqual(m.statusLine, "Not set up")
    }
}
