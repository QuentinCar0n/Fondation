import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// Captures de la page Memory (connectée, et choix du dépôt) dans les 3 thèmes, en largeur Mac et iPhone.
/// Ne s'exécute que si FONDATION_RENDER_DIR est posé (preuves), sinon ne fait rien.
@MainActor
struct ConversationMemoryRenderTests {
    private func projects() throws -> [Project] {
        try JSONDecoder().decode([Project].self, from: Data(#"""
        [{"id":"p1","name":"Fondation Ultra","monogram":"FU","root_path":"/x","default_branch":"main","default_runtime_mode":"auto","default_provider_instance_id":"replay","default_model_id":null,"setup_script":null,"auto_pull":false,"updated_at_ms":0},
         {"id":"p2","name":"Augura Health","monogram":"AH","root_path":"/y","default_branch":"main","default_runtime_mode":"auto","default_provider_instance_id":"replay","default_model_id":null,"setup_script":null,"auto_pull":false,"updated_at_ms":0}]
        """#.utf8))
    }

    private func status(enabled: Bool) throws -> MemoryBackupStatus {
        let now = Int64(Date().timeIntervalSince1970 * 1000) - 120_000
        let json = """
        {"config":{"enabled":\(enabled),"remoteUrl":"\(enabled ? "https://github.com/octo-demo/fondation-memory.git" : "")","repoFullName":\(enabled ? "\"octo-demo/fondation-memory\"" : "null"),
         "webUrl":null,"visibilityChecked":true,"branch":"main","intervalMinutes":5,"includeJson":false,"excludeSensitiveConnectors":true,
         "excludedProjects":["p2"],"excludedThreads":["t_x"],"agentMemory":true,"injectMemory":false},
         "state":{"lastSyncMs":\(now),"lastPushMs":\(enabled ? "\(now)" : "null"),"lastAttemptMs":\(now),"lastCommit":"299ea52","lastError":null,"offline":false,
          "pendingCommits":0,"threadsInBackup":148,"lastBackupThreads":1,"importedExistingAtMs":\(now)},
         "dirtyThreads":0,"repoReady":\(enabled),"localPath":"/tmp/repo","defaultRepoName":"fondation-memory",
         "github":{"signedIn":true,"login":"octo-demo"},
         "accessLog":[{"atMs":\(now),"threadId":"t_2","tool":"memory_search","detail":"zstd event log","results":3},
                      {"atMs":\(now - 600_000),"threadId":"t_3","tool":"memory_get","detail":"threads/fondation-ultra/2026-12/2026-12-14-event-log-compression-tdemo.md","results":1},
                      {"atMs":\(now - 900_000),"threadId":"t_3","tool":"inject_memory","detail":"MEMORY.md of Fondation Ultra","results":1}]}
        """
        return try JSONDecoder().decode(MemoryBackupStatus.self, from: Data(json.utf8))
    }

    @Test func renderMemoryPage() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] else { return }
        let base = URL(string: "http://127.0.0.1:9")!
        let connected = ConversationMemoryModel()
        connected.status = try status(enabled: true)
        connected.memoryProjectId = "p1"
        connected.memoryPath = "projects/fondation-ultra/MEMORY.md"
        connected.memoryText = "- Event log: SQLite + zstd level 3\n- Daemon port 50338, helper in /Applications/Fondation.app\n- Simulators: reuse iPhone, iPad, iPhone Duo, Apple Watch"
        let picker = ConversationMemoryModel()
        picker.status = try status(enabled: false)
        picker.reposLoaded = true
        picker.repos = [
            MemoryRepo(fullName: "octo-demo/fondation-memory", private: true, webUrl: nil),
            MemoryRepo(fullName: "octo-demo/notes", private: true, webUrl: nil),
            MemoryRepo(fullName: "octo-demo/dotfiles", private: false, webUrl: nil),
        ]
        picker.error = "This repository is public. Conversations can only be backed up to a private repository: make it private on GitHub or pick another one."
        let projects = try projects()
        for theme in FondationThemeID.allCases {
            FondationThemeStore.shared.theme = theme
            for dark in [true, false] {
                let scheme: ColorScheme = dark ? .dark : .light
                for (name, model, width, compact) in [("mac-connected", connected, 720.0, false), ("mac-choose-repo", picker, 720.0, false),
                                                      ("ios-connected", connected, 393.0, true), ("ios-choose-repo", picker, 393.0, true)] {
                    let view = ConversationMemorySettingsView(model: model, baseURL: base, projects: projects, compact: compact)
                        .padding(compact ? 16 : 28)
                        .frame(width: width)
                        .background(FStyle.canvas(scheme))
                        .environment(\.colorScheme, scheme)
                    let r = ImageRenderer(content: view)
                    r.scale = 2
                    guard let img = r.cgImage else { continue }
                    let url = URL(fileURLWithPath: dir).appendingPathComponent("memory-\(name)-\(theme.rawValue)-\(dark ? "dark" : "light").png")
                    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
                    CGImageDestinationAddImage(dest, img, nil)
                    CGImageDestinationFinalize(dest)
                }
            }
        }
        FondationThemeStore.shared.theme = .fondation
    }
}
