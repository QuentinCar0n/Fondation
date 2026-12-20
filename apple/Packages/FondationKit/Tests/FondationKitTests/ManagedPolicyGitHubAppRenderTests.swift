import Foundation
import SwiftUI
import Testing
@testable import FondationKit

/// Captures des vues partagées (carte GitHub App, note de politique) dans les 3 thèmes.
/// Ne s'exécute que si FONDATION_RENDER_DIR est posé (preuves), sinon ne fait rien.
@MainActor
struct ManagedPolicyGitHubAppRenderTests {
    private func status(configured: Bool, signedIn: Bool) throws -> GitHubAppStatus {
        let json = """
        {"configured":\(configured),"configSource":"file","appName":"Fondation for GitHub","slug":"fondation-for-github","clientId":"Iv23liDEMO",
         "host":"github.com","installUrl":\(configured ? "\"https://github.com/apps/fondation-for-github/installations/new\"" : "null"),
         "revokeUrl":"https://github.com/settings/apps/authorizations","verificationUri":"https://github.com/login/device",
         "signedIn":\(signedIn),"login":\(signedIn ? "\"octo-demo\"" : "null"),"pending":null,"lastFailure":null,
         "fallback":{"kind":"gh","detail":"GitHub CLI login"}}
        """
        return try JSONDecoder().decode(GitHubAppStatus.self, from: Data(json.utf8))
    }

    @Test func renderCardsAndNotes() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] else { return }
        let policy = ManagedPolicyModel.shared
        policy.summary = try JSONDecoder().decode(ManagedPolicySummary.self, from: Data(#"""
        {"managed":true,"organization":"Acme","lockedSettings":["defaultRuntimeMode"],"limits":{"maxRuntimeMode":"full-access","webhookTasks":false},
         "messages":{"maxRuntimeMode":"Acme limits threads to Full access.","webhookTasks":"Acme's policy does not allow webhook tasks.",
         "worktreeLayoutCommands":"Acme's policy does not allow project worktree layout commands.",
         "browserCookieImport":"Acme's policy does not allow importing browser cookies.",
         "previewTunnel":"Acme's policy does not allow opening this machine's local servers on other devices."}}
        """#.utf8))
        let base = URL(string: "http://127.0.0.1:9")!
        let states: [(String, GitHubAppModel)] = try [
            ("not-configured", { let m = GitHubAppModel(); m.status = try status(configured: false, signedIn: false); return m }()),
            ("code", { let m = GitHubAppModel(); m.status = try status(configured: true, signedIn: false)
                m.prompt = GitHubSignInPrompt(userCode: "WDJB-MJHT", verificationUri: "https://github.com/login/device", expiresAt: 0); return m }()),
            ("signed-in", { let m = GitHubAppModel(); m.status = try status(configured: true, signedIn: true); return m }()),
        ]
        for theme in FondationThemeID.allCases {
            FondationThemeStore.shared.theme = theme
            for dark in [true, false] {
                let scheme: ColorScheme = dark ? .dark : .light
                let view = VStack(alignment: .leading, spacing: 14) {
                    ForEach(states, id: \.0) { _, m in GitHubAppSignInCard(model: m, baseURL: base) }
                    Text("Managed policy").font(.system(size: 13, weight: .semibold)).foregroundStyle(FStyle.textStrong(scheme))
                    ManagedLockBadge(organization: "Acme")
                    ForEach(["maxRuntimeMode", "webhookTasks", "worktreeLayoutCommands", "browserCookieImport", "previewTunnel"], id: \.self) { k in
                        ManagedPolicyNote(k, base: base)
                    }
                }
                .padding(24)
                .frame(width: 560)
                .background(FStyle.canvas(scheme))
                .environment(\.colorScheme, scheme)
                let r = ImageRenderer(content: view)
                r.scale = 2
                guard let img = r.cgImage else { continue }
                let url = URL(fileURLWithPath: dir).appendingPathComponent("components-\(theme.rawValue)-\(dark ? "dark" : "light").png")
                let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
                CGImageDestinationAddImage(dest, img, nil)
                CGImageDestinationFinalize(dest)
            }
        }
        FondationThemeStore.shared.theme = .fondation
    }
}
