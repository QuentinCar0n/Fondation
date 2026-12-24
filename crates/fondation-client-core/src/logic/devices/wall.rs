//! A device in a list: running or not, its system, its line on the wall (`DeviceWall.swift`), and
//! the errors of the device host in plain words (`PanelSurfaceOffer.swift`).

use crate::logic::fields::Fields;
use crate::logic::machine_words::words;
use crate::logic::swift;

const ERROR_LIMIT: usize = 160;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceInfo {
    pub id: String,
    pub name: String,
    /// `ios` or `android`.
    pub platform: String,
    pub runtime: String,
    /// `Booted`, `Shutdown`...
    pub state: String,
    pub is_available: bool,
}

impl DeviceInfo {
    pub(crate) fn read(f: Fields) -> Option<Self> {
        Some(DeviceInfo {
            id: f.text("id")?,
            name: f.text("name")?,
            platform: f.text("platform")?,
            runtime: f.text("runtime")?,
            state: f.text("state")?,
            is_available: f.flag("is_available")?,
        })
    }

    pub(crate) fn is_running(&self) -> bool {
        self.state == "Booted"
    }
}

/// The running devices, in the order of the list.
#[uniffi::export]
pub fn running_devices(devices: Vec<DeviceInfo>) -> Vec<DeviceInfo> {
    devices.into_iter().filter(DeviceInfo::is_running).collect()
}

/// The device after (`step` 1) or before (-1) `id`, around the list. Unknown `id`: the first one.
#[uniffi::export]
pub fn neighbor_device(devices: Vec<DeviceInfo>, id: Option<String>, step: i32) -> Option<String> {
    let n = i64::try_from(devices.len()).ok().filter(|n| *n > 0)?;
    let i = devices.iter().position(|d| Some(&d.id) == id.as_ref());
    let at = i.map_or(0, |i| (i as i64 + i64::from(step)).rem_euclid(n));
    Some(devices[at as usize].id.clone())
}

/// "iOS 27.2" of "iOS 27.2.iPhone19.4".
#[uniffi::export]
pub fn device_runtime_label(runtime: String) -> String {
    let mut parts = runtime.split('.');
    let head = parts.next().unwrap_or_default();
    let numbers = parts.take_while(|p| !p.is_empty() && p.chars().all(swift::is_number));
    numbers.fold(head.to_string(), |label, p| format!("{label}.{p}"))
}

/// "iOS 27.0 · Safari · 15 fps".
#[uniffi::export]
pub fn device_status_line(
    runtime: String,
    foreground_app: Option<String>,
    fps: Option<f64>,
) -> String {
    let mut parts = vec![device_runtime_label(runtime)];
    let app = foreground_app.unwrap_or_default();
    let app = swift::trim_spaces(&app);
    if !app.is_empty() {
        let last = app.split('.').rfind(|p| !p.is_empty());
        parts.push(last.unwrap_or(app).into());
    }
    if let Some(fps) = fps.filter(|f| *f >= 0.5) {
        parts.push(format!("{} fps", fps.round() as i64));
    }
    parts.join(" · ")
}

/// Least width of a tile of the wall: a device alone is larger.
#[uniffi::export]
pub fn device_tile_width(count: u32) -> f64 {
    if count <= 1 { 220.0 } else { 150.0 }
}

/// An error of the device host, for a banner. The raw text goes under "Details" when it differs.
#[uniffi::export]
pub fn device_error_text(raw: String) -> String {
    let text = swift::trim(&raw);
    let lower = text.to_lowercase();
    let has = |words: &[&str]| words.iter().any(|w| lower.contains(w));
    let known = if text.is_empty() {
        "The device action failed. Try again."
    } else if has(&["unreachable", "could not connect", "connection refused"]) {
        &words(
            "Can't reach the Fondation server on this Mac. Check that it is running, then try again.",
        )
    } else if has(&["current state: booted"]) {
        "This device is already running."
    } else if has(&["current state: shutdown"]) {
        "This device is already stopped."
    } else if has(&["invalid device", "no devices are booted"]) {
        "This device is no longer available. Refresh devices."
    } else if has(&["unable to find utility", "xcrun: error", "xcode-select"]) {
        "Xcode's command line tools are missing. Install Xcode to use simulators."
    } else if has(&["runtime"]) && has(&["not available", "unavailable"]) {
        "This simulator's iOS runtime is not installed. Install it from Xcode > Settings > Components."
    } else {
        // simctl says what happened on the line after its own first sentence.
        let mut first = swift::lines(text)
            .map(swift::trim_spaces)
            .find(|l| !l.is_empty() && !l.to_lowercase().starts_with("an error was encountered"))
            .unwrap_or(text);
        if let Some(at) = first.find("Underlying error").filter(|at| *at > 0) {
            first = swift::trim_spaces(&first[..at]);
        }
        return if swift::count(first) > ERROR_LIMIT {
            format!("{}…", swift::prefix(first, ERROR_LIMIT - 1))
        } else {
            first.into()
        };
    };
    known.into()
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn dev(id: &str, state: &str) -> DeviceInfo {
        DeviceInfo {
            id: id.into(),
            name: id.into(),
            platform: "ios".into(),
            runtime: "iOS 27.0".into(),
            state: state.into(),
            is_available: true,
        }
    }

    #[test]
    fn wall_shows_only_running_devices_in_list_order() {
        let list = vec![dev("a", "Booted"), dev("b", "Shutdown"), dev("c", "Booted")];
        let ids: Vec<_> = running_devices(list).into_iter().map(|d| d.id).collect();
        assert_eq!(ids, ["a", "c"]);
    }

    #[test]
    fn jump_wraps_around_both_ways() {
        let list = || ["a", "b", "c"].map(|i| dev(i, "Booted")).to_vec();
        let near = |id: &str, step| neighbor_device(list(), Some(id.into()), step).unwrap();
        assert_eq!(near("a", 1), "b");
        assert_eq!(near("c", 1), "a");
        assert_eq!(near("a", -1), "c");
        assert_eq!(near("zz", 1), "a");
        assert_eq!(neighbor_device(vec![], Some("a".into()), 1), None);
    }

    #[test]
    fn status_line_keeps_the_last_bundle_component_and_rounds_fps() {
        let line = |r: &str, app: Option<&str>, fps| {
            device_status_line(r.into(), app.map(Into::into), fps)
        };
        assert_eq!(
            line("iOS 27.0", Some("com.ultra.Fondation"), Some(14.6)),
            "iOS 27.0 · Fondation · 15 fps"
        );
        assert_eq!(line("iOS 27.0", None, Some(0.0)), "iOS 27.0");
        assert_eq!(line("Android", Some("  "), None), "Android");
        assert_eq!(
            line(
                "iOS 27.2.iPhone19.4",
                Some("com.callstack.agentdevice.runner.uitests.xctrunner"),
                Some(3.0)
            ),
            "iOS 27.2 · xctrunner · 3 fps"
        );
    }

    #[test]
    fn runtime_label_drops_the_model_suffix() {
        let l = |r: &str| device_runtime_label(r.into());
        assert_eq!(l("iOS 27.2.iPhone19.4"), "iOS 27.2");
        assert_eq!(l("iOS 27.2.1"), "iOS 27.2.1");
        assert_eq!(l("Android"), "Android");
    }

    #[test]
    fn single_device_gets_a_bigger_tile() {
        assert!(device_tile_width(1) > device_tile_width(4));
    }

    /// The cases of `PanelSurfaceOfferTests` on error texts, and the rest of the rule.
    #[test]
    fn errors_read_like_sentences() {
        let t = |s: &str| device_error_text(s.into());
        assert_eq!(t(" \n"), "The device action failed. Try again.");
        assert!(t("The device host is unreachable.").starts_with("Can't reach"));
        assert_eq!(
            t("Unable to boot device in current state: Booted"),
            "This device is already running."
        );
        assert!(t("Invalid device: X").ends_with("Refresh devices."));
        assert!(t("xcrun: error: unable to find").starts_with("Xcode's"));
        assert!(t("The iOS 26 runtime is not available").contains("Components"));
        assert_eq!(
            t(
                "An error was encountered processing the command (domain=x, code=1):\nApp not found. Underlying error (domain=y)"
            ),
            "App not found."
        );
        let long = t(&"é".repeat(300));
        assert_eq!(swift::count(&long), 160);
        assert!(long.ends_with('…'));
    }
}
