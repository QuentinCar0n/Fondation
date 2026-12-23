//! The tools of an open device (`DeviceToolsSheet`): what each control sends, and its choices.

use serde_json::{Value, json};

use super::touch::DeviceInput;
use crate::logic::swift;
use crate::logic::viewer::json_number;

/// `POST /api/devices/{id}/action`.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum DeviceAction {
    TerminateApp {
        app_id: String,
    },
    LaunchApp {
        app_id: String,
        relaunch: bool,
    },
    OpenUrl {
        url: String,
    },
    /// `light` or `dark`.
    SetAppearance {
        value: String,
    },
    SetTextSize {
        value: String,
    },
    SetReduceMotion {
        on: bool,
    },
    SetIncreaseContrast {
        on: bool,
    },
    SetLocation {
        latitude: f64,
        longitude: f64,
    },
    ClearLocation,
    SetPermission {
        app_id: String,
        permission: String,
        decision: DevicePermissionDecision,
    },
    /// `app_id`: the app in front.
    SendPush {
        app_id: String,
        text: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DevicePermissionDecision {
    Grant,
    Revoke,
    Reset,
}

impl DeviceAction {
    pub(crate) fn json(&self) -> String {
        let toggle =
            |setting: &str, on: bool| json!({"type": "setToggle", "setting": setting, "value": on});
        let v: Value = match self {
            Self::TerminateApp { app_id } => json!({"type": "terminateApp", "appId": app_id}),
            Self::LaunchApp {
                app_id,
                relaunch: true,
            } => json!({"type": "launchApp", "appId": app_id, "relaunch": true}),
            Self::LaunchApp { app_id, .. } => json!({"type": "launchApp", "appId": app_id}),
            Self::OpenUrl { url } => json!({"type": "openUrl", "url": url}),
            Self::SetAppearance { value } => json!({"type": "setAppearance", "value": value}),
            Self::SetTextSize { value } => json!({"type": "setTextSize", "value": value}),
            Self::SetReduceMotion { on } => toggle("reduceMotion", *on),
            Self::SetIncreaseContrast { on } => toggle("increaseContrast", *on),
            Self::SetLocation {
                latitude,
                longitude,
            } => json!({"type": "setLocation", "latitude": json_number(*latitude),
                "longitude": json_number(*longitude)}),
            Self::ClearLocation => json!({"type": "clearLocation"}),
            Self::SetPermission {
                app_id,
                permission,
                decision,
            } => json!({"type": "setPermission", "appId": app_id, "permission": permission,
                "decision": format!("{decision:?}").to_lowercase()}),
            Self::SendPush { app_id, text } => {
                json!({"type": "sendPush", "appId": app_id, "payload": text})
            }
        };
        v.to_string()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceChoice {
    pub id: String,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DeviceLocation {
    pub name: String,
    pub latitude: f64,
    pub longitude: f64,
}

/// The menus of the tools.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DeviceToolChoices {
    pub text_sizes: Vec<DeviceChoice>,
    /// The first one is chosen at the start.
    pub permissions: Vec<DeviceChoice>,
    /// Choosing one fills the fields and sets it at once.
    pub locations: Vec<DeviceLocation>,
}

fn choices(list: &[(&str, &str)]) -> Vec<DeviceChoice> {
    list.iter()
        .map(|(id, label)| DeviceChoice {
            id: (*id).into(),
            label: (*label).into(),
        })
        .collect()
}

#[uniffi::export]
pub fn device_tool_choices() -> DeviceToolChoices {
    DeviceToolChoices {
        text_sizes: choices(&[
            ("small", "Small"),
            ("default", "Default"),
            ("large", "Large"),
            ("extra-large", "Extra large"),
        ]),
        permissions: choices(&[
            ("camera", "Camera"),
            ("microphone", "Microphone"),
            ("photos", "Photos"),
            ("contacts", "Contacts"),
            ("calendar", "Calendar"),
            ("reminders", "Reminders"),
            ("location", "Location"),
            ("notifications", "Notifications"),
            ("motion", "Motion"),
            ("media-library", "Media library"),
            ("faceid", "Face ID"),
        ]),
        locations: [
            ("San Francisco", 37.7749, -122.4194),
            ("New York", 40.7128, -74.006),
            ("London", 51.5074, -0.1278),
            ("Stockholm", 59.3293, 18.0686),
            ("Tokyo", 35.6762, 139.6503),
        ]
        .map(|(name, latitude, longitude)| DeviceLocation {
            name: name.into(),
            latitude,
            longitude,
        })
        .into(),
    }
}

/// The fields Latitude and Longitude. `None`: "Set" is off.
#[uniffi::export]
pub fn device_location_input(latitude: String, longitude: String) -> Option<DeviceAction> {
    let read = |s: &str, max: f64| {
        let v: f64 = swift::trim_spaces(s).parse().ok()?;
        (v.abs() <= max).then_some(v)
    };
    Some(DeviceAction::SetLocation {
        latitude: read(&latitude, 90.0)?,
        longitude: read(&longitude, 180.0)?,
    })
}

/// The app of a permission: the one typed, else the one in front. `None`: the buttons are off.
#[uniffi::export]
pub fn device_permission_app(typed: String, foreground_app: Option<String>) -> Option<String> {
    let typed = swift::trim_spaces(&typed);
    let app = if typed.is_empty() {
        foreground_app.unwrap_or_default()
    } else {
        typed.into()
    };
    (!app.is_empty()).then_some(app)
}

/// "Rotate device": send `input`, and take `orientation` once it worked.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DeviceRotation {
    pub orientation: String,
    pub input: DeviceInput,
}

#[uniffi::export]
pub fn rotate_device(orientation: String) -> DeviceRotation {
    let (next, key) = if orientation == "portrait" {
        ("landscapeLeft", "rotateLeft")
    } else {
        ("portrait", "portrait")
    };
    DeviceRotation {
        orientation: next.into(),
        input: DeviceInput::Key { key: key.into() },
    }
}

/// Written from `DeviceSurfaceViews.swift`.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn actions_on_the_wire() {
        let app_id = || "a.b".to_string();
        for (action, body) in [
            (
                DeviceAction::LaunchApp {
                    app_id: app_id(),
                    relaunch: false,
                },
                r#"{"appId":"a.b","type":"launchApp"}"#,
            ),
            (
                DeviceAction::LaunchApp {
                    app_id: app_id(),
                    relaunch: true,
                },
                r#"{"appId":"a.b","relaunch":true,"type":"launchApp"}"#,
            ),
            (
                DeviceAction::SetReduceMotion { on: true },
                r#"{"setting":"reduceMotion","type":"setToggle","value":true}"#,
            ),
            (
                DeviceAction::SetPermission {
                    app_id: app_id(),
                    permission: "faceid".into(),
                    decision: DevicePermissionDecision::Revoke,
                },
                r#"{"appId":"a.b","decision":"revoke","permission":"faceid","type":"setPermission"}"#,
            ),
            (
                DeviceAction::SendPush {
                    app_id: app_id(),
                    text: "hi".into(),
                },
                r#"{"appId":"a.b","payload":"hi","type":"sendPush"}"#,
            ),
            (DeviceAction::ClearLocation, r#"{"type":"clearLocation"}"#),
        ] {
            assert_eq!(action.json(), body);
        }
    }

    #[test]
    fn fields_are_checked() {
        let at = |a: &str, b: &str| device_location_input(a.into(), b.into());
        assert_eq!(
            at(" 48.85 ", "2").unwrap().json(),
            r#"{"latitude":48.85,"longitude":2,"type":"setLocation"}"#
        );
        assert_eq!(at("91", "0"), None);
        assert_eq!(at("0", "-181"), None);
        assert_eq!(at("", "0"), None);
        let app = |t: &str, f: Option<&str>| device_permission_app(t.into(), f.map(Into::into));
        assert_eq!(app(" x ", Some("y")).as_deref(), Some("x"));
        assert_eq!(app(" ", Some("y")).as_deref(), Some("y"));
        assert_eq!(app("", None), None);
        let c = device_tool_choices();
        assert_eq!(
            (c.text_sizes.len(), c.permissions.len(), c.locations.len()),
            (4, 11, 5)
        );
    }

    #[test]
    fn rotation_goes_back_and_forth() {
        let r = rotate_device("portrait".into());
        assert_eq!(r.orientation, "landscapeLeft");
        assert_eq!(r.input.json(), r#"{"key":"rotateLeft","type":"key"}"#);
        assert_eq!(rotate_device(r.orientation).orientation, "portrait");
    }
}
