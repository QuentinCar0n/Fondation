import FondationKit
import SwiftUI
import UIKit

// [threads-B] UsageLimitRecoveryCard.tsx, ChatGPT plan sharing variants: a failed run with code
// `subscription_sharing_usage_limit_exceeded` ("ChatGPT usage limit reached", "Manage usage") or
// `subscription_sharing_workplace_individual_usage_limit_exceeded` (workspace admin request,
// "Copy request for admin"). The paused-run variant stays MobileUsageLimitCard (MobileBanners.swift).
enum MobileThreadBChatGptLimit {
    static let usageCode = "subscription_sharing_usage_limit_exceeded"
    static let workspaceCode = "subscription_sharing_workplace_individual_usage_limit_exceeded"
    static let usageURL = URL(string: "https://chatgpt.com/#settings/Usage")!
    static let adminRequest = "I've reached the limit for using my ChatGPT plan in Fondation. Could you increase our workspace's usage limits so I can continue?\n\nGo to admin.openai.com → Workspace → Usage limits. Thank you!"

    static func applies(_ t: ThreadSummary) -> Bool {
        t.runState.kind == "failed" && (t.runState.code == usageCode || t.runState.code == workspaceCode)
    }
}

struct MobileThreadBChatGptLimitCard: View {
    let thread: ThreadSummary
    @State private var copied = false
    @State private var error: String?
    @State private var pending = false

    var body: some View {
        let workspace = thread.runState.code == MobileThreadBChatGptLimit.workspaceCode
        HStack(alignment: .top, spacing: 8) {
            MobileProviderLogo(provider: "codex", size: 16).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text("ChatGPT usage limit reached").font(.scaled(14, weight: .medium)).foregroundStyle(MStyle.fg)
                // When the provider said when the limit comes back, say it with the exact time.
                if let reset = thread.runState.resetAtMs, reset > Int64(Date().timeIntervalSince1970 * 1000) {
                    Text("Back \(MobileDateText.exact(ms: reset)).").font(.scaled(14)).foregroundStyle(MStyle.fg)
                }
                Text(workspace
                     ? (copied ? "Request copied. Send it to your workspace admin."
                        : "You've reached your workspace's limit for using your ChatGPT plan in other apps. Copy a request to ask your workspace admin for increased usage limits.")
                     : "Review your usage settings in ChatGPT.")
                    .font(.scaled(14)).foregroundStyle(MStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    error = nil
                    pending = true
                    if workspace {
                        copied = false
                        if !MobileThreadB2Test.on("copy-fail") { UIPasteboard.general.string = MobileThreadBChatGptLimit.adminRequest }
                        if !MobileThreadB2Test.on("copy-fail"), UIPasteboard.general.string == MobileThreadBChatGptLimit.adminRequest { copied = true }
                        else { error = "Could not copy the request. Try again." }
                        pending = false
                    } else {
                        UIApplication.shared.open(MobileThreadB2Test.on("open-fail") ? URL(string: "fondation-unregistered-test://x")! : MobileThreadBChatGptLimit.usageURL) { ok in
                            if !ok { error = "Could not open ChatGPT. Go to chatgpt.com → Settings → Usage." }
                            pending = false
                        }
                    }
                } label: {
                    Text(workspace ? "Copy request for admin" : "Manage usage")
                        .font(.scaled(14, weight: .medium))
                        .foregroundStyle(pending ? MStyle.muted : MStyle.primary)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .disabled(pending)
                .accessibilityAddTraits(workspace ? .isButton : .isLink)
                if let error {
                    Text(error).font(.scaled(14)).foregroundStyle(MStyle.danger)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(MStyle.screen, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(MStyle.warning.opacity(0.25), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}
