//! The pieces of the apps: panels, main pages, launchers (`SurfaceDescriptor.swift`,
//! `CoreSurfaces.swift`, `CoreMainPages.swift`, `ContributionRegistry.swift`,
//! `JumpspaceContributions.swift`). The pages of the settings are in
//! [`crate::logic::settings::pages`].
//!
//! The ids are saved (open tabs, detached windows, shortcuts, launch arguments): never change one.

use crate::logic::machine_words::words;
use std::sync::Arc;

use super::catalog::{ExtensionCatalog, is_shown};
use super::{AUTOMATIONS_EXTENSION, JUMPSPACE_EXTENSION};

/// Which set of pieces an app draws. Windows draws the one of the Mac, Android the one of the
/// phone, and of the tablet on a wide screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum UiPlatform {
    Desktop,
    Phone,
    Tablet,
}

impl UiPlatform {
    /// Its name for the machine and in a manifest.
    pub(super) fn wire(self) -> &'static str {
        match self {
            Self::Desktop => "macos",
            Self::Phone => "ios",
            Self::Tablet => "ipados",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PieceKind {
    /// A tab of the side panel.
    Surface,
    /// A page in the place of the chat.
    MainPage,
    /// In the header of the chats, `chatsHeader`.
    ChatsHeader,
    ChatsList,
    /// A row of Settings > Computers.
    ComputersRow,
    MenuBar,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Contribution {
    pub id: String,
    pub kind: PieceKind,
    pub title: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    /// Lucide icon of a panel.
    pub icon: Option<String>,
    /// Desktop: Option+Command (Alt+Win) and this letter opens the panel.
    pub shortcut_letter: Option<String>,
    /// None: a piece of Fondation itself, always there.
    pub extension_id: Option<String>,
    pub platforms: Vec<UiPlatform>,
    pub order: i32,
}

fn piece(kind: PieceKind, id: &str, title: &str, symbol: &str, order: i32) -> Contribution {
    Contribution {
        id: id.into(),
        kind,
        title: words(title),
        symbol: symbol.into(),
        icon: None,
        shortcut_letter: None,
        extension_id: None,
        platforms: vec![UiPlatform::Desktop],
        order,
    }
}

const MOBILE: [UiPlatform; 2] = [UiPlatform::Phone, UiPlatform::Tablet];

/// The pieces of the core and of the bundled extensions, in the order they are declared.
#[rustfmt::skip]
fn bundled(platform: UiPlatform) -> Vec<Contribution> {
    use PieceKind::*;
    if platform == UiPlatform::Desktop {
        // R for the browser: B toggles the panel. G for the subagents: A selects a theme.
        let surfaces = [
            ("browser", "Browser", "R", "earth", "globe", 3),
            ("terminal", "Terminal", "T", "squareTerminal", "terminal", 2),
            ("files", "Files", "F", "files", "doc.on.doc", 1),
            ("diff", "Diff", "D", "fileDiff", "doc.text", 0),
            ("pr", "Pull request", "P", "pullRequests", "arrow.triangle.pull", 4),
            ("linked", "Linked items", "L", "link2", "link", 5),
            ("mdevice", "Device", "M", "smartphone", "iphone", 6),
            ("sidechat", "Side chat", "S", "messages", "bubble.left.and.bubble.right", 7),
            ("agents", "Subagents", "G", "bot", "person.2", 8),
        ];
        let surfaces = surfaces.map(|(id, title, letter, icon, symbol, order)| Contribution {
            icon: Some(icon.into()),
            shortcut_letter: Some(letter.into()),
            ..piece(Surface, id, title, symbol, order)
        });
        let pages = [
            piece(MainPage, "pullRequests", "Pull requests", "arrow.triangle.pull", 0),
            piece(MainPage, "issues", "Issues", "exclamationmark.circle", 1),
            piece(MainPage, "usage", "Usage", "chart.bar", 2),
            piece(MainPage, "workflows", "Workflows", "flowchart", 3),
            piece(MainPage, "health", "Health", "heart.text.square", 4),
            piece(MainPage, "bot", "Bot", "desktopcomputer", 5),
            Contribution {
                extension_id: Some(AUTOMATIONS_EXTENSION.into()),
                ..piece(MainPage, "automation", "Automations", "clock", 6)
            },
        ];
        return surfaces.into_iter().chain(pages).collect();
    }
    let surfaces = [
        ("diff", "Diff", "fileDiff", "doc.text", 0),
        ("files", "Files", "files", "doc.on.doc", 1),
        ("terminal", "Terminal", "squareTerminal", "terminal", 2),
        ("pr", "Pull request", "gitPullRequest", "arrow.triangle.pull", 4),
        ("browser", "Browser", "globe", "globe", 3),
        ("devices", "Devices", "smartphone", "iphone", 5),
        ("sideChat", "Side chat", "messages", "bubble.left.and.bubble.right", 6),
    ];
    let surfaces = surfaces.map(|(id, title, icon, symbol, order)| Contribution {
        icon: Some(icon.into()),
        ..piece(Surface, id, title, symbol, order)
    });
    let pages = [
        piece(MainPage, "settings", "Settings", "gearshape", 0),
        piece(MainPage, "pullRequests", "Pull requests", "arrow.triangle.pull", 1),
        piece(MainPage, "issues", "Issues", "exclamationmark.circle", 2),
        piece(MainPage, "usage", "Usage", "chart.bar", 3),
    ];
    let jumpspace = [
        piece(Surface, "remote-desktop", "Mac screen", "display", 100),
        piece(ChatsHeader, "remote-desktop-header", "Mac screen", "display", 100),
        piece(ComputersRow, "remote-desktop-computers", "Jumpspace", "display", 100),
    ]
    .map(|c| Contribution { extension_id: Some(JUMPSPACE_EXTENSION.into()), ..c });
    let all = surfaces.into_iter().chain(pages).chain(jumpspace);
    all.map(|c| Contribution { platforms: MOBILE.into(), ..c }).collect()
}

/// The pieces of a kind that show now, in their order. `own`: pieces an app or an extension adds;
/// one with an id that is taken is left out. `catalog`: none before anything is known.
#[uniffi::export]
pub fn contributions(
    kind: PieceKind,
    platform: UiPlatform,
    catalog: Option<Arc<ExtensionCatalog>>,
    own: Vec<Contribution>,
) -> Vec<Contribution> {
    let mut all: Vec<Contribution> = Vec::new();
    // Every launcher is in one register, whatever its place.
    let register = |k: PieceKind| match k {
        PieceKind::Surface => 0,
        PieceKind::MainPage => 1,
        _ => 2,
    };
    for c in bundled(platform).into_iter().chain(own) {
        let taken = |o: &Contribution| o.id == c.id && register(o.kind) == register(c.kind);
        if !all.iter().any(taken) {
            all.push(c);
        }
    }
    all.retain(|c| {
        let extension = c.extension_id.as_deref();
        c.kind == kind
            && c.platforms.contains(&platform)
            && extension.is_none_or(|id| is_shown(catalog.as_deref(), id))
    });
    all.sort_by_key(|c| c.order);
    all
}

/// Whether a main page shows now: a saved state or a link may name one that does not.
#[uniffi::export]
pub fn shows_main_page(
    id: String,
    platform: UiPlatform,
    catalog: Option<Arc<ExtensionCatalog>>,
) -> bool {
    let pages = contributions(PieceKind::MainPage, platform, catalog, vec![]);
    pages.iter().any(|p| p.id == id)
}
