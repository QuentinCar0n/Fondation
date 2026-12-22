//! Which app of an iOS simulator is in front, for the Device panel: `simctl` does not say, so it
//! is the newest running app that a person can open.

use std::process::Command;

/// The app the panel's session binds to.
pub fn front_app(id: &str) -> Result<String, String> {
    let out = Command::new("xcrun")
        .args(["simctl", "spawn", id, "launchctl", "list"])
        .output()
        .map_err(|e| e.to_string())?;
    let listed = Command::new("xcrun")
        .args(["simctl", "listapps", id])
        .output()
        .map(|o| listed_apps(&String::from_utf8_lossy(&o.stdout)))
        .unwrap_or_default();
    newest_app(&String::from_utf8_lossy(&out.stdout), &listed)
        .ok_or_else(|| "No app is open on the device.".to_string())
}

/// Newest running app of an iOS simulator from `launchctl list` (pure, unit-tested): the app a
/// panel tap most likely just opened. Skips the agent-device runner and system helpers.
/// `listed`: the apps of `simctl listapps`, which leaves out the hidden ones that iOS starts in
/// the background by itself (the contacts access prompt: a rotation brought it over Safari).
/// Empty = unknown, nothing more is skipped.
pub fn newest_app(launchctl: &str, listed: &[String]) -> Option<String> {
    launchctl
        .lines()
        .filter_map(|l| {
            let mut cols = l.split('\t');
            let pid: u32 = cols.next()?.trim().parse().ok()?;
            let label = cols.nth(1)?.trim();
            let bundle = label
                .strip_prefix("UIKitApplication:")?
                .split('[')
                .next()?
                .to_string();
            // View services (iMessage apps under Safari) and Spotlight run beside the app in front.
            let helper = bundle.starts_with("com.callstack.agentdevice")
                || bundle.contains("WidgetRenderer")
                || bundle.contains("ViewService")
                || bundle == "com.apple.Spotlight"
                || bundle == "com.apple.springboard"
                || !(listed.is_empty() || listed.contains(&bundle));
            (!helper).then_some((pid, bundle))
        })
        .max_by_key(|(pid, _)| *pid)
        .map(|(_, b)| b)
}

/// Bundle identifiers of `simctl listapps` (pure, unit-tested): the top level keys of its plist.
pub fn listed_apps(listapps: &str) -> Vec<String> {
    listapps
        .lines()
        .filter_map(|l| {
            let key = l.strip_prefix("    ")?.strip_suffix('{')?;
            let key = key.trim_end().strip_suffix('=')?.trim_end();
            (!key.starts_with(' ')).then(|| key.trim_matches('"').to_string())
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn newest_app_skips_helpers() {
        let l = "46145\t0\tUIKitApplication:com.apple.Preferences[e90d][rb-legacy]\n43172\t0\tUIKitApplication:com.apple.Spotlight[487e]\n50000\t0\tUIKitApplication:com.callstack.agentdevice.runner.uitests.xctrunner[d596]\n49000\t0\tUIKitApplication:com.apple.chrono.WidgetRenderer-Default[f0d1]\n-\t0\tUIKitApplication:com.x.y[1]\n";
        assert_eq!(newest_app(l, &[]).as_deref(), Some("com.apple.Preferences"));
        assert_eq!(newest_app("", &[]), None);
        let safari = "24378\t0\tUIKitApplication:com.apple.Spotlight[2c12][rb-legacy]\n24385\t0\tUIKitApplication:com.apple.mobilesafari[8bea][rb-legacy]\n24446\t0\tUIKitApplication:com.apple.iMessageAppsViewService[5aaa][rb-legacy]\n";
        assert_eq!(
            newest_app(safari, &[]).as_deref(),
            Some("com.apple.mobilesafari")
        );
        // iOS starts its contacts access prompt in the background: newer than Safari, not in front.
        let prompt = "24385\t0\tUIKitApplication:com.apple.mobilesafari[8bea][rb-legacy]\n24500\t0\tUIKitApplication:com.apple.ContactsUI.LimitedAccessPromptView[5aaa][rb-legacy]\n";
        let listed = listed_apps(
            "{\n    \"com.apple.mobilesafari\" =     {\n        ApplicationType = System;\n        GroupContainers =         {\n        };\n    };\n    plain =     {\n    };\n}\n",
        );
        assert_eq!(listed, ["com.apple.mobilesafari", "plain"]);
        assert_eq!(
            newest_app(prompt, &listed).as_deref(),
            Some("com.apple.mobilesafari")
        );
    }
}
