//! BROWSER: the built-in browser (`SurfaceViews.swift`, `BrowserRecording.swift`,
//! `BrowserLocalServers.swift`): address bar, history, zoom, device toolbar, drawing, captures and
//! the servers of this machine, the profiles and their cookies. The page itself, its find and its capture are native.

mod address;
mod capture;
mod cookies;
mod device;
mod servers;

pub use address::*;
pub use capture::*;
pub use cookies::*;
pub use device::*;
pub use servers::*;

use crate::logic::viewer::clamp;

/// A shortcut `preview.*`, while the browser has the focus.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BrowserCommand {
    /// Only with a page open.
    Refresh,
    FocusUrl,
    ZoomIn,
    ZoomOut,
    ResetZoom,
    /// See `browser_find_unavailable`.
    Find,
}

#[uniffi::export]
pub fn browser_command(command: String) -> Option<BrowserCommand> {
    Some(match command.as_str() {
        "preview.refresh" => BrowserCommand::Refresh,
        "preview.focusUrl" => BrowserCommand::FocusUrl,
        "preview.zoomIn" => BrowserCommand::ZoomIn,
        "preview.zoomOut" => BrowserCommand::ZoomOut,
        "preview.resetZoom" => BrowserCommand::ResetZoom,
        "preview.find" => BrowserCommand::Find,
        _ => return None,
    })
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BrowserZoom {
    pub zoom: f64,
    /// "120%", shown when the zoom is not 1; a click resets it.
    pub badge: Option<String>,
}

/// The zoom after a command; steps of 0.1 from 0.3 to 3.
#[uniffi::export]
pub fn browser_zoom(zoom: f64, command: BrowserCommand) -> BrowserZoom {
    let wanted = match command {
        BrowserCommand::ZoomIn => zoom + 0.1,
        BrowserCommand::ZoomOut => zoom - 0.1,
        BrowserCommand::ResetZoom => 1.0,
        _ => zoom,
    };
    let zoom = clamp((wanted * 10.0).round() / 10.0, 0.3, 3.0);
    BrowserZoom {
        zoom,
        badge: (zoom != 1.0).then(|| format!("{}%", (zoom * 100.0).round() as i64)),
    }
}

/// The toast when the page has no find: nothing is open, or it did not load.
#[uniffi::export]
pub fn browser_find_unavailable() -> String {
    "Find on page isn't available for this page".into()
}

/// Written from `runPreviewCommand` and `setZoom`.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zoom_moves_by_tenths_within_its_bounds() {
        let step = |z, c| browser_zoom(z, c).zoom;
        assert_eq!(step(1.0, BrowserCommand::ZoomIn), 1.1);
        assert_eq!(step(1.25, BrowserCommand::ZoomOut), 1.2);
        assert_eq!(step(3.0, BrowserCommand::ZoomIn), 3.0);
        assert_eq!(step(0.3, BrowserCommand::ZoomOut), 0.3);
        assert_eq!(
            browser_zoom(1.0, BrowserCommand::ZoomIn).badge.as_deref(),
            Some("110%")
        );
        assert_eq!(browser_zoom(2.0, BrowserCommand::ResetZoom).badge, None);
        assert_eq!(
            browser_command("preview.zoomIn".into()),
            Some(BrowserCommand::ZoomIn)
        );
        assert_eq!(browser_command("preview.other".into()), None);
    }
}
