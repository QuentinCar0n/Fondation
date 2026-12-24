//! Every page the search of the phone settings can find, in the order that breaks ties
//! (`MSHomeIndex` in `MobileSettingsHome.swift`).

use super::search_terms::{SettingsSearchEntry, search_settings};

/// A page of the settings, as the home and the search name it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MobileSettingsPage {
    pub title: String,
    /// The page it opens.
    pub route: String,
    /// Marked "Advanced setting" in the simple mode.
    pub advanced: bool,
}

struct Page {
    title: &'static str,
    /// Empty: the title.
    route: &'static str,
    keywords: &'static [&'static str],
    advanced: bool,
}

const fn p(
    title: &'static str,
    route: &'static str,
    keywords: &'static [&'static str],
    advanced: bool,
) -> Page {
    Page {
        title,
        route,
        keywords,
        advanced,
    }
}

#[rustfmt::skip]
const PAGES: [Page; 38] = [
    p("Manage account", "Fondation Account", &["Fondation Account", "Profile", "Sign in", "Sign out", "Account"], false),
    p("AI accounts", "Agents", &["Agents", "AI providers", "Providers", "Accounts", "Claude", "Codex", "Permissions", "Connectors", "Memory"], false),
    p("Usage & limits", "", &["Usage", "Limits", "Plan"], false),
    p("Computers", "Environments", &["Remote control", "Environments", "Machines", "Connections", "Fondation Connect", "Pairing"], false),
    p("Notifications", "", &[], false),
    p("General", "", &["Language", "Appearance", "Send with", "Voice", "Dictation", "Read aloud", "Open on launch"], false),
    p("Chats & projects", "Projects", &["Projects", "Add project", "Project settings"], false),
    p("Extensions", "", &["Automations", "Jumpspace", "Turn off", "Permissions"], false),
    p("Archived chats", "Archive", &["Archive", "Archived", "Archived threads", "Restore"], false),
    p("Advanced", "", &["Git & pull requests", "Browser & devices", "Automations & bots", "Data & storage", "Advanced settings"], false),
    p("Help", "", &["Support", "Report a problem", "Contact", "Pairing", "Troubleshooting"], false),
    p("About", "", &["Version", "Licenses", "Privacy policy"], false),
    p("Git & pull requests", "", &["Source control", "Worktrees"], true),
    p("Browser & devices", "", &["Preview browser"], true),
    p("Automations & bots", "", &["Scheduled tasks", "Bots"], true),
    p("Data & storage", "", &["Client storage", "Database", "Maintenance", "Crash reports", "Diagnostics"], true),
    p("AI providers", "Providers", &["Providers", "Claude", "Codex", "Accounts"], false),
    p("Connectors", "", &["Email", "Calendar", "Contacts", "Reminders", "Passwords", "Health", "Finances", "Location"], false),
    p("Memory", "", &["Conversation backup", "Back up now", "GitHub", "Repository", "MEMORY.md", "Exclude from backup"], false),
    p("Appearance", "", &["Theme", "Claude", "Codex", "Fondation", "Color scheme", "Font", "Text size"], false),
    p("Voice", "", &["Dictation", "Read aloud", "Speech"], false),
    p("Skills", "", &[], true),
    p("MCP servers", "", &[], true),
    p("Widgets", "", &["Home Screen", "Templates", "Make your own widgets"], true),
    p("Chat", "", &[], true),
    p("Thread rows", "", &[], true),
    p("Navigation tabs", "", &[], true),
    p("Keyboard", "", &[], true),
    p("Chat defaults", "Threads", &["Threads", "Auto-settle", "Workspace", "Response streaming"], true),
    p("Project settings", "", &["Checkouts", "Setup script"], true),
    p("Scheduled tasks", "", &[], true),
    p("Source control & issues", "", &[], true),
    p("Worktrees", "", &[], true),
    p("Client storage", "Client Storage", &[], true),
    p("Database", "Database Storage", &[], true),
    p("Crash reports", "Crash Reports", &[], true),
    p("Maintenance", "", &["Updates", "Keep awake"], true),
    p("Labs", "", &[], true),
];

/// Titles of pages that no longer stand alone, and the page that holds their content now.
const OLD_TITLES: [(&str, &str); 8] = [
    ("Workspace", "Projects"),
    ("Data controls", "Projects"),
    ("Security and login", "Fondation Account"),
    ("Account", "Fondation Account"),
    ("Remote control", "Environments"),
    ("Storage", "Data & storage"),
    ("Diagnostics", "Data & storage"),
    ("Customize", "Agents"),
];

/// The page an old title stands for, else the title itself.
#[uniffi::export]
pub fn mobile_settings_route(title: String) -> String {
    OLD_TITLES
        .iter()
        .find(|(old, _)| *old == title)
        .map_or(title, |(_, now)| now.to_string())
}

/// The pages a query finds, the best first. Empty for an empty query.
#[uniffi::export]
pub fn search_mobile_settings(query: String) -> Vec<MobileSettingsPage> {
    let entries = PAGES
        .iter()
        .map(|p| SettingsSearchEntry {
            title: p.title.into(),
            keywords: p.keywords.iter().map(|k| k.to_string()).collect(),
            route: (!p.route.is_empty()).then(|| p.route.into()),
        })
        .collect();
    search_settings(query, entries)
        .into_iter()
        .map(|i| &PAGES[i as usize])
        .map(|p| MobileSettingsPage {
            title: p.title.into(),
            route: if p.route.is_empty() { p.title } else { p.route }.into(),
            advanced: p.advanced,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(q: &str) -> Vec<String> {
        search_mobile_settings(q.into())
            .into_iter()
            .map(|p| p.title)
            .collect()
    }

    #[test]
    fn titles_come_first_then_words() {
        assert_eq!(found("app")[0], "Appearance");
        assert_eq!(found("claude")[0], "AI accounts");
        assert_eq!(found("Bluetooth"), ["Voice"]);
        assert_eq!(found("cron"), ["Scheduled tasks"]);
        assert!(found("zzz").is_empty() && found("  ").is_empty());
    }

    #[test]
    fn a_page_opens_by_its_route() {
        let p = &search_mobile_settings("chat def".into())[0];
        assert_eq!((p.route.as_str(), p.advanced), ("Threads", true));
        assert_eq!(mobile_settings_route("Workspace".into()), "Projects");
        assert_eq!(mobile_settings_route("Voice".into()), "Voice");
    }
}
