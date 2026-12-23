//! The routes of a device (`FondationAPI+Devices.swift`, `DeviceLive.swift`).

use std::sync::Arc;

use sha2::{Digest, Sha256};

use super::actions::DeviceAction;
use super::touch::DeviceInput;
use super::wall::DeviceInfo;
use crate::client::FondationClient;
use crate::logic::calls::{Answer, DaemonCalls};
use crate::logic::drivers::job;
use crate::logic::fields::Fields;
use crate::logic::{percent, swift};
use crate::request::{HttpHeader, QueryItem, RequestMethod};
use crate::transfer::BytesOptions;

const TIMEOUT_MS: u64 = 60_000;
const INPUT_TIMEOUT_MS: u64 = 300_000;
const INSTALL_TIMEOUT_MS: u64 = 600_000;
const UNREACHABLE: &str = "The device host is unreachable.";
const MAX_IMAGE: u64 = 32 << 20;

pub(crate) fn path(id: &str, tail: &str) -> String {
    format!("/api/devices/{}/{tail}", percent::encode(id, "-._~"))
}

/// `error` of a JSON body.
fn error_field(body: &str) -> Option<String> {
    let o = swift::json_object(body)?;
    swift::str_of(&o, "error").map(str::to_string)
}

/// The list of the machine's devices.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Discovery {
    pub devices: Vec<DeviceInfo>,
    pub warning: Option<String>,
}

/// `None`: the machine did not answer. Keep the last list then.
pub(crate) async fn discover(calls: &dyn DaemonCalls) -> Option<Discovery> {
    let get = |p: &str| calls.call("GET", p.into(), None, TIMEOUT_MS);
    let read = |body: &str| {
        let o = swift::json_object(body)?;
        Some(Discovery {
            devices: Fields(&o).list("devices", DeviceInfo::read)?,
            warning: Fields(&o).text("warning"),
        })
    };
    if let Some(d) = read(&get("/api/devices/discovery").await.body) {
        return Some(d);
    }
    let list: serde_json::Value = serde_json::from_str(&get("/api/devices").await.body).ok()?;
    let devices = list
        .as_array()?
        .iter()
        .map(|v| DeviceInfo::read(Fields::of(v)?))
        .collect::<Option<_>>()?;
    Some(Discovery {
        devices,
        warning: None,
    })
}

/// A device host of Settings > Devices.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceHost {
    pub id: String,
    /// `ssh`, `simlock` or `expo`.
    pub kind: String,
    /// "SSH", "Simlock", "Expo".
    pub kind_title: String,
    pub label: String,
    pub reachable: bool,
    /// "Connected" or "Unreachable".
    pub status_label: String,
    pub message: Option<String>,
    /// Seen only: the live screen works on that machine alone.
    pub devices: Vec<DeviceInfo>,
}

pub(crate) fn parse_hosts(body: &str) -> Option<Vec<DeviceHost>> {
    let o = swift::json_object(body)?;
    Fields(&o).list("hosts", |f| {
        let kind = f.text("kind")?;
        let reachable = f.text("status")? == "ready";
        Some(DeviceHost {
            id: f.text("id")?,
            kind_title: match kind.as_str() {
                "ssh" => "SSH",
                "simlock" => "Simlock",
                "expo" => "Expo",
                other => other,
            }
            .into(),
            kind,
            label: f.text("label")?,
            reachable,
            status_label: if reachable {
                "Connected"
            } else {
                "Unreachable"
            }
            .into(),
            message: f.text("message"),
            devices: f.list("devices", DeviceInfo::read)?,
        })
    })
}

/// `refresh`: the machine asks its hosts again, which may take seconds.
pub(crate) async fn hosts(calls: &dyn DaemonCalls, refresh: bool) -> Option<Vec<DeviceHost>> {
    let query = if refresh { "?refresh=1" } else { "" };
    let path = format!("/api/devices/hosts{query}");
    let answer = calls.call("GET", path, None, TIMEOUT_MS).await;
    (answer.status == 200)
        .then(|| parse_hosts(&answer.body))
        .flatten()
}

/// The error of a POST; none when it worked.
fn post_error(answer: &Answer) -> Option<String> {
    match answer.status {
        0 => Some(UNREACHABLE.into()),
        _ if answer.ok() => None,
        code => {
            Some(
                error_field(&answer.body).unwrap_or_else(|| match swift::trim(&answer.body) {
                    "" => format!("Device action failed ({code})."),
                    text => text.into(),
                }),
            )
        }
    }
}

pub(crate) async fn post(calls: &dyn DaemonCalls, path: String, body: String) -> Option<String> {
    post_error(&calls.call("POST", path, Some(body), TIMEOUT_MS).await)
}

fn input_error(answer: &Answer) -> Option<String> {
    match answer.status {
        0 => Some(UNREACHABLE.into()),
        _ if answer.ok() => None,
        code => Some(error_field(&answer.body).unwrap_or_else(|| match code {
            404 => "This Fondation host does not support device input yet.".into(),
            _ => format!("Device input failed ({code})."),
        })),
    }
}

/// The tools that send input to devices.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceToolchain {
    /// Taps, swipes and text work.
    pub input: bool,
    pub tool_installed: bool,
    pub tool_version: Option<String>,
    pub tool_reason: Option<String>,
    pub android_available: bool,
    pub android_reason: Option<String>,
    pub agent_access: Option<bool>,
}

fn parse_toolchain(body: &str) -> Option<DeviceToolchain> {
    let o = swift::json_object(body)?;
    let f = Fields(&o);
    let (tool, android) = (f.object("agentDevice")?, f.object("android")?);
    Some(DeviceToolchain {
        input: f.flag("input")?,
        tool_installed: tool.flag("installed")?,
        tool_version: tool.text("version"),
        tool_reason: tool.text("reason"),
        android_available: android.flag("available")?,
        android_reason: android.text("reason"),
        agent_access: f.flag("agentAccess"),
    })
}

pub(crate) async fn toolchain(calls: &dyn DaemonCalls) -> Option<DeviceToolchain> {
    let path = "/api/devices/toolchain".to_string();
    let answer = calls.call("GET", path, None, TIMEOUT_MS).await;
    (answer.status == 200)
        .then(|| parse_toolchain(&answer.body))
        .flatten()
}

/// Installs the pinned version with npm. The error, or none.
pub(crate) async fn install_tools(calls: &dyn DaemonCalls) -> Option<String> {
    let path = "/api/devices/toolchain/install".to_string();
    let answer = calls.call("POST", path, None, INSTALL_TIMEOUT_MS).await;
    match answer.status {
        0 => Some(UNREACHABLE.into()),
        _ if answer.ok() => None,
        code => {
            Some(error_field(&answer.body).unwrap_or_else(|| format!("Install failed ({code}).")))
        }
    }
}

/// The device an agent opened last.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Focus {
    pub device_id: String,
    pub at: i64,
}

pub(crate) async fn focus(calls: &dyn DaemonCalls) -> Option<Focus> {
    let path = "/api/devices/focus".to_string();
    let answer = calls.call("GET", path, None, TIMEOUT_MS).await;
    let o = swift::json_object(&answer.body)?;
    let f = Fields(&o);
    Some(Focus {
        device_id: f.text("device_id").or_else(|| f.text("deviceId"))?,
        at: f.int("at")?,
    })
}

/// What the machine reads on a device.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct DeviceDetail {
    /// `light` or `dark`. None: unknown, the control is off.
    pub appearance: Option<String>,
    /// `small`, `default`, `large`, `extra-large`.
    pub text_size: Option<String>,
    pub increase_contrast: Option<bool>,
    pub reduce_motion: Option<bool>,
    pub foreground_app: Option<String>,
}

/// One line of the event log.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceEvent {
    pub id: u64,
    pub at_ms: i64,
    pub summary: String,
    pub ok: bool,
}

fn parse_detail(body: &str) -> Option<DeviceDetail> {
    let o = swift::json_object(body)?;
    let s = Fields(&o).object("settings")?;
    Some(DeviceDetail {
        appearance: s.text("appearance"),
        text_size: s.text("text_size"),
        increase_contrast: s.flag("increase_contrast"),
        reduce_motion: s.flag("reduce_motion"),
        foreground_app: Fields(&o).text("foreground_app"),
    })
}

fn parse_events(body: &str) -> Option<Vec<DeviceEvent>> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let read = |v| {
        let f = Fields::of(v)?;
        Some(DeviceEvent {
            id: f.int("id")?.try_into().ok()?,
            at_ms: f.int("ts_ms")?,
            summary: f.text("summary")?,
            ok: f.flag("ok")?,
        })
    };
    v.as_array()?.iter().map(read).collect()
}

/// The next picture of a device without video.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Picture {
    New { data: Vec<u8>, tag: String },
    Unchanged,
    Failed,
}

async fn image(
    client: &FondationClient,
    path: String,
    query: Vec<QueryItem>,
    idle_ms: u64,
) -> Option<(u16, Vec<HttpHeader>, Vec<u8>)> {
    let options = BytesOptions {
        idle_timeout_ms: Some(idle_ms),
        any_status: true,
        max_in_memory: Some(MAX_IMAGE),
        ..Default::default()
    };
    let answer = client
        .request_bytes(RequestMethod::Get, path, query, None, options, None)
        .await
        .ok()?;
    Some((
        answer.status,
        answer.headers,
        answer.data.unwrap_or_default(),
    ))
}

/// Waits up to `wait_ms` for a picture other than `since`.
pub(crate) async fn next_picture(
    client: &FondationClient,
    id: &str,
    since: Option<String>,
    wait_ms: u64,
) -> Picture {
    let mut query = vec![QueryItem {
        name: "waitMs".into(),
        value: wait_ms.to_string(),
    }];
    query.extend(since.map(|value| QueryItem {
        name: "since".into(),
        value,
    }));
    match image(client, path(id, "frame"), query, wait_ms + 20_000).await {
        Some((200, headers, data)) => {
            let tag = headers.iter().find(|h| h.name.eq_ignore_ascii_case("etag"));
            Picture::New {
                tag: tag.map_or("", |h| h.value.trim_matches('"')).into(),
                data,
            }
        }
        Some((304, ..)) => Picture::Unchanged,
        // An older daemon: a plain capture.
        Some((404, ..)) => match image(client, path(id, "screenshot"), vec![], TIMEOUT_MS).await {
            Some((200..300, _, data)) => Picture::New {
                tag: Sha256::digest(&data)[..8]
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect(),
                data,
            },
            _ => Picture::Failed,
        },
        _ => Picture::Failed,
    }
}

/// A capture to save, or why there is none.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceScreenshot {
    pub png: Option<Vec<u8>>,
    /// "iPhone-16-1734000000000.png".
    pub file_name: String,
    pub error: Option<String>,
}

fn screenshot_name(device: &str, now_ms: i64) -> String {
    let safe: String = device
        .chars()
        .map(|c| match c {
            '-' => '-',
            c if swift::is_letter(c) || swift::is_number(c) => c,
            _ => '-',
        })
        .collect();
    format!("{safe}-{now_ms}.png")
}

#[uniffi::export]
impl FondationClient {
    /// `None`: keep what is shown.
    pub async fn device_detail(self: Arc<Self>, id: String) -> Option<DeviceDetail> {
        let path = path(&id, "detail");
        let get = job(&self, |c| async move {
            c.call("GET", path, None, TIMEOUT_MS).await
        });
        parse_detail(&get.await?.body)
    }

    /// The oldest first. `None`: keep what is shown. The tools read it again every 3 s, a tile of
    /// the wall every 10 s.
    pub async fn device_events(self: Arc<Self>, id: String) -> Option<Vec<DeviceEvent>> {
        let path = path(&id, "events");
        let get = job(&self, |c| async move {
            c.call("GET", path, None, TIMEOUT_MS).await
        });
        parse_events(&get.await?.body)
    }

    /// Does something on the device. The error, or none. Read the detail and the events after it.
    pub async fn device_action(
        self: Arc<Self>,
        id: String,
        action: DeviceAction,
    ) -> Option<String> {
        let path = path(&id, "action");
        job(
            &self,
            |c| async move { post(&c, path, action.json()).await },
        )
        .await
        .unwrap_or_else(|| Some(UNREACHABLE.into()))
    }

    /// "Save screenshot": the app writes the file in its downloads.
    pub async fn device_screenshot(
        self: Arc<Self>,
        id: String,
        name: String,
        now_ms: i64,
    ) -> DeviceScreenshot {
        let shot = image(&self, path(&id, "screenshot"), vec![], TIMEOUT_MS).await;
        let (png, error) = match shot {
            Some((200..300, _, data)) if !data.is_empty() => (Some(data), None),
            Some((status, ..)) => (
                None,
                Some(format!("Screenshot capture failed ({status}). Try again.")),
            ),
            None => (
                None,
                Some("Screenshot capture failed. Try again.".to_string()),
            ),
        };
        DeviceScreenshot {
            png,
            file_name: screenshot_name(&name, now_ms),
            error,
        }
    }
}

/// Input of one device, in the order of the calls: a text then Return, a tap then a swipe.
#[derive(uniffi::Object)]
pub struct DeviceInputs {
    client: Arc<FondationClient>,
    device: String,
    turn: tokio::sync::Mutex<()>,
}

#[uniffi::export]
impl DeviceInputs {
    #[uniffi::constructor]
    pub fn new(client: Arc<FondationClient>, device: String) -> Self {
        DeviceInputs {
            client,
            device,
            turn: tokio::sync::Mutex::new(()),
        }
    }

    /// The error, or none.
    pub async fn send(&self, input: DeviceInput) -> Option<String> {
        // Fair: the calls pass one by one, the oldest first.
        let _turn = self.turn.lock().await;
        let path = path(&self.device, "input");
        let answer = job(&self.client, |c| async move {
            c.call("POST", path, Some(input.json()), INPUT_TIMEOUT_MS)
                .await
        })
        .await;
        input_error(&answer.unwrap_or_default())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    #[test]
    fn decodes_ready_and_unreachable_hosts() {
        let list = parse_hosts(r#"{"hosts":[
          {"id":"ssh://ci@mini","kind":"ssh","label":"mini","status":"ready","message":null,
           "devices":[{"id":"A","name":"iPhone","platform":"ios","runtime":"iOS 27.2","state":"Booted","is_available":true}]},
          {"id":"s1","kind":"simlock","label":"Lab gateway","status":"unreachable","message":"The gateway did not answer.","devices":[]}]}"#)
        .unwrap();
        assert_eq!(list.len(), 2);
        assert!(list[0].reachable && !list[1].reachable);
        assert_eq!(list[0].kind_title, "SSH");
        assert_eq!(list[0].devices[0].name, "iPhone");
        assert_eq!(list[1].kind_title, "Simlock");
        assert_eq!(list[1].status_label, "Unreachable");
        assert_eq!(
            list[1].message.as_deref(),
            Some("The gateway did not answer.")
        );
    }

    /// Written from the Swift calls.
    #[tokio::test]
    async fn an_older_machine_lists_its_devices_without_a_warning() {
        let run = |steps: Vec<(&'static str, u16, &str)>| {
            let s = Script::new(steps.into_iter().map(|(r, c, b)| (r, c, b.to_string())));
            async move {
                let d = discover(&s).await;
                s.done();
                d
            }
        };
        const NEW: &str = "GET /api/devices/discovery";
        const OLD: &str = "GET /api/devices";
        let dev = r#"{"id":"A","name":"n","platform":"ios","runtime":"r","state":"s","is_available":true}"#;
        let new = run(vec![(
            NEW,
            200,
            &format!(r#"{{"devices":[{dev}],"warning":"w"}}"#),
        )])
        .await;
        assert_eq!(new.unwrap().warning.as_deref(), Some("w"));
        let old = run(vec![(NEW, 404, ""), (OLD, 200, &format!("[{dev}]"))]).await;
        assert_eq!(old.unwrap().devices.len(), 1);
        assert_eq!(run(vec![(NEW, 0, ""), (OLD, 0, "")]).await, None);
    }

    #[test]
    fn errors_of_the_host() {
        let post = |s, b: &str| post_error(&Answer::new(s, b));
        assert_eq!(post(200, ""), None);
        assert_eq!(post(0, "").as_deref(), Some(UNREACHABLE));
        assert_eq!(post(500, r#"{"error":"no"}"#).as_deref(), Some("no"));
        assert_eq!(post(500, " x ").as_deref(), Some("x"));
        assert_eq!(
            post(500, "").as_deref(),
            Some("Device action failed (500).")
        );
        let input = |s, b: &str| input_error(&Answer::new(s, b));
        assert_eq!(
            input(503, "x").as_deref(),
            Some("Device input failed (503).")
        );
        assert!(
            input(404, "")
                .unwrap()
                .contains("does not support device input")
        );
        assert_eq!(input(204, ""), None);
    }

    #[test]
    fn details_events_and_tools() {
        let d = parse_detail(
            r#"{"settings":{"appearance":"dark","reduce_motion":true},"foreground_app":"a.b"}"#,
        )
        .unwrap();
        assert_eq!(
            (d.appearance.as_deref(), d.reduce_motion),
            (Some("dark"), Some(true))
        );
        assert_eq!(d.text_size, None);
        let e = parse_events(r#"[{"id":1,"ts_ms":5,"summary":"tap","ok":false}]"#).unwrap();
        assert_eq!((e[0].at_ms, e[0].ok), (5, false));
        let t = parse_toolchain(r#"{"input":false,"agentDevice":{"installed":false,"reason":"Install it"},"android":{"available":true}}"#).unwrap();
        assert_eq!(t.tool_reason.as_deref(), Some("Install it"));
        assert_eq!(screenshot_name("iPhone 16 (é)", 5), "iPhone-16--é--5.png");
        assert_eq!(path("a b/c", "frame"), "/api/devices/a%20b%2Fc/frame");
    }
}
