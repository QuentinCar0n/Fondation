//! Pages of the desktop settings window (`CoreSettingsPages.swift`). Ids and destinations are
//! stable: deep links and saved state use them.

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SettingsPage {
    /// Also the title.
    pub id: String,
    /// SF Symbol of the Mac app; each app maps it to its own icon set.
    pub symbol: String,
    pub destination: String,
    pub order: u32,
    /// The page shows only while this extension is enabled.
    pub extension_id: Option<String>,
}

pub const JUMPSPACE_EXTENSION: &str = "dev.fondation.jumpspace";

#[rustfmt::skip]
const PAGES: [(&str, &str, &str); 32] = [
    ("General", "gearshape", "general"),
    ("Appearance", "paintbrush", "general"),
    ("Chat", "bubble.left.and.text.bubble.right", "general"),
    ("Diffs & pull requests", "plusminus.circle", "sourceControl"),
    ("Keybindings", "keyboard", "general"),
    ("Voice", "mic", "general"),
    ("SnapShots", "camera", "browserDevices"),
    ("Providers", "sparkles", "agents"),
    ("Accounts", "person.2", "agents"),
    ("Tools", "puzzlepiece.extension", "agents"),
    ("Threads", "text.bubble", "agents"),
    ("Browser", "globe", "browserDevices"),
    ("Devices", "iphone", "browserDevices"),
    ("Scheduled tasks", "clock", "automations"),
    ("Projects", "folder", "projects"),
    ("Source control & issues", "arrow.branch", "sourceControl"),
    ("Worktrees", "square.on.square", "sourceControl"),
    ("Environments", "dot.radiowaves.left.and.right", "account"),
    ("Fondation Connect", "person.crop.circle", "account"),
    ("Sharing & access", "lock", "account"),
    ("Maintenance", "internaldrive", "data"),
    ("Labs", "flask", "about"),
    ("About", "info.circle", "about"),
    ("Archive", "tablecells", "projects"),
    ("Customize", "slider.horizontal.3", "agents"),
    ("Connectors", "link", "agents"),
    ("Memory", "externaldrive.badge.icloud", "agents"),
    ("Secrets", "key", "account"),
    ("Notifications", "bell", "notifications"),
    ("Bots", "desktopcomputer", "automations"),
    ("Extensions", "puzzlepiece.extension", "extensions"),
    ("Jumpspace", "display", "extensions"),
];

/// The pages in their order. `enabled_extensions`: what the machine lists; `None` before it
/// answers or for a daemon without extensions, where Jumpspace counts as present.
#[uniffi::export]
pub fn desktop_settings_pages(enabled_extensions: Option<Vec<String>>) -> Vec<SettingsPage> {
    PAGES
        .iter()
        .enumerate()
        .map(|(i, (id, symbol, destination))| SettingsPage {
            id: id.to_string(),
            symbol: symbol.to_string(),
            destination: destination.to_string(),
            order: i as u32,
            extension_id: (*id == "Jumpspace").then(|| JUMPSPACE_EXTENSION.into()),
        })
        .filter(|p| match (&p.extension_id, &enabled_extensions) {
            (Some(ext), Some(on)) => on.contains(ext),
            _ => true,
        })
        .collect()
}

/// Whether a page shows now. An id this list does not know shows.
#[uniffi::export]
pub fn shows_desktop_settings_page(id: String, enabled_extensions: Option<Vec<String>>) -> bool {
    PAGES.iter().all(|p| p.0 != id)
        || desktop_settings_pages(enabled_extensions)
            .iter()
            .any(|p| p.id == id)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `settingsPageIdsAndSymbolsAreStable`: the table above is the Swift test's own table.
    #[test]
    fn settings_page_ids_and_symbols_are_stable() {
        let pages = desktop_settings_pages(None);
        assert_eq!(pages.len(), 32);
        assert_eq!((pages[0].id.as_str(), pages[0].order), ("General", 0));
        let last = &pages[31];
        assert_eq!((last.id.as_str(), last.order), ("Jumpspace", 31));
        assert_eq!(last.extension_id.as_deref(), Some(JUMPSPACE_EXTENSION));
    }

    #[test]
    fn jumpspace_page_follows_its_extension() {
        let on = Some(vec![JUMPSPACE_EXTENSION.to_string()]);
        let off = Some(vec![]);
        let shows =
            |id: &str, e: &Option<Vec<String>>| shows_desktop_settings_page(id.into(), e.clone());
        assert!(shows("Jumpspace", &on));
        assert!(!shows("Jumpspace", &off));
        assert!(shows("Extensions", &off));
        assert!(shows("Not a page yet", &off));
    }
}
