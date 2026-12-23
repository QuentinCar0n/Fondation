//! The privacy policy (`PrivacyPolicy.swift`). Every sentence states something the code does: update
//! it with the code, in both places. Only the words that name a place or a service of one system
//! change with the platform.

/// Where the app runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PrivacyPlatform {
    Mac,
    Windows,
    Android,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PrivacySection {
    pub id: String,
    pub title: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    pub paragraphs: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PrivacyPolicy {
    /// "Updated December 21, 2026".
    pub updated: String,
    pub summary: String,
    pub sections: Vec<PrivacySection>,
}

struct Section(
    &'static str,
    &'static str,
    &'static str,
    &'static [&'static str],
);

const SUMMARY: &str = "Fondation runs on machines you own. Your threads, files and settings stay on them. Fondation's own servers are only used by the optional features below, and they never store the content of your threads.";

const SECTIONS: [Section; 8] = [
    Section(
        "local",
        "On your machines",
        "desktopcomputer",
        &[
            "The Fondation daemon keeps your threads, messages, attachments, settings and logs in a local SQLite database and data folder on the machine where it runs (on a Mac: ~/Library/Application Support/Fondation).",
            "Secrets such as your device keys, sign-in tokens and the API keys you add are stored in the system Keychain.",
            "None of this is uploaded unless you use one of the features described below.",
        ],
    ),
    Section(
        "connect",
        "Fondation Connect",
        "lock.shield",
        &[
            "Fondation Connect lets your iPhone and other devices reach your machines from anywhere through the Fondation relay.",
            "Traffic between a device and your machine is end-to-end encrypted (Noise IK with X25519 and ChaCha20-Poly1305). The relay only forwards sealed traffic and cannot read it.",
            "The relay does see your account, device and machine identifiers, IP addresses, when you connect, and how much data passes. It keeps these in its logs.",
            "Webhooks for your machines wait on the relay for up to 24 hours, encrypted so that only your machine can open them.",
            "Exception: when you share a thread with a guest link, the shared copy of that thread passes through the relay over HTTPS and is not end-to-end encrypted. The relay does not store or log it.",
        ],
    ),
    Section(
        "account",
        "Your account",
        "person.crop.circle",
        &[
            "If you sign in to Fondation Connect, the account service stores your email address and display name, your sign-in methods (Apple, email link or code, passkeys; for a passkey only its public key), and your devices and machines (name, platform, system and app version, public keys, last IP address, and a push token when notifications are allowed).",
            "It also keeps your sessions (IP address and user agent) and a security log of account events with IP addresses.",
            "Your profile image is resized and stored in the account database. Only your own signed-in account can fetch it; there is no public link.",
            "The account service runs on Microsoft Azure in the United States, with database backups kept for 7 days. Sign-in emails are sent through Azure Communication Services. The account service never stores thread, message, file or prompt content.",
        ],
    ),
    Section(
        "memory",
        "Central memory",
        "brain.head.profile",
        &[
            "Memories (facts about you, your projects and your chats that agents may reuse) are stored in a local database on the machine where the daemon runs. Memories that look like a secret or health data are refused.",
            "At the start of a turn, the memories that match your message are added to what is sent to the agent you use, under that agent's terms.",
            "At the end of a turn, the model chosen for thread titles reads your message, the agent's final answer and related memories to propose new memories, which wait for your approval. That model is one of your own agents, under its terms. Turns that used a health, finance or secret tool are never read. You can turn this off in Settings > Memory.",
            "To search memories by meaning, the daemon downloads a model (multilingual-e5-small, about 135 MB) once from Hugging Face. Your memories are embedded on your machine and never sent for this.",
        ],
    ),
    Section(
        "backup",
        "Memory backup",
        "externaldrive.badge.icloud",
        &[
            "Memory backup is off by default.",
            "When you turn it on, your threads are exported as Markdown, with detected secrets masked, and pushed to a private GitHub repository or another git remote that you choose. Public GitHub repositories are refused.",
            "Fondation does not encrypt the threads in the backup: they are protected by the access rules of the repository you chose. Your central memories are added to the backup encrypted (XChaCha20-Poly1305), with a key kept in your Keychain and never in the repository. Fondation servers are not involved.",
        ],
    ),
    Section(
        "updates",
        "Updates and telemetry",
        "arrow.down.circle",
        &[
            "The Mac app checks GitHub Releases for updates once a day (Sparkle), and the daemon checks GitHub Releases for new versions. The daemon also downloads the public list of models from GitHub. Like any web request, these send your IP address and the app version; if you gave Fondation a GitHub token, update checks use it.",
            "Fondation has no analytics, no crash reporting and no tracking. Traces leave your machine only if you set an OpenTelemetry endpoint yourself.",
        ],
    ),
    Section(
        "providers",
        "Providers and services you choose",
        "sparkles",
        &[
            "Your prompts, files and tool output go from your machine to the agents you use (such as Claude, Codex or ACP agents), under their own terms and privacy policies.",
            "Cloud dictation sends audio to the provider you pick, with your own key. Local speech models are downloaded from Hugging Face.",
            "Integrations such as GitHub or Linear talk to those services with your credentials. Usage limits for Claude are read from Anthropic with your Claude sign-in.",
        ],
    ),
    Section(
        "delete",
        "Deleting your data",
        "trash",
        &[
            "Local data: quit Fondation and delete its data folder, or uninstall the app and the daemon.",
            "Account: in Settings > Fondation Connect you can sign out, remove sign-in methods, remove your profile image, and revoke devices and machines.",
            "Deleting the whole account is not available in the app yet.",
        ],
    ),
];

/// What the Apple text says, and what is true elsewhere: `(Mac, Windows, Android)`.
const LOCAL_FACTS: [(&str, &str, &str); 4] = [
    (
        "(on a Mac: ~/Library/Application Support/Fondation)",
        "(on Windows: %LOCALAPPDATA%\\Fondation)",
        "(on a Mac: ~/Library/Application Support/Fondation; on Windows: %LOCALAPPDATA%\\Fondation)",
    ),
    (
        "are stored in the system Keychain.",
        "are stored in files that only your Windows account can open; those of this app are encrypted with your Windows account.",
        "are stored in the system Keychain of a Mac, and on this device encrypted with a key of the Android Keystore.",
    ),
    (
        "with a key kept in your Keychain and never in the repository.",
        "with a key kept on your machine and never in the repository.",
        "with a key kept on your machine and never in the repository.",
    ),
    (
        "The Mac app checks GitHub Releases for updates once a day (Sparkle), and the daemon checks GitHub Releases for new versions.",
        "The daemon checks GitHub Releases for new versions.",
        "The daemon checks GitHub Releases for new versions.",
    ),
];

#[uniffi::export]
pub fn privacy_policy(platform: PrivacyPlatform) -> PrivacyPolicy {
    let local = |text: &str| {
        LOCAL_FACTS
            .iter()
            .fold(text.to_string(), |t, (mac, windows, android)| {
                let fact = match platform {
                    PrivacyPlatform::Mac => mac,
                    PrivacyPlatform::Windows => windows,
                    PrivacyPlatform::Android => android,
                };
                t.replace(mac, fact)
            })
    };
    PrivacyPolicy {
        updated: "Updated December 21, 2026".into(),
        summary: SUMMARY.into(),
        sections: SECTIONS
            .iter()
            .map(|Section(id, title, symbol, paragraphs)| PrivacySection {
                id: id.to_string(),
                title: title.to_string(),
                symbol: symbol.to_string(),
                paragraphs: paragraphs.iter().map(|p| local(p)).collect(),
            })
            .collect(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(p: PrivacyPlatform) -> String {
        let sections = privacy_policy(p).sections;
        let all: Vec<_> = sections.into_iter().flat_map(|s| s.paragraphs).collect();
        all.join("\n")
    }

    /// Written from `PrivacyPolicy.swift`.
    #[test]
    fn only_the_local_facts_change() {
        let mac = text(PrivacyPlatform::Mac);
        for (fact, ..) in LOCAL_FACTS {
            assert_eq!(mac.matches(fact).count(), 1, "{fact}");
        }
        let ids: Vec<_> = privacy_policy(PrivacyPlatform::Mac)
            .sections
            .into_iter()
            .map(|s| s.id)
            .collect();
        assert_eq!(
            ids,
            [
                "local",
                "connect",
                "account",
                "memory",
                "backup",
                "updates",
                "providers",
                "delete"
            ]
        );
        for p in [PrivacyPlatform::Windows, PrivacyPlatform::Android] {
            let other = text(p);
            assert_eq!(other.lines().count(), mac.lines().count());
            let changed = other.lines().zip(mac.lines()).filter(|(a, b)| a != b);
            assert_eq!(changed.count(), 4);
            assert!(!other.contains("Sparkle"));
        }
        assert!(!text(PrivacyPlatform::Windows).contains("Keychain"));
    }
}
