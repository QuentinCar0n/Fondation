//! The password managers as sources of `fondation_runtime::secrets`, and what the settings show
//! of them.
//!
//! - **Fondation vault**: names from the index, values from the login Keychain. Each entry is one
//!   value under one name. (macOS gives no process the user's iCloud Keychain passwords.)
//! - **1Password**: item names, sites and categories through `op`; the fields are read after the
//!   user approved the use.
//! - **OnePass**: item names through its MCP server. OnePass asks for the approval itself and
//!   delivers through its own tools, so Fondation only says that the item is there. It never
//!   calls `reveal_secret`.
//!
//! Also here: `GET` and `DELETE /api/device-connectors/secret-approvals`.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use axum::Json;
use axum::extract::{Path, State};
use axum::http::StatusCode;
use fondation_runtime::secrets::{
    Ask, ItemKind, Release, Requester, SavedItem, SecretSource, SecretValue, SourceFailure,
    WantedField, single_value_field,
};
use serde_json::{Value, json};

use super::password_sources as ps;
use super::{AccessLogEntry, DcState, Hub, KIND_PASSWORDS};
use crate::{FondationRuntime, now_ms};

/// Gives the managers and the owners of the chats to the secret broker.
pub(super) fn wire(rt: &Arc<FondationRuntime>, hub: &Arc<Hub>) {
    rt.secrets.set_sources(vec![
        Arc::new(VaultSource(Arc::clone(hub))),
        Arc::new(OnePasswordSource {
            hub: Arc::clone(hub),
            op: None,
        }),
        Arc::new(OnePassSource {
            hub: Arc::clone(hub),
            launch: None,
        }),
    ]);
    let weak = Arc::downgrade(rt);
    rt.secrets
        .set_identity(move |thread_id| requester(&*weak.upgrade()?, thread_id));
}

/// The bot, automation or scheduled task a chat works for. `None`: the chat stands for its
/// project.
fn requester(rt: &FondationRuntime, thread_id: &str) -> Option<Requester> {
    let bots = rt.bots();
    let of_bot = |id: &str, name: String| Requester {
        key: format!("bot:{id}"),
        title: format!("the bot {name}"),
    };
    if let Some(b) = bots
        .as_ref()
        .and_then(|b| b.store.bot_by_home_thread(thread_id).ok().flatten())
    {
        return Some(of_bot(&b.id, b.name));
    }
    let origin = rt
        .store
        .get_thread_page(thread_id, None, 1)
        .ok()?
        .thread
        .link_origin?;
    if let Some(id) = crate::bots_glue::bot_of_origin(&origin) {
        let name = bots
            .and_then(|b| b.store.get_bot(id).ok().flatten())
            .map(|b| b.name)
            .unwrap_or_default();
        return Some(of_bot(id, name));
    }
    if let Some(task) = origin.strip_prefix("schedule:") {
        let title = rt
            .store
            .list_scheduled_tasks()
            .ok()
            .and_then(|l| l.into_iter().find(|t| t.id == task).map(|t| t.title))
            .unwrap_or_default();
        return Some(Requester {
            key: format!("schedule:{task}"),
            title: format!("the scheduled task {title}"),
        });
    }
    if origin == "automation" {
        let store = &crate::automations_glue::runtime(rt)?.store;
        let id = store.automation_of_thread(thread_id).ok().flatten()?;
        let name = store
            .get(&id)
            .ok()
            .flatten()
            .map(|a| a.name)
            .unwrap_or_default();
        return Some(Requester {
            key: format!("automation:{id}"),
            title: format!("the automation {name}"),
        });
    }
    None
}

fn note_use(hub: &Hub, source: &str, ask: &Ask, count: usize) {
    let thread = ask.session.starts_with("thr").then(|| ask.session.clone());
    hub.record(AccessLogEntry {
        id: format!("dcl_{}", uuid::Uuid::new_v4().simple()),
        at_ms: now_ms(),
        kind: KIND_PASSWORDS.into(),
        tool: "request_secret".into(),
        device_name: None,
        thread_id: thread,
        thread_title: Some(ask.requester.title.clone()),
        outcome: "ok".into(),
        count: Some(count as u64),
        summary: format!(
            "Used {count} secret{} from {source}",
            if count == 1 { "" } else { "s" }
        ),
    });
}

struct VaultSource(Arc<Hub>);

const VAULT_UNREADABLE: &str = "The list of saved secrets can't be read.";

#[async_trait]
impl SecretSource for VaultSource {
    fn id(&self) -> &str {
        ps::VAULT
    }
    fn title(&self) -> &str {
        "Fondation vault"
    }
    fn enabled(&self) -> bool {
        self.0.vault_enabled()
    }
    async fn items(&self) -> Result<Vec<SavedItem>, SourceFailure> {
        if !self.0.saved.vault.writable() {
            return Err(SourceFailure::new("error", VAULT_UNREADABLE));
        }
        Ok(self
            .0
            .visible_vault_list()
            .into_iter()
            .map(|e| SavedItem {
                id: e.name.clone(),
                title: e.name,
                vault: None,
                account: None,
                sites: vec![],
                kind: ItemKind::Single,
            })
            .collect())
    }
    async fn read(
        &self,
        item: &SavedItem,
        fields: &[WantedField],
        ask: &Ask,
    ) -> Result<BTreeMap<String, SecretValue>, SourceFailure> {
        let Some(field) = single_value_field(&item.title, fields) else {
            return Ok(BTreeMap::new());
        };
        // The Keychain may show a prompt.
        let (hub, name) = (Arc::clone(&self.0), item.id.clone());
        let value = tokio::task::spawn_blocking(move || hub.vault_secret(&name))
            .await
            .map_err(|_| SourceFailure::new("error", "Could not read the vault."))?
            .map_err(|_| SourceFailure::new("error", "The Keychain refused this secret."))?
            .ok_or_else(|| {
                SourceFailure::new("error", "This secret is missing from the Keychain.")
            })?;
        if let Some(e) = self
            .0
            .vault_index
            .lock()
            .iter_mut()
            .find(|e| e.name == item.id)
        {
            e.last_used_ms = Some(now_ms());
        }
        self.0.persist_vault_index();
        note_use(&self.0, self.title(), ask, 1);
        Ok(BTreeMap::from([(
            field.name.clone(),
            SecretValue::new(value),
        )]))
    }
}

/// The status of a source whose manager is locked.
const LOCKED: &str = "locked";

struct OnePasswordSource {
    hub: Arc<Hub>,
    /// Another `op` than the installed one (tests).
    op: Option<PathBuf>,
}

impl OnePasswordSource {
    fn op(&self) -> Result<PathBuf, SourceFailure> {
        self.op.clone().or_else(ps::find_op).ok_or_else(|| {
            SourceFailure::new("cli_missing", "The 1Password CLI (op) is not installed.")
        })
    }

    /// Keeps "locked" for Settings, which reads the state without asking 1Password: the status
    /// command answers while the app is locked. The next use that works clears it, and the counts
    /// of the last test are back.
    fn note_lock(&self, result: &Result<Vec<SavedItem>, SourceFailure>) {
        {
            let mut sources = self.hub.sources.lock();
            let probe = &mut sources.onepassword.probe;
            match result {
                Err(e) if e.status == LOCKED => {
                    let mut lock = ps::Probe::new(LOCKED, Some(e.message.clone()));
                    if let Some(last) = probe.take() {
                        lock.at_ms = last.at_ms;
                        lock.items = last.items;
                        lock.vaults = last.vaults;
                        lock.vaults_total = last.vaults_total;
                    }
                    *probe = Some(lock);
                }
                Ok(_) => match probe {
                    Some(p) if p.status == LOCKED && p.vaults.is_some() => {
                        p.status = "connected".into();
                        p.message = None;
                    }
                    Some(p) if p.status == LOCKED => *probe = None,
                    _ => return,
                },
                Err(_) => return,
            }
        }
        self.hub.persist_sources();
    }
}

#[async_trait]
impl SecretSource for OnePasswordSource {
    fn id(&self) -> &str {
        ps::ONEPASSWORD
    }
    fn title(&self) -> &str {
        "1Password"
    }
    fn enabled(&self) -> bool {
        self.hub.sources.lock().onepassword.enabled
    }
    async fn items(&self) -> Result<Vec<SavedItem>, SourceFailure> {
        let items = ps::onepassword_items(&self.op()?, None).await;
        self.note_lock(&items);
        items
    }
    async fn read(
        &self,
        item: &SavedItem,
        fields: &[WantedField],
        ask: &Ask,
    ) -> Result<BTreeMap<String, SecretValue>, SourceFailure> {
        let op = self.op()?;
        let detail = ps::onepassword_item(&op, &item.id).await?;
        let mut out = BTreeMap::new();
        for f in fields {
            let Some((_, reference)) = f
                .names()
                .into_iter()
                .find_map(|n| ps::field_reference(&detail, n))
            else {
                continue;
            };
            let value = ps::onepassword_read(&op, &reference)
                .await
                .map_err(|e| SourceFailure::new(ps::signin_status(&e), e))?;
            out.insert(f.name.clone(), SecretValue::new(value));
        }
        if !out.is_empty() {
            note_use(&self.hub, self.title(), ask, out.len());
        }
        Ok(out)
    }
}

struct OnePassSource {
    hub: Arc<Hub>,
    /// Another relay than the installed one (tests).
    launch: Option<ps::OnePassLaunch>,
}

/// How long the user has to unlock OnePass once its window is open, and how often to look.
const ONEPASS_UNLOCK: Duration = Duration::from_secs(60);
const ONEPASS_LOOK: Duration = Duration::from_secs(2);

#[async_trait]
impl SecretSource for OnePassSource {
    fn id(&self) -> &str {
        ps::ONEPASS
    }
    fn title(&self) -> &str {
        "OnePass"
    }
    fn enabled(&self) -> bool {
        self.hub.sources.lock().onepass.enabled
    }
    fn release(&self) -> Release {
        Release::Manager {
            server: ps::ONEPASS_SERVER_NAME.into(),
        }
    }
    /// OnePass is unlocked in its own window: opens it and waits for the user.
    async fn unlock(&self) {
        if self.launch.is_none() && ps::onepass_launch().installed() {
            ps::open_onepass().await;
        }
        let end = Instant::now() + ONEPASS_UNLOCK;
        while matches!(self.items().await, Err(e) if e.status == LOCKED) && Instant::now() < end {
            tokio::time::sleep(ONEPASS_LOOK).await;
        }
    }
    async fn items(&self) -> Result<Vec<SavedItem>, SourceFailure> {
        let launch = self.launch.clone().unwrap_or_else(ps::onepass_launch);
        let seen = ps::look_in_onepass(&launch).await;
        if seen.probe.status != "connected" {
            return Err(SourceFailure::new(
                &seen.probe.status,
                seen.probe.message.unwrap_or_default(),
            ));
        }
        Ok(seen.items.iter().filter_map(ps::onepass_item).collect())
    }
    async fn read(
        &self,
        _: &SavedItem,
        _: &[WantedField],
        _: &Ask,
    ) -> Result<BTreeMap<String, SecretValue>, SourceFailure> {
        Err(SourceFailure::new(
            "error",
            "OnePass delivers its values itself.",
        ))
    }
}

/// How many vaults a manager lets Fondation see. `total` is the manager's own number: `None`
/// when it gives none, never a guess.
fn vault_counts(source: &mut Value, visible: Option<u64>, total: Option<u64>) {
    let plural = |n: u64| if n == 1 { "" } else { "s" };
    let label = match (visible, total) {
        (Some(v), Some(t)) if v < t => Some(format!("{v} of {t} vault{} exposed", plural(t))),
        (Some(v), Some(_)) => Some(format!("All vaults exposed ({v})")),
        (Some(v), None) => Some(format!("{v} vault{} exposed, total unknown", plural(v))),
        (None, _) => None,
    };
    source["vaults_visible"] = json!(visible);
    source["vaults_total"] = json!(total);
    source["vaults_missing"] = json!(visible.zip(total).map(|(v, t)| t.saturating_sub(v)));
    source["vaults_label"] = json!(label);
}

impl Hub {
    /// Sources of the Passwords connector, for the apps: toggles, statuses and counts only.
    pub async fn password_sources(&self) -> Value {
        let vault_items = self.visible_vault_list().len();
        let mut op = self.op_status(false).await;
        let launch = ps::onepass_launch();
        let src = self.sources.lock().clone();
        // The status command does not see a lock: the last test or use does.
        if let Some(last) = src
            .onepassword
            .probe
            .as_ref()
            .filter(|p| p.status == LOCKED)
            && op.status == "connected"
        {
            op = last.clone();
        }
        let onepass_status = if !launch.installed() {
            "not_installed".to_string()
        } else {
            src.onepass
                .probe
                .as_ref()
                .map(|p| p.status.clone())
                .unwrap_or_else(|| "unchecked".into())
        };
        let onepass_probe = src.onepass.probe.clone().unwrap_or_default();
        let onepass_seen = (onepass_status == "connected").then_some(&onepass_probe);
        // 1Password counts come from the last Test, while the CLI status still allows it.
        let opw_probe = src
            .onepassword
            .probe
            .clone()
            .filter(|_| op.status == "connected");
        let readable = self.saved.vault.writable();
        let status = match vault_items {
            _ if !readable => "error",
            0 => "setup",
            _ => "connected",
        };
        let mut vault = json!({
            "id": ps::VAULT,
            "title": "Fondation vault",
            "enabled": self.vault_enabled(),
            "status": status,
            "status_label": ps::status_label(status),
            "items": readable.then_some(vault_items),
            "message": (!readable).then_some(VAULT_UNREADABLE),
        });
        let known = readable.then_some(1);
        vault_counts(&mut vault, known, known);
        let mut onepass = json!({
            "id": ps::ONEPASS,
            "title": "OnePass",
            "enabled": src.onepass.enabled,
            "status": onepass_status,
            "status_label": ps::status_label(&onepass_status),
            "items": onepass_seen.and_then(|p| p.items),
            "vaults": onepass_seen.and_then(|p| p.vaults),
            "message": if launch.installed() { onepass_probe.message.clone() } else { Some("OnePass is not installed in /Applications.".into()) },
            "checked_ms": src.onepass.probe.as_ref().map(|p| p.at_ms),
            "server": ps::ONEPASS_SERVER_NAME,
        });
        vault_counts(
            &mut onepass,
            onepass_seen.and_then(|p| p.vaults),
            onepass_seen.and_then(|p| p.vaults_total),
        );
        let mut onepassword = json!({
            "id": ps::ONEPASSWORD,
            "title": "1Password",
            "enabled": src.onepassword.enabled,
            "status": op.status,
            "status_label": ps::status_label(&op.status),
            "items": opw_probe.as_ref().and_then(|p| p.items),
            "vaults": opw_probe.as_ref().and_then(|p| p.vaults),
            "message": op.message,
            "checked_ms": src.onepassword.probe.as_ref().map(|p| p.at_ms),
            "cli_installed": ps::find_op().is_some(),
            "brew_installed": ps::find_brew().is_some(),
        });
        vault_counts(
            &mut onepassword,
            opw_probe.as_ref().and_then(|p| p.vaults),
            opw_probe.as_ref().and_then(|p| p.vaults_total),
        );
        json!({ "sources": [vault, onepass, onepassword] })
    }
}

/// Cards waiting for an answer and the "always" approvals. Names only.
pub(super) async fn api_secret_approvals(State(st): State<DcState>) -> Json<Value> {
    Json(json!({ "pending": st.rt.secrets.pending(), "always": st.rt.secrets.always() }))
}

pub(super) async fn api_revoke_secret_approval(
    State(st): State<DcState>,
    Path(id): Path<String>,
) -> StatusCode {
    if st.rt.secrets.revoke(&id) {
        StatusCode::NO_CONTENT
    } else {
        StatusCode::NOT_FOUND
    }
}

pub(super) async fn api_revoke_secret_approvals(State(st): State<DcState>) -> Json<Value> {
    Json(json!({ "revoked": st.rt.secrets.revoke_all() }))
}

#[cfg(all(test, unix))]
mod tests {
    use std::os::unix::fs::PermissionsExt;

    use fondation_protocol::ApprovalDecision;
    use fondation_runtime::secrets::{
        Approver, Destination, Outcome, Reply, SecretBroker, SecretCard, Site,
    };
    use fondation_store::FondationStore;

    use super::super::{MemoryVault, Timeouts};
    use super::*;

    struct Yes;
    #[async_trait]
    impl Approver for Yes {
        async fn approve(&self, _: &SecretCard, _: Duration) -> Reply {
            Reply::Decision(ApprovalDecision::ApproveOnce)
        }
    }

    fn hub() -> Arc<Hub> {
        Arc::new(Hub::new(
            None,
            Box::new(MemoryVault::default()),
            Timeouts::default(),
        ))
    }

    fn script(dir: &std::path::Path, name: &str, body: &str) -> PathBuf {
        let p = dir.join(name);
        std::fs::write(&p, body).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    }

    fn ask(label: &str, url: Option<&str>, fields: &[(&str, &str)]) -> Ask {
        let site = url.and_then(Site::parse);
        Ask {
            requester: Requester {
                key: "project:p".into(),
                title: "an agent in Soma".into(),
            },
            session: "thr_1".into(),
            run: None,
            names: vec![label.into()],
            reason: String::new(),
            destination: site.clone().map_or(Destination::Process, Destination::Page),
            site,
            item: None,
            fields: fields
                .iter()
                .map(|(n, l)| WantedField::new(n, l, true))
                .collect(),
            timeout: Duration::from_secs(5),
        }
    }

    async fn settle(source: impl SecretSource + 'static, ask: &Ask) -> Outcome {
        let b = SecretBroker::new(None);
        b.set_sources(vec![Arc::new(source)]);
        b.resolve(ask, &Yes).await
    }

    #[tokio::test]
    async fn the_vault_answers_by_name_and_hides_the_telegram_tokens() {
        let h = hub();
        h.vault_put("OPENAI_API_KEY", "fake-vault-value", "")
            .unwrap();
        let telegram = fondation_bots::channels::config::telegram_secret_name("bot_a");
        h.vault_put(&telegram, "fake-telegram", "").unwrap();
        let out = settle(
            VaultSource(Arc::clone(&h)),
            &ask("OpenAI API key", None, &[("secret", "OpenAI API key")]),
        )
        .await;
        let Outcome::Approved { values, .. } = &out else {
            panic!("{out:?}");
        };
        assert_eq!(values["secret"].expose(), "fake-vault-value");
        let log = serde_json::to_string(&h.log_entries(None, 10)).unwrap();
        assert!(log.contains("Used 1 secret from Fondation vault"));
        assert!(!log.contains("fake-vault-value") && !log.contains("OPENAI"));
        let visible = VaultSource(Arc::clone(&h)).items().await.unwrap();
        assert_eq!(visible.len(), 1);
        h.set_vault_enabled(false);
        assert!(!VaultSource(h).enabled());
    }

    #[tokio::test]
    async fn a_locked_1password_stays_locked_in_the_list_until_a_use_works() {
        let dir = tempfile::tempdir().unwrap();
        let locked = script(
            dir.path(),
            "locked",
            "#!/bin/sh\necho '[ERROR] 2026/12/23 10:00:00 account is not signed in' >&2\nexit 1\n",
        );
        let open = script(dir.path(), "op", FAKE_OP);
        let h = hub();
        h.sources.lock().onepassword.enabled = true;
        let status = async || {
            // `op account list` answers "connected" while 1Password is locked.
            *h.op_status.lock() = Some((Instant::now(), ps::Probe::new("connected", None)));
            h.password_sources().await["sources"][2].clone()
        };
        let source = |op: &PathBuf| OnePasswordSource {
            hub: Arc::clone(&h),
            op: Some(op.clone()),
        };
        assert_eq!(status().await["status"], "connected");
        assert!(source(&locked).items().await.is_err());
        let s = status().await;
        assert_eq!(s["status"], "locked");
        assert_eq!(s["status_label"], ps::status_label("locked"));
        assert_eq!(s["vaults_label"], Value::Null);
        assert!(source(&open).items().await.is_ok());
        assert_eq!(status().await["status"], "connected");
    }

    const FAKE_OP: &str = r#"#!/bin/sh
echo "$*" >> "$(dirname "$0")/calls"
case "$1 $2" in
  "item list") echo '[{"id":"i1","title":"Supabase","category":"LOGIN","vault":{"id":"v1","name":"Test"},"additional_information":"quill@example.test","urls":[{"primary":true,"href":"https://supabase.com/dashboard"}]},{"id":"i2","title":"Stripe","category":"API_CREDENTIAL","vault":{"id":"v1","name":"Test"}}]' ;;
  "item get") echo '{"id":"i1","title":"Supabase","vault":{"id":"v1","name":"Test"},"fields":[{"id":"username","label":"username","purpose":"USERNAME"},{"id":"password","label":"password","purpose":"PASSWORD"}]}' ;;
  "read --no-newline") case "$3" in op://v1/i1/password) printf 'fake-op-value-7' ;; op://v1/i1/username) printf 'quill@example.test' ;; *) exit 1 ;; esac ;;
  *) exit 1 ;;
esac
"#;

    #[tokio::test]
    async fn onepassword_reads_the_fields_only_after_the_approval() {
        let dir = tempfile::tempdir().unwrap();
        let op = script(dir.path(), "op", FAKE_OP);
        let h = hub();
        h.sources.lock().onepassword.enabled = true;
        let source = || OnePasswordSource {
            hub: Arc::clone(&h),
            op: Some(op.clone()),
        };
        let calls = || std::fs::read_to_string(dir.path().join("calls")).unwrap();
        let login = [("email", "Email"), ("password", "Password")];
        let out = settle(
            source(),
            &ask("Sign in", Some("https://evil.example"), &login),
        )
        .await;
        assert_eq!(out, Outcome::NotFound);
        assert!(!calls().contains("read") && !calls().contains("item get"));
        let out = settle(
            source(),
            &ask("Sign in", Some("https://app.supabase.com"), &login),
        )
        .await;
        let Outcome::Approved { values, .. } = &out else {
            panic!("{out:?}");
        };
        assert_eq!(values["password"].expose(), "fake-op-value-7");
        assert_eq!(values["email"].expose(), "quill@example.test");
        let log = serde_json::to_string(&h.log_entries(None, 10)).unwrap();
        assert!(log.contains("Used 2 secrets from 1Password") && !log.contains("Supabase"));
    }

    /// Keeps the card, and says yes to it.
    #[derive(Default)]
    struct Seen(parking_lot::Mutex<Vec<SecretCard>>);
    #[async_trait]
    impl Approver for Seen {
        async fn approve(&self, card: &SecretCard, _: Duration) -> Reply {
            self.0.lock().push(card.clone());
            Reply::Decision(ApprovalDecision::ApproveOnce)
        }
    }

    #[tokio::test]
    async fn onepassword_reads_the_value_the_card_names() {
        const BANK: &str = r#"#!/bin/sh
case "$1 $2" in
  "item list") echo '[{"id":"i1","title":"Bank","category":"LOGIN","vault":{"id":"v1","name":"Test"}}]' ;;
  "item get") echo '{"id":"i1","title":"Bank","vault":{"id":"v1","name":"Test"},"fields":[{"id":"password","label":"password","purpose":"PASSWORD"},{"id":"f1","label":"Personal access token"},{"id":"f2","label":"Customer number"},{"id":"f3","label":"pin"}]}' ;;
  "read --no-newline") printf 'fake-%s' "${3##*/}" ;;
  *) exit 1 ;;
esac
"#;
        let dir = tempfile::tempdir().unwrap();
        let op = script(dir.path(), "op", BANK);
        let h = hub();
        h.sources.lock().onepassword.enabled = true;
        for (name, label, shown, read) in [
            (
                "password",
                "Personal access token",
                "Personal access token",
                Some("fake-f1"),
            ),
            // The item has no such token: its password is not one.
            ("password", "Deploy token", "Deploy token", None),
            (
                "pin",
                "Customer number",
                "Customer number (pin)",
                Some("fake-f2"),
            ),
            (
                "pin",
                "Access number",
                "Access number (pin)",
                Some("fake-f3"),
            ),
            ("admin", "Password", "password", Some("fake-password")),
        ] {
            let b = SecretBroker::new(None);
            b.set_sources(vec![Arc::new(OnePasswordSource {
                hub: Arc::clone(&h),
                op: Some(op.clone()),
            })]);
            let mut wanted = ask(label, None, &[(name, label)]);
            wanted.item = Some("Bank".into());
            let user = Seen::default();
            let out = b.resolve(&wanted, &user).await;
            let Outcome::Approved { values, .. } = &out else {
                panic!("{out:?}");
            };
            let got = values.get(name).map(SecretValue::expose);
            assert_eq!(got, read, "{name} {label}");
            assert_eq!(user.0.lock()[0].fields, [shown], "{name} {label}");
        }
    }

    #[tokio::test]
    async fn a_locked_onepassword_is_a_state_not_an_entry_field() {
        let dir = tempfile::tempdir().unwrap();
        let op = script(
            dir.path(),
            "op",
            "#!/bin/sh\necho '[ERROR] 2026/12/23 10:00:00 authorization prompt dismissed, please try again' >&2\nexit 1\n",
        );
        let h = hub();
        h.sources.lock().onepassword.enabled = true;
        let out = settle(
            OnePasswordSource {
                hub: h,
                op: Some(op),
            },
            &ask("Stripe", None, &[("secret", "Stripe API key")]),
        )
        .await;
        assert!(
            matches!(&out, Outcome::Unavailable { source, status, .. } if source == "1Password" && status == "locked"),
            "{out:?}"
        );
    }

    /// OnePass shows no prompt when it is asked for its items: the wait ends once the user
    /// unlocked it in its own window.
    #[tokio::test]
    async fn the_unlock_of_onepass_waits_for_its_window() {
        let dir = tempfile::tempdir().unwrap();
        let relay = script(
            dir.path(),
            "relay.sh",
            r#"#!/bin/sh
here="$(dirname "$0")"
while IFS= read -r line; do
  case "$line" in
    *'"id":1'*) echo '{"jsonrpc":"2.0","id":1,"result":{}}' ;;
    *list_vaults*)
      if [ -f "$here/looked" ]; then
        echo '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"{\"untrusted_vault_data\":[{\"id\":\"a\"}]}"}]}}'
      else
        touch "$here/looked"
        echo '{"jsonrpc":"2.0","id":2,"result":{"isError":true,"content":[{"type":"text","text":"OnePass is locked or not running"}]}}'
      fi ;;
    *list_items*) echo '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"{\"untrusted_vault_data\":[]}"}]}}' ;;
  esac
done
"#,
        );
        let source = OnePassSource {
            hub: hub(),
            launch: Some(ps::OnePassLaunch {
                command: relay,
                args: vec![],
            }),
        };
        source.unlock().await;
        assert!(dir.path().join("looked").exists());
        assert!(source.items().await.is_ok());
    }

    #[tokio::test]
    async fn onepass_items_are_used_in_onepass() {
        let dir = tempfile::tempdir().unwrap();
        let relay = script(
            dir.path(),
            "relay.sh",
            r#"#!/bin/sh
while IFS= read -r line; do
  echo "$line" >> "$(dirname "$0")/calls"
  case "$line" in
    *'"id":1'*) echo '{"jsonrpc":"2.0","id":1,"result":{}}' ;;
    *list_vaults*) echo '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"{\"total_vaults\":5,\"untrusted_vault_data\":[{\"id\":\"a\"}]}"}]}}' ;;
    *list_items*) echo '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"{\"untrusted_vault_data\":[{\"id\":\"x1\",\"title\":\"Deploy token\",\"vault\":\"Work\"}]}"}]}}' ;;
  esac
done
"#,
        );
        let h = hub();
        h.sources.lock().onepass.enabled = true;
        let launch = ps::OnePassLaunch {
            command: relay,
            args: vec![],
        };
        let out = settle(
            OnePassSource {
                hub: Arc::clone(&h),
                launch: Some(launch.clone()),
            },
            &ask("Deploy token", None, &[("secret", "Deploy token")]),
        )
        .await;
        assert_eq!(
            out,
            Outcome::InManager {
                source: "onepass".into(),
                server: "onepass".into(),
                item: "Deploy token".into()
            }
        );
        let calls = std::fs::read_to_string(dir.path().join("calls")).unwrap();
        assert!(!calls.contains("reveal_secret"));
        let p = ps::probe_onepass(&launch).await;
        assert_eq!((p.vaults, p.vaults_total), (Some(1), Some(5)));
    }

    /// A list that cannot be read is not an empty one: nobody types a secret that may be saved.
    #[tokio::test]
    async fn a_source_that_gives_no_list_is_an_error() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        store
            .put_kv("device_connectors.vault", &json!("not a list"), 1)
            .unwrap();
        let h = Arc::new(Hub::new(
            Some(store),
            Box::new(MemoryVault::default()),
            Timeouts::default(),
        ));
        let wanted = ask("Stripe", None, &[("secret", "Stripe API key")]);
        let error =
            |out: &Outcome| matches!(out, Outcome::Unavailable { status, .. } if status == "error");
        let out = settle(VaultSource(Arc::clone(&h)), &wanted).await;
        assert!(error(&out), "{out:?}");
        let vault = h.password_sources().await["sources"][0].clone();
        assert_eq!(vault["status"], "error");
        assert_eq!(vault["items"], Value::Null);
        assert_eq!(vault["vaults_label"], Value::Null);

        let op = script(dir.path(), "op", "#!/bin/sh\necho '{\"items\":[]}'\n");
        h.sources.lock().onepassword.enabled = true;
        let source = OnePasswordSource {
            hub: Arc::clone(&h),
            op: Some(op),
        };
        let out = settle(source, &wanted).await;
        assert!(error(&out), "{out:?}");

        for (answer, bad) in [("Try again later", true), ("No items", false)] {
            let relay = script(
                dir.path(),
                "relay.sh",
                &r#"#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"id":1'*) echo '{"jsonrpc":"2.0","id":1,"result":{}}' ;;
    *list_vaults*) echo '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"[{}]"}]}}' ;;
    *list_items*) echo '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"ANSWER"}]}}' ;;
  esac
done
"#
                .replace("ANSWER", answer),
            );
            h.sources.lock().onepass.enabled = true;
            let source = OnePassSource {
                hub: Arc::clone(&h),
                launch: Some(ps::OnePassLaunch {
                    command: relay,
                    args: vec![],
                }),
            };
            let out = settle(source, &wanted).await;
            assert_eq!(error(&out), bad, "{answer}: {out:?}");
        }
    }

    /// The counts of the last test come back with the unlock.
    #[tokio::test]
    async fn the_1password_counts_stay_after_a_lock() {
        let dir = tempfile::tempdir().unwrap();
        let locked = script(
            dir.path(),
            "locked",
            "#!/bin/sh\necho '[ERROR] 2026/12/23 10:00:00 account is not signed in' >&2\nexit 1\n",
        );
        let open = script(dir.path(), "op", FAKE_OP);
        let h = hub();
        {
            let mut sources = h.sources.lock();
            sources.onepassword.enabled = true;
            let mut probe = ps::Probe::new("connected", None);
            (probe.items, probe.vaults) = (Some(12), Some(3));
            sources.onepassword.probe = Some(probe);
        }
        let status = async || {
            *h.op_status.lock() = Some((Instant::now(), ps::Probe::new("connected", None)));
            h.password_sources().await["sources"][2].clone()
        };
        let source = |op: &PathBuf| OnePasswordSource {
            hub: Arc::clone(&h),
            op: Some(op.clone()),
        };
        assert!(source(&locked).items().await.is_err());
        let s = status().await;
        assert_eq!(
            (&s["status"], &s["items"]),
            (&json!("locked"), &Value::Null)
        );
        assert!(source(&open).items().await.is_ok());
        let s = status().await;
        assert_eq!(
            (&s["status"], &s["items"]),
            (&json!("connected"), &json!(12))
        );
        assert_eq!(s["vaults_label"], "3 vaults exposed, total unknown");
    }

    #[tokio::test]
    async fn every_1password_account_is_searched() {
        const TWO: &str = r#"#!/bin/sh
case "$1 $2 $OP_ACCOUNT" in
  "account list "*) echo '[{"account_uuid":"HOME","url":"my.example.test"},{"account_uuid":"WORK","url":"work.example.test"}]' ;;
  "vault list HOME"|"vault list WORK") echo '[{"id":"v1"}]' ;;
  "item list HOME") echo '[{"id":"two_h","title":"Mail","category":"LOGIN","vault":{"id":"v1","name":"Private"}}]' ;;
  "item list WORK") echo '[{"id":"two_w","title":"Stripe","category":"API_CREDENTIAL","vault":{"id":"v2","name":"Team"}}]' ;;
  "item get WORK") echo '{"id":"two_w","title":"Stripe","vault":{"id":"v2","name":"Team"},"fields":[{"id":"credential","label":"API key"}]}' ;;
  "read --no-newline WORK") printf 'fake-work-value' ;;
  *) echo "[ERROR] 2026/12/23 10:00:00 no such item in $OP_ACCOUNT" >&2; exit 1 ;;
esac
"#;
        let dir = tempfile::tempdir().unwrap();
        let op = script(dir.path(), "op", TWO);
        let source = OnePasswordSource {
            hub: hub(),
            op: Some(op.clone()),
        };
        source.hub.sources.lock().onepassword.enabled = true;
        let mut wanted = ask("Stripe", None, &[("secret", "API key")]);
        wanted.item = Some("Stripe".into());
        let out = settle(source, &wanted).await;
        let Outcome::Approved { values, .. } = &out else {
            panic!("{out:?}");
        };
        assert_eq!(values["secret"].expose(), "fake-work-value");
        let p = ps::onepassword_test(Some(&op)).await;
        assert_eq!((p.vaults, p.items), (Some(2), Some(2)));
        let list = ps::onepassword_list(&op, None).await.unwrap();
        assert_eq!(list["count"], 2);
    }

    #[test]
    fn vault_counts_never_invent_a_total() {
        let counts = |visible, total| {
            let mut v = json!({});
            vault_counts(&mut v, visible, total);
            v
        };
        let v = counts(Some(1), Some(5));
        assert_eq!(v["vaults_label"], "1 of 5 vaults exposed");
        assert_eq!(v["vaults_missing"], 4);
        let v = counts(Some(2), None);
        assert_eq!(v["vaults_total"], Value::Null);
        assert_eq!(v["vaults_missing"], Value::Null);
        assert_eq!(v["vaults_label"], "2 vaults exposed, total unknown");
        let v = counts(None, None);
        assert_eq!(v["vaults_label"], Value::Null);
        assert_eq!(counts(Some(1), Some(1))["vaults_missing"], 0);
    }
}
