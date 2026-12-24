//! Status and settings of remote desktop on a machine (`JumpspaceAPI.swift`).

use crate::logic::machine_words::{machine_word, words};
use std::collections::HashMap;
use std::sync::Arc;

use serde_json::{Map, Value, json};

use super::packets::{self, DesktopDisplay};
use super::setup::DesktopPermission;
use crate::client::FondationClient;
use crate::logic::calls::{Answer, DaemonCalls};
use crate::logic::drivers::job;
use crate::logic::fields::Fields;
use crate::logic::{percent, swift};

const TIMEOUT_MS: u64 = 10_000;

/// A session under way.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopSessionInfo {
    pub id: String,
    pub device: String,
    pub since_ms: i64,
    /// How it came: "Fondation Connect", "Network" or "This Mac".
    pub via_label: String,
}

/// A device that may control the machine through Fondation Connect.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopDevice {
    pub id: String,
    pub name: String,
    /// `ios`, `ipados`, `macos`, `android`, `windows`; empty when unknown.
    pub platform: String,
    /// Each session waits for an answer on the machine.
    pub ask: bool,
    /// Unix milliseconds; 0: unknown, never.
    pub added_ms: i64,
    pub last_ms: i64,
}

/// An older entry of the same device (installed again).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopStaleDevice {
    pub id: String,
    pub name: String,
    pub added_ms: i64,
}

/// A device that waits for an answer on the machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopRequest {
    /// Id of the session.
    pub id: String,
    pub name: String,
    /// The same words on every surface.
    pub title: String,
    pub device_id: Option<String>,
    pub platform: String,
    pub via: String,
    pub known: bool,
    /// "Always allow" can be offered.
    pub can_always: bool,
    pub at_ms: i64,
    /// Clock of the machine.
    pub deadline_ms: i64,
    pub stale: Option<DesktopStaleDevice>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopStatus {
    pub enabled: bool,
    pub ask_each_time: bool,
    /// `connected`, `not_running` or `unavailable`.
    pub helper: String,
    /// None: the machine does not say.
    pub missing_permissions: Option<Vec<DesktopPermission>>,
    pub displays: Vec<DesktopDisplay>,
    pub sessions: Vec<DesktopSessionInfo>,
    pub devices: Vec<DesktopDevice>,
    /// The most recent first.
    pub requests: Vec<DesktopRequest>,
    /// Empty: older daemon.
    pub mac_name: String,
    /// Last "Show on Mac" of a device, 0: never. The app of the machine opens the setup once per
    /// new value.
    pub setup_asked_ms: i64,
}

fn device(f: Fields) -> Option<DesktopDevice> {
    Some(DesktopDevice {
        id: f.text("id")?,
        name: f.text("name").unwrap_or("Device".into()),
        platform: f.text("platform").unwrap_or_default(),
        ask: f.flag("ask").unwrap_or(true),
        added_ms: f.int("added_ms").unwrap_or(0),
        last_ms: f.int("last_ms").unwrap_or(0),
    })
}

fn session(f: Fields) -> Option<DesktopSessionInfo> {
    Some(DesktopSessionInfo {
        id: f.text("id")?,
        device: f.text("device").unwrap_or("Device".into()),
        since_ms: f.int("since_ms").unwrap_or(0),
        via_label: words(match f.text("via").as_deref() {
            Some("tunnel") => "Fondation Connect",
            Some("token") => "Network",
            _ => "This Mac",
        }),
    })
}

fn request(f: Fields) -> Option<DesktopRequest> {
    let name = f.text("name").unwrap_or("Device".into());
    let device_id = f.text("device_id");
    Some(DesktopRequest {
        id: f.text("session").or_else(|| f.text("id"))?,
        title: desktop_request_title(name.clone()),
        name,
        platform: f.text("platform").unwrap_or_default(),
        via: f.text("via").unwrap_or("tunnel".into()),
        known: f.flag("known").unwrap_or(false),
        can_always: f.flag("can_always").unwrap_or(device_id.is_some()),
        at_ms: f.int("at_ms").unwrap_or(0),
        deadline_ms: f.int("deadline_ms").unwrap_or(0),
        stale: f.object("stale").and_then(|f| {
            Some(DesktopStaleDevice {
                id: f.text("id")?,
                name: f.text("name").unwrap_or("Device".into()),
                added_ms: f.int("added_ms").unwrap_or(0),
            })
        }),
        device_id,
    })
}

pub(crate) fn parse_status(body: &str) -> Option<DesktopStatus> {
    let o = swift::json_object(body)?;
    let f = Fields(&o);
    let missing = |p: Fields| {
        let screen = p
            .flag("screenRecording")
            .or(p.flag("screen_recording"))
            .unwrap_or(false);
        [
            (screen, DesktopPermission::ScreenRecording),
            (
                p.flag("accessibility").unwrap_or(false),
                DesktopPermission::Accessibility,
            ),
        ]
        .into_iter()
        .filter_map(|(granted, p)| (!granted).then_some(p))
        .collect()
    };
    let mut requests = f.list("requests", request).unwrap_or_default();
    // An older daemon listed refused devices there, without a deadline.
    requests.retain(|r| r.deadline_ms > 0);
    Some(DesktopStatus {
        enabled: f.flag("enabled").unwrap_or(false),
        ask_each_time: f.flag("ask_each_time").unwrap_or(true),
        helper: f.text("helper").unwrap_or("unavailable".into()),
        missing_permissions: f.object("permissions").map(missing),
        displays: packets::displays(f.get("displays")),
        sessions: f.list("sessions", session).unwrap_or_default(),
        devices: f.list("devices", device).unwrap_or_default(),
        requests,
        mac_name: f.text("mac_name").unwrap_or_default(),
        setup_asked_ms: f.int("setup_asked_ms").unwrap_or(0),
    })
}

/// "<device> wants to control this Mac".
#[uniffi::export]
pub fn desktop_request_title(device: String) -> String {
    let name = swift::trim(&device);
    let name = if name.is_empty() { "A device" } else { name };
    format!(
        "{name} wants to control this {mac}",
        mac = machine_word(None)
    )
}

/// Which drawing stands for a device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DeviceSymbol {
    Tablet,
    Phone,
    Laptop,
    Headset,
    Desktop,
    Server,
}

/// `Tablet` is `ipad`, `Phone` `iphone`, `Laptop` `laptopcomputer`, `Headset` `visionpro`.
#[uniffi::export]
pub fn desktop_device_symbol(platform: String, name: String) -> DeviceSymbol {
    let (p, n) = (platform.to_lowercase(), name.to_lowercase());
    if p.contains("ipad") || n.contains("ipad") {
        DeviceSymbol::Tablet
    } else if p.contains("ios")
        || p.contains("iphone")
        || n.contains("iphone")
        || p.contains("android")
    {
        DeviceSymbol::Phone
    } else if p.contains("mac") || n.contains("mac") {
        DeviceSymbol::Laptop
    } else if p.contains("vision") {
        DeviceSymbol::Headset
    } else {
        DeviceSymbol::Desktop
    }
}

/// Names to show, by id: two devices of the same name are told apart. `short_dates`: `added_ms` of
/// each device as "Dec 17", in the same order.
#[uniffi::export]
pub fn desktop_device_names(
    devices: Vec<DesktopDevice>,
    short_dates: Vec<String>,
) -> HashMap<String, String> {
    let mut counts: HashMap<String, usize> = HashMap::new();
    for d in &devices {
        *counts.entry(d.name.to_lowercase()).or_default() += 1;
    }
    let label = |(i, d): (usize, &DesktopDevice)| {
        let label = match short_dates.get(i) {
            _ if counts[&d.name.to_lowercase()] < 2 => d.name.clone(),
            Some(date) if d.added_ms > 0 => format!("{} (added {date})", d.name),
            _ => format!("{} ({})", d.name, swift::prefix(&d.id, 6)),
        };
        (d.id.clone(), label)
    };
    devices.iter().enumerate().map(label).collect()
}

/// A change of the settings. What is left out stays.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct DesktopSettingsChange {
    /// Off ends every session.
    #[uniffi(default = None)]
    pub enabled: Option<bool>,
    #[uniffi(default = None)]
    pub ask_each_time: Option<bool>,
    #[uniffi(default = None)]
    pub allow_device: Option<DesktopDevice>,
    /// Ends the sessions of that device.
    #[uniffi(default = None)]
    pub revoke_device: Option<String>,
    #[uniffi(default = None)]
    pub device_ask: Option<DesktopDeviceAsk>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopDeviceAsk {
    pub id: String,
    pub ask: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopSettingsAnswer {
    /// Set when the machine took the change.
    pub enabled: Option<bool>,
    pub ask_each_time: Option<bool>,
    /// Text to show when it did not.
    pub failure: Option<String>,
}

fn settings_body(c: DesktopSettingsChange) -> String {
    let mut o = Map::new();
    let mut put = |key: &str, v: Option<Value>| {
        if let Some(v) = v {
            o.insert(key.into(), v);
        }
    };
    put("enabled", c.enabled.map(Value::from));
    put("ask_each_time", c.ask_each_time.map(Value::from));
    put(
        "allow_device",
        c.allow_device
            .map(|d| json!({"id": d.id, "name": d.name, "platform": d.platform, "ask": d.ask})),
    );
    put("revoke_device", c.revoke_device.map(Value::from));
    put(
        "device_ask",
        c.device_ask.map(|d| json!({"id": d.id, "ask": d.ask})),
    );
    Value::Object(o).to_string()
}

fn settings_answer(answer: &Answer) -> DesktopSettingsAnswer {
    let failed = |text: &str| DesktopSettingsAnswer {
        enabled: None,
        ask_each_time: None,
        failure: Some(text.into()),
    };
    match answer.status {
        0 => failed("The machine did not answer."),
        403 => failed(&words(
            "Remote desktop can only be changed on the Mac itself.",
        )),
        404 => failed("This version of Fondation's daemon has no remote desktop."),
        _ if answer.ok() => {
            let o = swift::json_object(&answer.body).unwrap_or_default();
            let f = Fields(&o);
            match (f.flag("enabled"), f.flag("ask_each_time")) {
                (Some(enabled), Some(ask)) => DesktopSettingsAnswer {
                    enabled: Some(enabled),
                    ask_each_time: Some(ask),
                    failure: None,
                },
                _ => failed("Unexpected answer from the daemon."),
            }
        }
        code => match swift::trim(&answer.body) {
            "" => failed(&format!("The daemon answered {code}.")),
            text => failed(text),
        },
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopDecision {
    AllowOnce,
    Always,
    Deny,
}

fn answer_body(session: &str, decision: DesktopDecision, replace: Option<String>) -> String {
    let decision = match decision {
        DesktopDecision::AllowOnce => "allow_once",
        DesktopDecision::Always => "always",
        DesktopDecision::Deny => "deny",
    };
    let mut o = json!({"session": session, "decision": decision});
    if let Some(id) = replace {
        o["replace"] = id.into();
    }
    o.to_string()
}

async fn done(
    client: &Arc<FondationClient>,
    method: &'static str,
    path: String,
    body: Option<String>,
) -> bool {
    job(client, |c| async move {
        c.call(method, path, body, TIMEOUT_MS).await.ok()
    })
    .await
    .unwrap_or(false)
}

#[uniffi::export]
impl FondationClient {
    /// `None`: no answer, or a daemon without remote desktop.
    pub async fn desktop_status(self: Arc<Self>) -> Option<DesktopStatus> {
        let path = "/api/desktop/status".to_string();
        let answer = job(&self, |c| async move {
            c.call("GET", path, None, TIMEOUT_MS).await
        })
        .await?;
        (answer.status == 200)
            .then(|| parse_status(&answer.body))
            .flatten()
    }

    /// Refused through Fondation Connect: only on the machine itself.
    pub async fn update_desktop_settings(
        self: Arc<Self>,
        change: DesktopSettingsChange,
    ) -> DesktopSettingsAnswer {
        let answer = job(&self, |c| async move {
            let path = "/api/desktop/settings".to_string();
            c.call("PUT", path, Some(settings_body(change)), TIMEOUT_MS)
                .await
        })
        .await;
        settings_answer(&answer.unwrap_or_default())
    }

    /// `replace`: the older entry of the same device, to remove with "Always allow". `false`:
    /// already answered, too late, or no answer.
    pub async fn answer_desktop_request(
        self: Arc<Self>,
        session: String,
        decision: DesktopDecision,
        replace: Option<String>,
    ) -> bool {
        let body = answer_body(&session, decision, replace);
        done(
            &self,
            "POST",
            "/api/desktop/requests/answer".into(),
            Some(body),
        )
        .await
    }

    /// Ends every session.
    pub async fn stop_desktop_sessions(self: Arc<Self>) -> bool {
        done(&self, "POST", "/api/desktop/stop".into(), Some("{}".into())).await
    }

    /// "Show on Mac": its app opens the setup within about 2 s, if it runs.
    pub async fn show_desktop_setup(self: Arc<Self>) -> bool {
        done(
            &self,
            "POST",
            "/api/desktop/setup/show".into(),
            Some("{}".into()),
        )
        .await
    }

    /// The daemon forgets the presence key of a device. Only on the machine itself.
    pub async fn forget_presence_key(self: Arc<Self>, device_id: String) -> bool {
        let id = percent::encode(&device_id, "-._~");
        done(&self, "DELETE", format!("/api/presence/{id}"), None).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn status_lists_allowed_devices_and_requests() {
        let s = parse_status(r#"{"enabled":true,"ask_each_time":true,"helper":"connected","displays":[],"sessions":[{"id":"x","via":"tunnel"},{"id":"y"}],"mac_name":"Studio","devices":[{"id":"d1","name":"iPad","platform":"ipados","ask":false,"added_ms":1000,"last_ms":2000}],"requests":[{"id":"s1","session":"s1","name":"iPhone","device_id":"d2","platform":"ios","via":"tunnel","known":false,"can_always":true,"at_ms":5,"deadline_ms":120005,"stale":{"id":"d0","name":"iPhone","added_ms":7}}]}"#).unwrap();
        assert_eq!(s.mac_name, "Studio");
        assert_eq!(
            s.devices,
            [DesktopDevice {
                id: "d1".into(),
                name: "iPad".into(),
                platform: "ipados".into(),
                ask: false,
                added_ms: 1000,
                last_ms: 2000
            }]
        );
        let r = &s.requests[0];
        assert_eq!((r.id.as_str(), r.device_id.as_deref()), ("s1", Some("d2")));
        assert!(r.can_always && !r.known);
        assert_eq!(r.stale.as_ref().unwrap().id, "d0");
        assert_eq!(r.title, "iPhone wants to control this Mac");
        assert_eq!(s.sessions[0].via_label, "Fondation Connect");
        assert_eq!(s.sessions[1].via_label, "This Mac");
        assert_eq!(s.missing_permissions, None);

        // An older daemon: no lists, or refused devices without a deadline.
        let old = parse_status(r#"{"enabled":false}"#).unwrap();
        assert!(old.devices.is_empty() && old.requests.is_empty() && old.ask_each_time);
        assert_eq!(old.helper, "unavailable");
        let older = parse_status(r#"{"enabled":true,"devices":[{"id":"d1","name":"iPad"}],"requests":[{"id":"d2","name":"iPhone","at_ms":5}],"permissions":{"screen_recording":true}}"#).unwrap();
        assert!(older.requests.is_empty());
        assert!(
            older.devices[0].ask,
            "allowed before Always allow: keeps asking"
        );
        assert_eq!(
            older.missing_permissions,
            Some(vec![DesktopPermission::Accessibility])
        );
    }

    #[test]
    fn duplicate_device_names_are_told() {
        let d = |id: &str, name: &str, added_ms| DesktopDevice {
            id: id.into(),
            name: name.into(),
            platform: String::new(),
            ask: true,
            added_ms,
            last_ms: 0,
        };
        let devices = vec![
            d("aaaaaaaa", "iPhone", 1_734_000_000_000),
            d("bbbbbbbb", "iphone", 0),
            d("c", "iPad", 0),
        ];
        let dates = vec!["Dec 12".into(), "Jan 1".into(), "Jan 1".into()];
        let names = desktop_device_names(devices, dates);
        assert_eq!(names["aaaaaaaa"], "iPhone (added Dec 12)");
        assert_eq!(names["bbbbbbbb"], "iphone (bbbbbb)");
        assert_eq!(names["c"], "iPad");
    }

    /// Written from `DesktopDevice.symbol`, with Android and Windows beside it.
    #[test]
    fn symbols_come_from_the_platform_then_the_name() {
        let s = |p: &str, n: &str| desktop_device_symbol(p.into(), n.into());
        assert_eq!(s("ipados", "x"), DeviceSymbol::Tablet);
        assert_eq!(s("ios", "My iPad"), DeviceSymbol::Tablet);
        assert_eq!(s("ios", "x"), DeviceSymbol::Phone);
        assert_eq!(s("", "MacBook"), DeviceSymbol::Laptop);
        assert_eq!(s("visionOS", "x"), DeviceSymbol::Headset);
        assert_eq!(s("android", "Pixel"), DeviceSymbol::Phone);
        assert_eq!(s("windows", "PC"), DeviceSymbol::Desktop);
        assert_eq!(
            desktop_request_title(" ".into()),
            "A device wants to control this Mac"
        );
    }

    /// Written from `updateDesktopSettings` and `answerDesktopRequest`.
    #[test]
    fn settings_and_answers_on_the_wire() {
        let body = settings_body(DesktopSettingsChange {
            enabled: Some(true),
            device_ask: Some(DesktopDeviceAsk {
                id: "d".into(),
                ask: false,
            }),
            ..Default::default()
        });
        assert_eq!(
            body,
            r#"{"device_ask":{"ask":false,"id":"d"},"enabled":true}"#
        );
        assert_eq!(
            answer_body("s", DesktopDecision::Always, Some("old".into())),
            r#"{"decision":"always","replace":"old","session":"s"}"#
        );
        let failure = |status, body: &str| settings_answer(&Answer::new(status, body)).failure;
        assert_eq!(
            failure(200, r#"{"enabled":true,"ask_each_time":false}"#),
            None
        );
        for (status, body, text) in [
            (200, "{}", "Unexpected answer from the daemon."),
            (
                403,
                "",
                "Remote desktop can only be changed on the Mac itself.",
            ),
            (
                404,
                "",
                "This version of Fondation's daemon has no remote desktop.",
            ),
            (500, " no \n", "no"),
            (500, "", "The daemon answered 500."),
        ] {
            assert_eq!(failure(status, body).as_deref(), Some(text));
        }
    }
}
