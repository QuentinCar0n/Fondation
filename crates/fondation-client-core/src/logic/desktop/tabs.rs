//! Tabs of the right panel (`PanelTabsModel.swift`): what closing does.

/// Tabs are names of surfaces.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PanelTabs {
    pub tabs: Vec<String>,
    pub active: String,
    /// The "New tab" tab.
    pub blank_tab_shown: bool,
    pub blank_tab_active: bool,
    /// Closed tabs, the last one at the end: the shortcut that reopens takes from there.
    pub closed: Vec<String>,
    pub panel_open: bool,
}

/// What the close shortcut closes.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PanelCloseTarget {
    Tab {
        tab: String,
    },
    BlankTab,
    Panel,
    /// The panel is closed: the shortcut is for something else.
    None,
}

/// "Open a surface" is shown: no tab, or the blank one is active.
#[uniffi::export]
pub fn panel_shows_launcher(panel: PanelTabs) -> bool {
    panel.tabs.is_empty() || panel.blank_tab_active
}

/// Closes a tab. `fallback` is the active surface when no tab is left; the panel then closes too,
/// unless the blank tab is there.
#[uniffi::export]
pub fn panel_close_tab(mut panel: PanelTabs, tab: String, fallback: String) -> PanelTabs {
    let Some(i) = panel.tabs.iter().position(|t| *t == tab) else {
        return panel;
    };
    panel.tabs.remove(i);
    if panel.active == tab {
        panel.active = panel.tabs.last().cloned().unwrap_or(fallback);
    }
    panel.closed.push(tab);
    if panel.tabs.is_empty() {
        if panel.blank_tab_shown {
            panel.blank_tab_active = true;
        } else {
            panel.panel_open = false;
        }
    }
    panel
}

#[uniffi::export]
pub fn panel_close_blank_tab(mut panel: PanelTabs) -> PanelTabs {
    panel.blank_tab_shown = false;
    panel.blank_tab_active = false;
    panel.panel_open &= !panel.tabs.is_empty();
    panel
}

#[uniffi::export]
pub fn panel_close_target(panel: PanelTabs) -> PanelCloseTarget {
    if !panel.panel_open {
        PanelCloseTarget::None
    } else if panel.blank_tab_active {
        PanelCloseTarget::BlankTab
    } else if panel.tabs.contains(&panel.active) {
        PanelCloseTarget::Tab { tab: panel.active }
    } else {
        PanelCloseTarget::Panel
    }
}

/// The close shortcut. `None`: the panel is closed, the shortcut goes on to the next one.
#[uniffi::export]
pub fn panel_perform_close(mut panel: PanelTabs, fallback: String) -> Option<PanelTabs> {
    Some(match panel_close_target(panel.clone()) {
        PanelCloseTarget::Tab { tab } => panel_close_tab(panel, tab, fallback),
        PanelCloseTarget::BlankTab => panel_close_blank_tab(panel),
        PanelCloseTarget::Panel => {
            panel.panel_open = false;
            panel
        }
        PanelCloseTarget::None => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn panel(tabs: &[&str], active: &str) -> PanelTabs {
        PanelTabs {
            tabs: tabs.iter().map(|t| t.to_string()).collect(),
            active: active.into(),
            blank_tab_shown: false,
            blank_tab_active: false,
            closed: vec![],
            panel_open: true,
        }
    }
    fn blank(tabs: &[&str], active: bool) -> PanelTabs {
        PanelTabs {
            blank_tab_shown: true,
            blank_tab_active: active,
            ..panel(tabs, "diff")
        }
    }
    fn close(m: PanelTabs, tab: &str) -> PanelTabs {
        panel_close_tab(m, tab.into(), "diff".into())
    }
    fn perform(m: &PanelTabs) -> Option<PanelTabs> {
        panel_perform_close(m.clone(), "diff".into())
    }

    #[test]
    fn closing_last_tab_closes_panel() {
        let m = close(panel(&["terminal"], "terminal"), "terminal");
        assert!(!m.panel_open && m.tabs.is_empty());
        assert_eq!(m.active, "diff");
        assert_eq!(m.closed, ["terminal"]);
    }

    #[test]
    fn closing_active_tab_activates_last_remaining() {
        let m = close(
            panel(&["diff", "terminal", "browser"], "terminal"),
            "terminal",
        );
        assert_eq!(m.tabs, ["diff", "browser"]);
        assert_eq!(m.active, "browser");
        let m = close(m, "diff");
        assert_eq!(m.active, "browser");
        assert!(m.panel_open);
    }

    #[test]
    fn closing_unknown_tab_is_noop() {
        assert_eq!(
            close(panel(&["diff"], "diff"), "browser"),
            panel(&["diff"], "diff")
        );
    }

    #[test]
    fn closing_all_tabs_closes_panel() {
        let mut m = panel(&["diff", "terminal", "browser"], "diff");
        for t in ["diff", "terminal", "browser"] {
            m = close(m, t);
        }
        assert!(m.tabs.is_empty() && !m.panel_open);
    }

    #[test]
    fn closing_last_blank_tab_closes_panel() {
        assert!(!panel_close_blank_tab(blank(&[], true)).panel_open);
    }

    #[test]
    fn blank_tab_becomes_active_when_last_tab_closes() {
        let m = close(blank(&["diff"], false), "diff");
        assert!(m.blank_tab_active && m.panel_open);
    }

    #[test]
    fn close_shortcut_on_last_tab_closes_panel() {
        let m = panel(&["diff"], "diff");
        assert_eq!(
            panel_close_target(m.clone()),
            PanelCloseTarget::Tab { tab: "diff".into() }
        );
        let mut m = perform(&m).unwrap();
        assert!(!m.panel_open);
        // Open again and empty: the panel closes, never the window.
        m.panel_open = true;
        assert_eq!(panel_close_target(m.clone()), PanelCloseTarget::Panel);
        let m = perform(&m).unwrap();
        assert!(!m.panel_open);
        assert_eq!(panel_close_target(m.clone()), PanelCloseTarget::None);
        assert_eq!(perform(&m), None);
    }

    #[test]
    fn close_shortcut_closes_blank_tab_before_panel() {
        let m = blank(&[], true);
        assert_eq!(panel_close_target(m.clone()), PanelCloseTarget::BlankTab);
        let m = perform(&m).unwrap();
        assert!(!m.blank_tab_shown && !m.panel_open);
    }

    #[test]
    fn close_shortcut_on_blank_tab_keeps_other_tabs() {
        let m = perform(&blank(&["diff"], true)).unwrap();
        assert_eq!(m.tabs, ["diff"]);
        assert!(!panel_shows_launcher(m.clone()));
        assert_eq!(
            panel_close_target(m),
            PanelCloseTarget::Tab { tab: "diff".into() }
        );
    }
}
