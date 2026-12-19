import Foundation
import Testing
@testable import FondationKit

/// `fondation://auth/...` links only sign in during a sign-in this app started, never over an
/// active session (login CSRF through a link in Mail, Safari or a thread's Markdown).
@Suite struct AccountPendingSignInTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let email = URL(string: "fondation://auth/email?token=tok_1")!
    let github = URL(string: "fondation://auth/github?code=code_1&state=n")!

    func pending(_ kind: AccountPendingSignIn.Kind, at: Date? = nil) -> AccountPendingSignIn {
        AccountPendingSignIn(kind: kind, createdAt: at ?? t0, nonce: "n")
    }

    @Test func noPendingSignInIgnoresTheLink() {
        #expect(AccountStore.authLinkAction(url: email, pending: nil, signedIn: false, now: t0) == .ignore)
        #expect(AccountStore.authLinkAction(url: github, pending: nil, signedIn: false, now: t0) == .ignore)
    }

    @Test func matchingPendingSignInProceeds() {
        #expect(AccountStore.authLinkAction(url: email, pending: pending(.email), signedIn: false, now: t0) == .verifyEmail("tok_1"))
        #expect(AccountStore.authLinkAction(url: github, pending: pending(.github), signedIn: false, now: t0) == .exchangeGitHub("code_1"))
    }

    /// Someone else's login code, from their own GitHub sign-in, arrives during this app's
    /// sign-in: without this attempt's nonce it is not exchanged.
    @Test func gitHubCodeNeedsThisAttemptsNonce() {
        let p = pending(.github)
        for raw in ["fondation://auth/github?code=code_1", "fondation://auth/github?code=code_1&state=other",
                    "fondation://auth/github?code=code_1&state="] {
            #expect(AccountStore.authLinkAction(url: URL(string: raw)!, pending: p, signedIn: false, now: t0) == .ignore)
        }
    }

    @Test func otherKindIsIgnored() {
        #expect(AccountStore.authLinkAction(url: email, pending: pending(.github), signedIn: false, now: t0) == .ignore)
        #expect(AccountStore.authLinkAction(url: github, pending: pending(.email), signedIn: false, now: t0) == .ignore)
        #expect(AccountStore.authLinkAction(url: github, pending: pending(.githubLink), signedIn: false, now: t0) == .ignore)
    }

    @Test func activeSessionIsNeverReplaced() {
        #expect(AccountStore.authLinkAction(url: email, pending: pending(.email), signedIn: true, now: t0) == .ignore)
        #expect(AccountStore.authLinkAction(url: github, pending: pending(.github), signedIn: true, now: t0) == .ignore)
    }

    @Test func expiry() {
        // Email: 30 min, GitHub: 10 min.
        #expect(AccountStore.authLinkAction(url: email, pending: pending(.email), signedIn: false,
                                            now: t0.addingTimeInterval(29 * 60)) == .verifyEmail("tok_1"))
        #expect(AccountStore.authLinkAction(url: email, pending: pending(.email), signedIn: false,
                                            now: t0.addingTimeInterval(31 * 60)) == .ignore)
        #expect(AccountStore.authLinkAction(url: github, pending: pending(.github), signedIn: false,
                                            now: t0.addingTimeInterval(11 * 60)) == .ignore)
        // A pending sign-in from the future (clock moved back) is not trusted.
        #expect(pending(.github, at: t0.addingTimeInterval(3600)).isExpired(now: t0))
    }

    @Test func linkResultNeedsAPendingLink() {
        let linked = URL(string: "fondation://auth/github?linked=1")!
        #expect(AccountStore.authLinkAction(url: linked, pending: pending(.githubLink), signedIn: true, now: t0) == .linked)
        #expect(AccountStore.authLinkAction(url: linked, pending: nil, signedIn: true, now: t0) == .ignore)
        let error = URL(string: "fondation://auth/github?error=expired")!
        #expect(AccountStore.authLinkAction(url: error, pending: pending(.github), signedIn: false, now: t0) == .gitHubError("expired"))
        #expect(AccountStore.authLinkAction(url: error, pending: nil, signedIn: false, now: t0) == .ignore)
    }

    @Test func otherURLsAreNotAuth() {
        #expect(AccountStore.authLinkAction(url: URL(string: "fondation://thread/thr_1")!, pending: nil, signedIn: false) == .notAuth)
        #expect(AccountStore.authLinkAction(url: URL(string: "https://example.com/auth/email?token=x")!, pending: nil, signedIn: false) == .notAuth)
    }

    @Test func persistsAcrossLaunchesAndClears() throws {
        let defaults = try #require(UserDefaults(suiteName: "AccountPendingSignInTests.\(UUID().uuidString)"))
        #expect(AccountPendingSignIn.current(defaults: defaults) == nil)
        AccountPendingSignIn.save(pending(.email, at: Date()), defaults: defaults)
        #expect(AccountPendingSignIn.current(defaults: defaults)?.kind == .email)
        AccountPendingSignIn.clear(defaults: defaults)
        #expect(AccountPendingSignIn.current(defaults: defaults) == nil)
        // An expired one is dropped when read.
        AccountPendingSignIn.save(pending(.github, at: Date().addingTimeInterval(-3600)), defaults: defaults)
        #expect(AccountPendingSignIn.current(defaults: defaults) == nil)
        #expect(defaults.data(forKey: AccountPendingSignIn.defaultsKey) == nil)
    }

    @Test func nonceIsRandom() {
        let a = AccountPendingSignIn.randomNonce(), b = AccountPendingSignIn.randomNonce()
        #expect(a.count == 64)
        #expect(a != b)
    }
}

/// Links in a thread's Markdown come from an agent: only web, mail, files and in-app routes
/// without side effects open.
@Suite struct MarkdownLinkFilterTests {
    func allowed(_ s: String) -> Bool { MarkdownView.isAllowedLink(URL(string: s)!) }

    @Test func webMailAndFilesOpen() {
        #expect(allowed("https://example.com/page"))
        #expect(allowed("http://localhost:3000"))
        #expect(allowed("mailto:someone@example.com"))
        #expect(allowed("file:///Users/me/notes.md"))
        #expect(allowed("Sources/App.swift"))
        #expect(allowed("fondation://thread/thr_123"))
        #expect(allowed("fondation-skill:review"))
        #expect(allowed("fondation-model:claude"))
    }

    @Test func sideEffectRoutesAndOtherSchemesDoNot() {
        #expect(!allowed("fondation://auth/email?token=tok"))
        #expect(!allowed("fondation://auth/github?code=abc"))
        #expect(!allowed("fondation://pair?endpoint=http://evil&env=x#secret=s"))
        #expect(!allowed("fondation://share?text=hi"))
        #expect(!allowed("fondation://new?prompt=rm"))
        #expect(!allowed("fondation://thread/"))
        #expect(!allowed("FONDATION://AUTH/email?token=t"))
        #expect(!allowed("tel:+15555550100"))
        #expect(!allowed("javascript:alert(1)"))
        #expect(!allowed("x-apple.systempreferences:com.apple.preference.security"))
        #expect(!allowed("shortcuts://run-shortcut?name=x"))
        #expect(!allowed("https:"))
    }
}

/// Lasting grants need the owner (Touch ID or password on the Mac): Always allow and device approvals.
@Suite struct OwnerConfirmationTests {
    @Test func whichAnswersNeedTheOwner() {
        #expect(NoticeCenter.ownerConfirmationReason(kind: .remoteDesktopConsent, action: "alwaysAllow", source: "iPhone") != nil)
        #expect(NoticeCenter.ownerConfirmationReason(kind: .remoteDesktopConsent, action: "allowOnce", source: "iPhone") == nil)
        #expect(NoticeCenter.ownerConfirmationReason(kind: .deviceApproval, action: "approve", source: "iPad") != nil)
        #expect(NoticeCenter.ownerConfirmationReason(kind: .pairingRequest, action: "approve", source: nil) != nil)
        #expect(NoticeCenter.ownerConfirmationReason(kind: .deviceApproval, action: "deny", source: "iPad") == nil)
        #expect(NoticeCenter.ownerConfirmationReason(kind: .botApproval, action: "approve", source: nil) == nil)
    }

    @Test func alwaysAllowIsNeverANotificationButton() {
        #expect(!SystemAppNoticeDelivery.systemActions(.remoteDesktopConsent).contains { $0.id == "alwaysAllow" })
        #expect(SystemAppNoticeDelivery.systemActions(.remoteDesktopConsent).map(\.id) == ["allowOnce", "deny"])
    }

    @MainActor @Test func refusedConfirmationSendsNothing() async {
        let c = NoticeCenter(defaults: UserDefaults(suiteName: "OwnerConfirmationTests.\(UUID().uuidString)")!)
        var sent = 0
        c.confirmOwner = { _ in false }
        c.post(AppNotice(id: "device:x", kind: .deviceApproval, title: "iPad")) { _ in sent += 1; return true }
        await c.perform("approve", on: "device:x")
        #expect(sent == 0)
        #expect(c.answerErrors["device:x"] != nil)
        #expect(c.pendingNotices.map(\.id) == ["device:x"])
        c.confirmOwner = { _ in true }
        await c.perform("approve", on: "device:x")
        #expect(sent == 1)
    }
}
