import SwiftUI

/// Privacy policy shown in Settings > About (Mac) and available to the iPhone app.
/// Every sentence states something the code does; update it with the code.
/// Sources: daemon store and keychain items, `services/account` (schema, avatar, relay, sealed
/// webhooks, guest links), `cloud_relay.rs` (Noise IK), `memory_backup`, Sparkle and
/// `fondation-update`, `observability.rs` (opt-in OpenTelemetry only).
public enum PrivacyPolicy {
    public struct Section: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let symbol: String
        public let paragraphs: [String]
    }

    public static let updated = "December 21, 2026"

    public static let summary = "Fondation runs on machines you own. Your threads, files and settings stay on them. Fondation's own servers are only used by the optional features below, and they never store the content of your threads."

    public static let sections: [Section] = [
        Section(id: "local", title: "On your machines", symbol: "desktopcomputer", paragraphs: [
            "The Fondation daemon keeps your threads, messages, attachments, settings and logs in a local SQLite database and data folder on the machine where it runs (on a Mac: ~/Library/Application Support/Fondation).",
            "Secrets such as your device keys, sign-in tokens and the API keys you add are stored in the system Keychain.",
            "None of this is uploaded unless you use one of the features described below.",
        ]),
        Section(id: "connect", title: "Fondation Connect", symbol: "lock.shield", paragraphs: [
            "Fondation Connect lets your iPhone and other devices reach your machines from anywhere through the Fondation relay.",
            "Traffic between a device and your machine is end-to-end encrypted (Noise IK with X25519 and ChaCha20-Poly1305). The relay only forwards sealed traffic and cannot read it.",
            "The relay does see your account, device and machine identifiers, IP addresses, when you connect, and how much data passes. It keeps these in its logs.",
            "Webhooks for your machines wait on the relay for up to 24 hours, encrypted so that only your machine can open them.",
            "Exception: when you share a thread with a guest link, the shared copy of that thread passes through the relay over HTTPS and is not end-to-end encrypted. The relay does not store or log it.",
        ]),
        Section(id: "account", title: "Your account", symbol: "person.crop.circle", paragraphs: [
            "If you sign in to Fondation Connect, the account service stores your email address and display name, your sign-in methods (Apple, email link or code, passkeys; for a passkey only its public key), and your devices and machines (name, platform, system and app version, public keys, last IP address, and a push token when notifications are allowed).",
            "It also keeps your sessions (IP address and user agent) and a security log of account events with IP addresses.",
            "Your profile image is resized and stored in the account database. Only your own signed-in account can fetch it; there is no public link.",
            "The account service runs on Microsoft Azure in the United States, with database backups kept for 7 days. Sign-in emails are sent through Azure Communication Services. The account service never stores thread, message, file or prompt content.",
        ]),
        Section(id: "memory", title: "Central memory", symbol: "brain.head.profile", paragraphs: [
            "Memories (facts about you, your projects and your chats that agents may reuse) are stored in a local database on the machine where the daemon runs. Memories that look like a secret or health data are refused.",
            "At the start of a turn, the memories that match your message are added to what is sent to the agent you use, under that agent's terms.",
            "At the end of a turn, the model chosen for thread titles reads your message, the agent's final answer and related memories to propose new memories, which wait for your approval. That model is one of your own agents, under its terms. Turns that used a health, finance or secret tool are never read. You can turn this off in Settings > Memory.",
            "To search memories by meaning, the daemon downloads a model (multilingual-e5-small, about 135 MB) once from Hugging Face. Your memories are embedded on your machine and never sent for this.",
        ]),
        Section(id: "backup", title: "Memory backup", symbol: "externaldrive.badge.icloud", paragraphs: [
            "Memory backup is off by default.",
            "When you turn it on, your threads are exported as Markdown, with detected secrets masked, and pushed to a private GitHub repository or another git remote that you choose. Public GitHub repositories are refused.",
            "Fondation does not encrypt the threads in the backup: they are protected by the access rules of the repository you chose. Your central memories are added to the backup encrypted (XChaCha20-Poly1305), with a key kept in your Keychain and never in the repository. Fondation servers are not involved.",
        ]),
        Section(id: "updates", title: "Updates and telemetry", symbol: "arrow.down.circle", paragraphs: [
            "The Mac app checks GitHub Releases for updates once a day (Sparkle), and the daemon checks GitHub Releases for new versions. The daemon also downloads the public list of models from GitHub. Like any web request, these send your IP address and the app version; if you gave Fondation a GitHub token, update checks use it.",
            "Fondation has no analytics, no crash reporting and no tracking. Traces leave your machine only if you set an OpenTelemetry endpoint yourself.",
        ]),
        Section(id: "providers", title: "Providers and services you choose", symbol: "sparkles", paragraphs: [
            "Your prompts, files and tool output go from your machine to the agents you use (such as Claude, Codex or ACP agents), under their own terms and privacy policies.",
            "Cloud dictation sends audio to the provider you pick, with your own key. Local speech models are downloaded from Hugging Face.",
            "Integrations such as GitHub or Linear talk to those services with your credentials. Usage limits for Claude are read from Anthropic with your Claude sign-in.",
        ]),
        Section(id: "delete", title: "Deleting your data", symbol: "trash", paragraphs: [
            "Local data: quit Fondation and delete its data folder, or uninstall the app and the daemon.",
            "Account: in Settings > Fondation Connect you can sign out, remove sign-in methods, remove your profile image, and revoke devices and machines.",
            "Deleting the whole account is not available in the app yet.",
        ]),
    ]
}

/// Scrollable policy with headings, for a sheet (Mac) or a pushed page (iPhone).
public struct PrivacyPolicyView: View {
    var onDone: (() -> Void)?

    public init(onDone: (() -> Void)? = nil) { self.onDone = onDone }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollView { PrivacyPolicyContent() }
            if let onDone {
                Divider()
                HStack {
                    Spacer()
                    Button("Done", action: onDone).keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
        }
    }
}

/// Body of the policy (title, summary, sections), without scrolling.
public struct PrivacyPolicyContent: View {
    public init() {}

    public var body: some View {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Privacy policy").font(.system(size: 22, weight: .semibold))
                        Text("Updated \(PrivacyPolicy.updated)").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Text(PrivacyPolicy.summary)
                        .font(.system(size: 14, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
                    ForEach(PrivacyPolicy.sections) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            Label {
                                Text(section.title).font(.system(size: 15, weight: .semibold))
                            } icon: {
                                Image(systemName: section.symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                            }
                            .accessibilityAddTraits(.isHeader)
                            ForEach(Array(section.paragraphs.enumerated()), id: \.offset) { _, p in
                                Text(p)
                                    .font(.system(size: 13))
                                    .lineSpacing(3)
                                    .foregroundStyle(.primary.opacity(0.85))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
    }
}
