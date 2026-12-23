//! The surfaces the "New tab" launcher and its shortcuts offer (`PanelSurfaceOffer.swift`).

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PanelSurface {
    pub id: String,
    /// Shown in advanced mode only.
    pub is_advanced: bool,
    /// The devices: they follow the setting "Use devices" alone, in both modes.
    pub is_device: bool,
}

/// Ids to offer, in the order given.
#[uniffi::export]
pub fn offered_surfaces(
    surfaces: Vec<PanelSurface>,
    advanced_mode: bool,
    use_devices: bool,
) -> Vec<String> {
    surfaces
        .into_iter()
        .filter(|s| {
            if s.is_device {
                use_devices
            } else {
                advanced_mode || !s.is_advanced
            }
        })
        .map(|s| s.id)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn offered(advanced: bool, devices: bool) -> String {
        let surface = |id: &str| PanelSurface {
            id: id.into(),
            is_advanced: matches!(id, "pr" | "device" | "subagents"),
            is_device: id == "device",
        };
        let order = [
            "diff",
            "files",
            "terminal",
            "browser",
            "pr",
            "device",
            "subagents",
        ];
        offered_surfaces(order.map(surface).into(), advanced, devices).join(" ")
    }

    #[test]
    fn device_follows_its_own_setting_in_both_modes() {
        assert_eq!(offered(false, true), "diff files terminal browser device");
        assert_eq!(offered(false, false), "diff files terminal browser");
        assert_eq!(
            offered(true, true),
            "diff files terminal browser pr device subagents"
        );
        assert_eq!(
            offered(true, false),
            "diff files terminal browser pr subagents"
        );
    }
}
