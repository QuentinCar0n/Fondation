//! The account as its screens show it: profile, devices, machines and machines that ask to join
//! (`AccountStore.reload`). The last answer is kept in the data folder, without any token, so a
//! screen opens with the real name and machines while the service answers.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use reqwest::Method;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::account::{AccountAuth, root_of};
use super::account_calls::{AccountError, PublicKeys, time_ms};
use super::certs;
use crate::client::FondationClient;

const SNAPSHOT_FILE: &str = "account-snapshot.json";
const HOSTS_FAILED: &str = "Could not load Fondation Connect environments.";
const NOT_AUTHORIZED: &str =
    "Your session does not have permission to manage Fondation Connect access.";

/// One way to sign in to the account.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct AccountIdentity {
    pub id: String,
    /// `email`, `apple`, `github`, `passkey`.
    pub provider: String,
    pub label: String,
    pub email: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct AccountProfile {
    pub id: String,
    pub display_name: String,
    pub email: String,
    pub root_device_id: String,
    /// Of the root this device pinned, not only the one the service names.
    pub root_fingerprint: String,
    pub identities: Vec<AccountIdentity>,
    pub device_id: String,
    /// This device may use the account; else it waits and shows `approval_code`.
    pub approved: bool,
    pub approval_code: String,
    /// Changes with each new photo; `None`: no photo.
    pub avatar_etag: Option<String>,
    pub plan: Option<String>,
}

/// A phone, a tablet or a computer signed in to the account.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct AccountDevice {
    pub id: String,
    pub name: String,
    pub platform: String,
    /// `approved`, `pending`, `denied`, `revoked`.
    pub status: String,
    /// Made here from the keys of the device: what its own screen shows.
    pub approval_code: String,
    pub created_at_ms: Option<i64>,
    pub approved_at_ms: Option<i64>,
    pub last_seen_at_ms: Option<i64>,
    pub is_current: bool,
}

/// A machine that runs fondationd: of the account, or asking to join it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct AccountHost {
    pub id: String,
    pub name: String,
    pub os: String,
    pub arch: String,
    pub version: String,
    /// Made here from the keys of the machine: what `fondationd connect link` shows.
    pub code: String,
    pub online: bool,
    pub requested_ip: Option<String>,
    pub created_at_ms: Option<i64>,
    pub approved_at_ms: Option<i64>,
    pub last_seen_at_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct AccountOverview {
    pub profile: AccountProfile,
    pub devices: Vec<AccountDevice>,
    pub hosts: Vec<AccountHost>,
    pub host_limit: Option<u32>,
    pub hosts_used: Option<u32>,
    /// Why the machines are missing; the rest of the account is good.
    pub hosts_error: Option<String>,
    /// Machines that wait to join the account.
    pub requests: Vec<AccountHost>,
}

/// Kept on disk: another service or another identity never shows it.
#[derive(Serialize, Deserialize)]
struct Snapshot {
    service_url: String,
    device_id: String,
    overview: AccountOverview,
}

fn text(v: &Value, k: &str) -> String {
    v[k].as_str().unwrap_or_default().to_string()
}

fn some_text(v: &Value, k: &str) -> Option<String> {
    v[k].as_str().filter(|t| !t.is_empty()).map(Into::into)
}

/// The code of a record: from its keys, never the one the service says.
fn code_of(v: &Value) -> String {
    PublicKeys::of(v).map(|k| k.code()).unwrap_or_default()
}

fn device_from(v: &Value) -> Option<AccountDevice> {
    Some(AccountDevice {
        id: v["id"].as_str()?.into(),
        name: text(v, "name"),
        platform: text(v, "platform"),
        status: text(v, "status"),
        approval_code: code_of(v),
        created_at_ms: time_ms(&v["created_at"]),
        approved_at_ms: time_ms(&v["approved_at"]),
        last_seen_at_ms: time_ms(&v["last_seen_at"]),
        is_current: v["is_current"].as_bool().unwrap_or(false),
    })
}

pub(super) fn host_from(v: &Value) -> Option<AccountHost> {
    Some(AccountHost {
        id: v["id"].as_str()?.into(),
        name: text(v, "name"),
        os: text(v, "os"),
        arch: text(v, "arch"),
        version: text(v, "version"),
        code: code_of(v),
        online: v["online"].as_bool().unwrap_or(false),
        requested_ip: some_text(v, "requested_ip"),
        created_at_ms: time_ms(&v["created_at"]),
        approved_at_ms: time_ms(&v["approved_at"]),
        last_seen_at_ms: time_ms(&v["last_seen_at"]),
    })
}

fn list<T>(v: &Value, k: &str, read: fn(&Value) -> Option<T>) -> Vec<T> {
    let rows = v[k].as_array().map(Vec::as_slice).unwrap_or_default();
    rows.iter().filter_map(read).collect()
}

/// `status`, code and fingerprint are the ones of this device's own checks.
fn profile_from(v: &Value, approved: bool, code: String, fingerprint: String) -> AccountProfile {
    AccountProfile {
        id: text(v, "id"),
        display_name: text(v, "display_name"),
        email: text(v, "email"),
        root_device_id: text(v, "root_device_id"),
        root_fingerprint: fingerprint,
        identities: list(v, "identities", |i| {
            Some(AccountIdentity {
                id: i["id"].as_str()?.into(),
                provider: text(i, "provider"),
                label: text(i, "label"),
                email: some_text(i, "email"),
            })
        }),
        device_id: text(&v["device"], "id"),
        approved,
        approval_code: code,
        avatar_etag: some_text(&v["avatar"], "etag"),
        plan: some_text(v, "plan"),
    }
}

/// The service text of a failed machine list (`AccountStore.connectMessage`).
fn hosts_message(e: &AccountError) -> String {
    match e {
        AccountError::Refused {
            status: 403, code, ..
        } if code == "not_authorized" => NOT_AUTHORIZED.into(),
        AccountError::Refused { text, .. } => text.clone(),
        _ => HOSTS_FAILED.into(),
    }
}

impl AccountAuth {
    /// Profile, devices, machines, requests, in this order. A machine list that fails leaves the
    /// rest. `device_name`: this device's name now, sent when the account holds another one.
    async fn overview(&self, device_name: Option<String>) -> Result<AccountOverview, AccountError> {
        // While this device waits, its approval shows in a fresh session.
        self.valid_session(true).await?;
        let account = self.ask(Method::GET, "v1/account", None).await?;
        let raw = self.ask(Method::GET, "v1/devices", None).await?;
        let (session, keys) = self.signing_keys().await?;
        let approved = account["device"]["status"] == "approved";
        // A device that waits only sees itself: there is no root to check yet.
        let fingerprint = if approved {
            self.check_root(&session.account_id, &raw).await?;
            root_of(&raw).map_or_else(String::new, |(_, sign)| certs::root_fingerprint(&sign))
        } else {
            text(&account, "root_fingerprint")
        };
        let code = certs::approval_code(&keys.sign_pub(), &keys.noise_pub());
        let mut devices = list(&raw, "devices", device_from);
        self.sync_name(&mut devices, &session.device_id, device_name)
            .await;
        let mut out = AccountOverview {
            profile: profile_from(&account, approved, code, fingerprint),
            devices,
            hosts: vec![],
            host_limit: None,
            hosts_used: None,
            hosts_error: None,
            requests: vec![],
        };
        if !approved {
            return Ok(out);
        }
        match self.ask(Method::GET, "v1/hosts", None).await {
            Ok(v) => {
                out.hosts = list(&v, "hosts", host_from);
                let count = |k: &str| v[k].as_u64().and_then(|n| n.try_into().ok());
                out.host_limit = count("host_limit");
                out.hosts_used = count("hosts_used");
            }
            Err(e @ (AccountError::SignedOut | AccountError::RootChanged)) => return Err(e),
            Err(e) => {
                out.hosts_error = Some(hosts_message(&e));
                return Ok(out);
            }
        }
        // Like a machine list that is late: the rest of the page is good without them.
        if let Ok(v) = self.ask(Method::GET, "v1/host-requests", None).await {
            out.requests = list(&v, "requests", host_from);
        }
        Ok(out)
    }

    /// The account keeps the name given at the first sign-in. A failure changes nothing.
    async fn sync_name(&self, devices: &mut [AccountDevice], me: &str, name: Option<String>) {
        let Some(name) = name.map(|n| n.trim().to_string()).filter(|n| !n.is_empty()) else {
            return;
        };
        let Some(mine) = devices.iter_mut().find(|d| d.id == me && d.name != name) else {
            return;
        };
        let body = json!({ "name": name });
        if self
            .ask(Method::POST, "v1/devices/name", Some(body))
            .await
            .is_ok()
        {
            mine.name = name;
        }
    }
}

fn read_snapshot(folder: &Path) -> Option<Snapshot> {
    serde_json::from_slice(&std::fs::read(folder.join(SNAPSHOT_FILE)).ok()?).ok()
}

fn write_snapshot(folder: PathBuf, snapshot: &Snapshot) {
    let file = folder.join(SNAPSHOT_FILE);
    let part = file.with_extension("part");
    let done = serde_json::to_vec(snapshot)
        .map_err(std::io::Error::other)
        .and_then(|json| std::fs::write(&part, json))
        .and_then(|()| std::fs::rename(&part, &file));
    if let Err(e) = done {
        tracing::warn!("account snapshot not kept: {}", e.kind());
    }
}

pub(crate) fn forget_snapshot(folder: &Path) {
    let _ = std::fs::remove_file(folder.join(SNAPSHOT_FILE));
}

#[uniffi::export]
impl FondationClient {
    /// Reads the whole account. A device that waits for approval gets its profile with
    /// `approved: false`: call again every 4 s until it changes. `device_name`: how this device
    /// is called now.
    pub async fn account_overview(
        &self,
        device_name: Option<String>,
    ) -> Result<AccountOverview, AccountError> {
        let auth = Arc::clone(&self.account);
        let folder = PathBuf::from(&self.data_dir);
        self.run_account(async move {
            let overview = auth.overview(device_name).await?;
            // A sign-out while the answers came wins: nothing of the account stays.
            if let Some(s) = auth
                .session()
                .filter(|s| s.account_id == overview.profile.id)
            {
                let snapshot = Snapshot {
                    service_url: s.service_url,
                    device_id: s.device_id,
                    overview: overview.clone(),
                };
                write_snapshot(folder, &snapshot);
            }
            Ok(overview)
        })
        .await
    }

    /// The last overview of the signed-in account, to show at once. Requests are left out: they
    /// may be over. Reads a small file: call it off the UI thread.
    pub fn account_snapshot(&self) -> Option<AccountOverview> {
        let s = self.account.session()?;
        let kept = read_snapshot(Path::new(&self.data_dir))?;
        (kept.service_url == s.service_url && kept.device_id == s.device_id).then(|| {
            AccountOverview {
                requests: vec![],
                ..kept.overview
            }
        })
    }

    /// A session is kept on this device, approved or not. Reads the secure store.
    pub fn account_signed_in(&self) -> bool {
        self.account.session().is_some()
    }
}

/// What a machine of the list is, for its icon.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MachineKind {
    Phone,
    Tablet,
    Laptop,
    Server,
    Desktop,
}

/// The link of this app with a machine of the account.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MachineLink {
    Online,
    Connecting,
    Failed,
}

/// One line of the "Computers" list: a Mac that is both a machine and a signed-in device shows
/// once, with both records (`AccountMachines.merge`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AccountMachine {
    pub id: String,
    pub name: String,
    pub kind: MachineKind,
    pub host: Option<AccountHost>,
    pub device: Option<AccountDevice>,
    pub is_current: bool,
    /// Another device that signed in and waits for "Allow".
    pub is_pending: bool,
    /// `Online`, `Connected`, `Waiting for approval · code ...`; empty for a device alone.
    pub state: String,
    pub date: MachineDate,
    /// "Revoke app access" makes sense: not this device, not the root of the account.
    pub can_revoke: bool,
}

/// The date at the end of the line; the app writes it in its format.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MachineDate {
    None,
    /// "Linked {date}"
    Linked {
        at_ms: i64,
    },
    /// "Seen {time}", relative.
    Seen {
        at_ms: i64,
    },
    /// "Approved {date}"
    Approved {
        at_ms: i64,
    },
}

fn kind_of(host: Option<&AccountHost>, device: Option<&AccountDevice>) -> MachineKind {
    let os = host.map(|h| h.os.to_lowercase()).unwrap_or_default();
    if let Some(d) = device {
        let named = |w: &str| d.name.to_lowercase().contains(w);
        match d.platform.as_str() {
            "ios" if named("ipad") => return MachineKind::Tablet,
            "android" if named("tablet") => return MachineKind::Tablet,
            "ios" | "android" => return MachineKind::Phone,
            "ipados" => return MachineKind::Tablet,
            "macos" => return MachineKind::Laptop,
            _ => {}
        }
    }
    if os.contains("mac") || os.contains("darwin") {
        MachineKind::Laptop
    } else if os.contains("linux") {
        MachineKind::Server
    } else {
        MachineKind::Desktop
    }
}

fn machine(
    host: Option<AccountHost>,
    device: Option<AccountDevice>,
    link: Option<&MachineLink>,
    root: &str,
) -> AccountMachine {
    let is_pending = device.as_ref().is_some_and(|d| d.status == "pending");
    let (mut state, mut date) = (String::new(), MachineDate::None);
    if let Some(d) = device.as_ref().filter(|_| is_pending) {
        state = format!("Waiting for approval · code {}", d.approval_code);
    } else if let Some(h) = &host {
        state = match link {
            Some(MachineLink::Online) => "Connected",
            Some(MachineLink::Connecting) => "Connecting",
            Some(MachineLink::Failed) => "Tunnel error",
            None if h.online => "Online",
            None => "Offline",
        }
        .into();
        if let Some(at_ms) = h.approved_at_ms {
            date = MachineDate::Linked { at_ms };
        }
    } else if let Some(d) = &device {
        date = match (d.last_seen_at_ms, d.approved_at_ms) {
            (Some(at_ms), _) => MachineDate::Seen { at_ms },
            (None, Some(at_ms)) => MachineDate::Approved { at_ms },
            _ => MachineDate::None,
        };
    }
    let id = |h: &AccountHost| (h.id.clone(), h.name.clone());
    let (id, name) = host
        .as_ref()
        .map(id)
        .or_else(|| device.as_ref().map(|d| (d.id.clone(), d.name.clone())))
        .unwrap_or_default();
    AccountMachine {
        id,
        name,
        kind: kind_of(host.as_ref(), device.as_ref()),
        is_current: device.as_ref().is_some_and(|d| d.is_current),
        is_pending,
        state,
        date,
        can_revoke: device
            .as_ref()
            .is_some_and(|d| !d.is_current && !is_pending && d.id != root),
        host,
        device,
    }
}

/// Digits compare as numbers, letters without their case: "Mac 2" is before "mac 10".
fn natural_key(name: &str) -> Vec<(u8, u64, String)> {
    let mut out: Vec<(u8, u64, String)> = vec![];
    for c in name.trim().chars() {
        let last = out.last_mut();
        match (c.to_digit(10), last) {
            (Some(d), Some((0, n, _))) => *n = n.saturating_mul(10).saturating_add(d.into()),
            (Some(d), _) => out.push((0, d.into(), String::new())),
            (None, Some((1, _, t))) => t.extend(c.to_lowercase()),
            (None, _) => out.push((1, 0, c.to_lowercase().collect())),
        }
    }
    out
}

/// The "Computers" list: this device first, then by name. `links`: the machines this app holds a
/// link to, by id.
#[uniffi::export]
pub fn account_machine_list(
    overview: AccountOverview,
    links: HashMap<String, MachineLink>,
) -> Vec<AccountMachine> {
    let root = overview.profile.root_device_id;
    let key = |n: &str| n.trim().to_lowercase();
    let mut free: Vec<AccountDevice> = overview
        .devices
        .into_iter()
        .filter(|d| d.status != "revoked" && d.status != "denied")
        .collect();
    let mut out: Vec<AccountMachine> = overview
        .hosts
        .into_iter()
        .map(|h| {
            // A phone never runs the daemon, whatever its name.
            let twin = free.iter().position(|d| {
                !matches!(d.platform.as_str(), "ios" | "android") && key(&d.name) == key(&h.name)
            });
            let device = twin.map(|i| free.remove(i));
            let link = links.get(&h.id);
            machine(Some(h), device, link, &root)
        })
        .collect();
    out.extend(
        free.into_iter()
            .map(|d| machine(None, Some(d), None, &root)),
    );
    out.sort_by_cached_key(|m| (!m.is_current, natural_key(&m.name)));
    out
}

/// Machines the account may still add; `None` when the service does not say.
#[uniffi::export]
pub fn account_host_spaces_left(overview: &AccountOverview) -> Option<u32> {
    let used = overview.hosts_used.unwrap_or(overview.hosts.len() as u32);
    Some(overview.host_limit?.saturating_sub(used))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn device(id: &str, name: &str, platform: &str, status: &str) -> AccountDevice {
        AccountDevice {
            id: id.into(),
            name: name.into(),
            platform: platform.into(),
            status: status.into(),
            approval_code: "AAAA-BBBB".into(),
            created_at_ms: Some(1),
            approved_at_ms: Some(2),
            last_seen_at_ms: None,
            is_current: false,
        }
    }

    fn host(id: &str, name: &str, os: &str, online: bool) -> AccountHost {
        AccountHost {
            id: id.into(),
            name: name.into(),
            os: os.into(),
            arch: "arm64".into(),
            version: "1.0".into(),
            code: "CCCC-DDDD".into(),
            online,
            requested_ip: None,
            created_at_ms: None,
            approved_at_ms: Some(5),
            last_seen_at_ms: None,
        }
    }

    fn overview(devices: Vec<AccountDevice>, hosts: Vec<AccountHost>) -> AccountOverview {
        AccountOverview {
            profile: profile_from(
                &json!({"id": "acc", "root_device_id": "d-root"}),
                true,
                String::new(),
                String::new(),
            ),
            devices,
            hosts,
            host_limit: Some(5),
            hosts_used: None,
            hosts_error: None,
            requests: vec![],
        }
    }

    #[test]
    fn a_mac_that_is_both_shows_once() {
        let me = AccountDevice {
            is_current: true,
            ..device("d-me", "Zed phone", "android", "approved")
        };
        let list = account_machine_list(
            overview(
                vec![
                    device("d-root", " studio ", "macos", "approved"),
                    device("d-old", "Old", "macos", "revoked"),
                    device("d-new", "Tablet of the lab", "android", "pending"),
                    // Same name as a machine, but a phone.
                    device("d-ios", "Box 10", "ios", "approved"),
                    me,
                ],
                vec![
                    host("h-10", "Box 10", "linux", false),
                    host("h-2", "box 2", "linux", true),
                    host("h-s", "Studio", "macOS 26", true),
                ],
            ),
            HashMap::from([("h-s".into(), MachineLink::Online)]),
        );
        let ids: Vec<_> = list.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(ids, ["d-me", "h-2", "h-10", "d-ios", "h-s", "d-new"]);
        let studio = &list[4];
        assert_eq!(studio.kind, MachineKind::Laptop);
        assert_eq!(studio.state, "Connected");
        assert_eq!(studio.device.as_ref().unwrap().id, "d-root");
        assert!(!studio.can_revoke, "the root of the account");
        assert_eq!(studio.date, MachineDate::Linked { at_ms: 5 });
        assert_eq!(
            (list[1].state.as_str(), list[2].state.as_str()),
            ("Online", "Offline")
        );
        assert_eq!(list[1].kind, MachineKind::Server);
        assert!(list[3].can_revoke && !list[0].can_revoke);
        assert_eq!(list[3].date, MachineDate::Approved { at_ms: 2 });
        let new = &list[5];
        assert_eq!(new.kind, MachineKind::Tablet);
        assert_eq!(new.state, "Waiting for approval · code AAAA-BBBB");
        assert!(new.is_pending && !new.can_revoke);
    }

    #[test]
    fn host_spaces() {
        let mut o = overview(vec![], vec![host("h", "a", "linux", true)]);
        assert_eq!(account_host_spaces_left(&o), Some(4));
        o.hosts_used = Some(9);
        assert_eq!(account_host_spaces_left(&o), Some(0));
        o.host_limit = None;
        assert_eq!(account_host_spaces_left(&o), None);
    }

    #[test]
    fn codes_come_from_the_keys() {
        let sign: Vec<u8> = (0u8..32).collect();
        let noise: Vec<u8> = (0u8..32).map(|i| 255 - i).collect();
        let v = json!({"id": "h", "code": "LIES-LIES",
            "noise_pub": certs::b64(&noise), "sign_pub": certs::b64(&sign)});
        assert_eq!(host_from(&v).unwrap().code, "QYBE-BVNM");
    }
}
