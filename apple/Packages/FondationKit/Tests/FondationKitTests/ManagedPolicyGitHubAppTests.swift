import Foundation
import Testing
@testable import FondationKit

/// Résumé de politique et état de l'app GitHub tels que fondationd les publie.
@MainActor
struct ManagedPolicyGitHubAppTests {
    private let policyJSON = #"""
    {"managed":true,"organization":"Acme","lockedSettings":["agentBrowserAccess","defaultRuntimeMode"],
     "limits":{"maxRuntimeMode":"auto-accept-edits","webhookTasks":false,"providers":{"allowedDrivers":["claude"]}},
     "source":"file",
     "messages":{"maxRuntimeMode":"Acme limits threads to Auto-accept edits.","webhookTasks":"Acme's policy does not allow webhook tasks.","lockedSetting":"Managed by Acme."}}
    """#

    @Test func decodesSummaryAndAnswersDenials() throws {
        let model = ManagedPolicyModel()
        model.summary = try JSONDecoder().decode(ManagedPolicySummary.self, from: Data(policyJSON.utf8))
        #expect(model.organization == "Acme")
        #expect(model.summary?.allowedDrivers == ["claude"])
        #expect(model.denial("webhookTasks") == "Acme's policy does not allow webhook tasks.")
        #expect(model.denial("previewTunnel") == nil)
        #expect(model.runtimeDenial("full_access") == "Acme limits threads to Auto-accept edits.")
        #expect(model.runtimeDenial("auto_accept_edits") == nil)
        #expect(model.runtimeDenial("supervised") == nil)
        #expect(model.locked("project.p1.agentBrowserAccess"))
        #expect(!model.locked("autoPullDefault"))
        #expect(model.lockedReason("agentBrowserAccess") == "Managed by Acme.")
    }

    @Test func noPolicyChangesNothing() throws {
        let model = ManagedPolicyModel()
        model.summary = try JSONDecoder().decode(ManagedPolicySummary.self, from: Data(#"{"managed":false}"#.utf8))
        #expect(model.organization == nil)
        #expect(model.denial("webhookTasks") == nil)
        #expect(model.runtimeDenial("full_access") == nil)
        #expect(!model.locked("agentBrowserAccess"))
    }

    @Test func invalidPolicyShowsTheReason() throws {
        let model = ManagedPolicyModel()
        model.summary = try JSONDecoder().decode(ManagedPolicySummary.self, from: Data(#"{"managed":true,"invalid":true,"error":"Fondation cannot use the managed policy at /x: bad."}"#.utf8))
        #expect(model.denial("webhookTasks") == "Fondation cannot use the managed policy at /x: bad.")
    }

    @Test func gitHubRowValueMatchesT3() throws {
        let model = GitHubAppModel()
        #expect(model.rowValue == "Sign in")
        model.starting = true
        #expect(model.rowValue == "Starting…")
        model.starting = false
        model.prompt = try JSONDecoder().decode(GitHubSignInPrompt.self, from: Data(#"{"userCode":"ABCD-1234","verificationUri":"https://github.com/login/device","expiresAt":1}"#.utf8))
        #expect(model.rowValue == "Enter ABCD-1234")
        let status = #"""
        {"configured":true,"configSource":"file","appName":"Fondation for GitHub","slug":"fondation-for-github","clientId":"Iv23x",
         "host":"github.com","installUrl":"https://github.com/apps/fondation-for-github/installations/new",
         "revokeUrl":"https://github.com/settings/apps/authorizations","verificationUri":"https://github.com/login/device",
         "guidePath":"docs/github-app.md","signedIn":true,"login":"octo","accessTokenExpiresAt":null,"pending":null,"lastFailure":null,
         "fallback":{"kind":"gh","detail":"GitHub CLI login"}}
        """#
        model.status = try JSONDecoder().decode(GitHubAppStatus.self, from: Data(status.utf8))
        #expect(model.rowValue == "Signed in")
        #expect(model.status?.installUrl == "https://github.com/apps/fondation-for-github/installations/new")
    }
}
