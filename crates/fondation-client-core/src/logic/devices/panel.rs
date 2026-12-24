//! The panel of devices (`DeviceSurfaceView`, `DeviceSetupView`): what it shows, what starts and
//! stops, the setup, and following the device an agent opens.

use crate::logic::machine_words::words;
use std::collections::HashSet;
use std::sync::{Arc, Mutex};

use super::calls::{self, DeviceHost, DeviceToolchain, Discovery};
use super::setup::{DeviceCheck, DeviceSetupView, setup_view};
use super::wall::{DeviceInfo, device_error_text};
use crate::client::{FondationClient, lock};
use crate::logic::calls::DaemonCalls;
use crate::logic::drivers::job;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

const SETUP_DONE: &str = "pref.devices.setupDone";
/// In ticks of 2 s.
const LIST_EVERY: u32 = 3;
const HOSTS_EVERY: u32 = 15;

/// What the panel shows under its banners.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum DevicePanelStage {
    Setup {
        setup: DeviceSetupView,
    },
    /// The live screen of a device.
    Open {
        device: DeviceInfo,
    },
    /// A device is on its way. "Back to devices" calls `open_device` with none.
    Opening {
        title: String,
        detail: Option<String>,
        text: String,
    },
    List,
}

/// Shown in place of an empty list.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DevicePanelEmpty {
    pub loading: bool,
    pub failed: bool,
    pub title: String,
    pub text: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DevicePanelError {
    pub text: String,
    /// What the host answered, for "Details".
    pub details: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DevicePanelView {
    pub stage: DevicePanelStage,
    /// "Install" is offered: input does not work yet.
    pub tools_text: Option<String>,
    pub installing_tools: bool,
    /// "Device discovery on This machine reported a warning.", with these details.
    pub warning: Option<String>,
    /// "Starting iPhone 16… This can take a minute."
    pub starting: Option<String>,
    pub error: Option<DevicePanelError>,
    pub devices: Vec<DeviceInfo>,
    /// Ids of the devices that start or stop.
    pub busy: Vec<String>,
    pub hosts: Vec<DeviceHost>,
    pub empty: Option<DevicePanelEmpty>,
    /// The first answer came: "Refresh devices" and "Set up devices" show.
    pub can_refresh: bool,
    /// "Stop all devices": none is offered without a running device.
    pub offers_stop_all: bool,
    pub can_stop_all: bool,
    pub open_id: Option<String>,
    /// The device over the chat.
    pub floating_id: Option<String>,
}

#[derive(Default)]
struct Panel {
    show_setup: bool,
    step: u32,
    hub: DeviceCheck,
    simulators: DeviceCheck,
    devices: Vec<DeviceInfo>,
    warning: Option<String>,
    dismissed_warning: Option<String>,
    discovered: bool,
    discovery_failed: bool,
    hosts: Vec<DeviceHost>,
    tools: Option<DeviceToolchain>,
    installing: bool,
    open: Option<String>,
    floating: Option<String>,
    busy: HashSet<String>,
    starting: Vec<String>,
    error: Option<String>,
    focus_seen: i64,
    ticks: u32,
}

impl Panel {
    fn listed(&mut self, found: Option<Discovery>) {
        self.discovered = true;
        self.discovery_failed = found.is_none();
        // A lost request must not empty a panel someone looks at.
        if let Some(d) = found {
            self.devices = d.devices;
            self.warning = d.warning;
        }
    }

    fn stage(&self, machine: &str) -> DevicePanelStage {
        let Some(id) = &self.open else {
            return if self.show_setup {
                let count = self.devices.len() as u32;
                DevicePanelStage::Setup {
                    setup: setup_view(self.step, self.hub, self.simulators, machine, count),
                }
            } else {
                DevicePanelStage::List
            };
        };
        match self.devices.iter().find(|d| d.id == *id) {
            Some(d) if d.is_running() => DevicePanelStage::Open { device: d.clone() },
            Some(d) => DevicePanelStage::Opening {
                title: d.name.clone(),
                detail: Some(format!("This machine · {}", d.runtime)),
                text: "Starting device…".into(),
            },
            None => DevicePanelStage::Opening {
                title: "Devices".into(),
                detail: None,
                text: "Finding devices…".into(),
            },
        }
    }

    fn empty(&self) -> Option<DevicePanelEmpty> {
        if !self.devices.is_empty() {
            return None;
        }
        let (title, text) = if !self.discovered {
            ("Looking for simulators…", None)
        } else if self.discovery_failed {
            (
                "Can't reach the device hub",
                Some(
                    "The Fondation server on this Mac did not answer. Check that it is running, then refresh.",
                ),
            )
        } else {
            (
                "No simulators on this Mac",
                Some(
                    "Install Xcode and an iOS runtime (Xcode > Settings > Components), then refresh.",
                ),
            )
        };
        Some(DevicePanelEmpty {
            loading: !self.discovered,
            failed: self.discovered && self.discovery_failed,
            title: words(title),
            text: text.map(words),
        })
    }

    fn view(&self, machine: &str) -> DevicePanelView {
        let running: Vec<_> = self.devices.iter().filter(|d| d.is_running()).collect();
        let tools = self.tools.as_ref().filter(|t| !t.input);
        DevicePanelView {
            stage: self.stage(machine),
            tools_text: tools.map(|t| {
                t.tool_reason
                    .clone()
                    .unwrap_or("Device input needs agent-device.".into())
            }),
            installing_tools: self.installing,
            warning: self
                .warning
                .clone()
                .filter(|w| self.dismissed_warning.as_ref() != Some(w)),
            starting: (!self.starting.is_empty()).then(|| {
                format!(
                    "Starting {}… This can take a minute.",
                    self.starting.join(", ")
                )
            }),
            error: self.error.as_ref().map(|raw| {
                let text = device_error_text(raw.clone());
                DevicePanelError {
                    details: (text != swift::trim(raw)).then(|| raw.clone()),
                    text,
                }
            }),
            busy: {
                let ids = self.devices.iter().map(|d| &d.id);
                ids.filter(|id| self.busy.contains(*id)).cloned().collect()
            },
            hosts: self.hosts.clone(),
            empty: self.empty(),
            can_refresh: self.discovered || !self.devices.is_empty(),
            offers_stop_all: !running.is_empty(),
            can_stop_all: running.iter().any(|d| !self.busy.contains(&d.id)),
            devices: self.devices.clone(),
            open_id: self.open.clone(),
            floating_id: self.floating.clone(),
        }
    }
}

/// The panel of devices of the attached machine. Each call that waits changes the view before and
/// after: read `view` when `on_change` comes.
#[derive(uniffi::Object)]
pub struct DevicePanel {
    client: Arc<FondationClient>,
    state: Arc<DeviceState>,
    inner: Arc<Rules>,
}

#[uniffi::export(with_foreign)]
pub trait DevicePanelObserver: Send + Sync {
    fn on_change(&self);
}

/// The panel without the client, for the tests.
struct Rules {
    machine: String,
    panel: Mutex<Panel>,
    observer: Arc<dyn DevicePanelObserver>,
}

impl Rules {
    fn change<T>(&self, f: impl FnOnce(&mut Panel) -> T) -> T {
        let out = f(&mut lock(&self.panel));
        self.observer.on_change();
        out
    }

    async fn refresh(&self, c: &dyn DaemonCalls) {
        let found = calls::discover(c).await;
        self.change(|p| p.listed(found));
    }

    async fn refresh_hosts(&self, c: &dyn DaemonCalls, force: bool) {
        if let Some(hosts) = calls::hosts(c, force).await {
            self.change(|p| p.hosts = hosts);
        }
    }

    async fn open(&self, c: &dyn DaemonCalls) {
        self.refresh(c).await;
        let tools = calls::toolchain(c).await;
        // What an agent opened before the panel does not count.
        let seen = calls::focus(c).await.map_or(0, |f| f.at);
        self.change(|p| {
            p.tools = tools;
            p.focus_seen = seen;
        });
    }

    /// The hosts are read apart: they may take seconds. `true`: read them now.
    async fn tick(&self, c: &dyn DaemonCalls) -> bool {
        let (list, hosts) = {
            let mut p = lock(&self.panel);
            p.ticks += 1;
            let idle = p.open.is_none();
            (
                idle && p.ticks.is_multiple_of(LIST_EVERY),
                idle && p.ticks.is_multiple_of(HOSTS_EVERY),
            )
        };
        if list {
            self.refresh(c).await;
        }
        if let Some(f) = calls::focus(c).await
            && f.at > lock(&self.panel).focus_seen
        {
            lock(&self.panel).focus_seen = f.at;
            self.refresh(c).await;
            self.change(|p| {
                p.show_setup = false;
                p.open = Some(f.device_id);
            });
        }
        hosts
    }

    async fn start(&self, c: &dyn DaemonCalls, id: &str) {
        let name = {
            let p = lock(&self.panel);
            let found = p.devices.iter().find(|d| d.id == id);
            found.map_or(id.to_string(), |d| d.name.clone())
        };
        self.change(|p| {
            p.busy.insert(id.into());
            p.starting.push(name.clone());
            p.open = Some(id.into());
        });
        let error = calls::post(c, calls::path(id, "boot"), "{}".into()).await;
        self.refresh(c).await;
        self.change(|p| {
            p.busy.remove(id);
            p.starting.retain(|n| *n != name);
            if error.is_some() {
                p.error = error;
                p.open = None;
            }
        });
    }

    async fn stop(&self, c: &dyn DaemonCalls, ids: Vec<String>) {
        self.change(|p| p.busy.extend(ids.iter().cloned()));
        for id in &ids {
            let error = calls::post(c, calls::path(id, "shutdown"), "{}".into()).await;
            self.change(|p| {
                for place in [&mut p.open, &mut p.floating] {
                    place.take_if(|open| open == id);
                }
            });
            self.refresh(c).await;
            self.change(|p| {
                p.busy.remove(id);
                p.error = error.or(p.error.take());
            });
        }
    }

    async fn install(&self, c: &dyn DaemonCalls) {
        self.change(|p| p.installing = true);
        let error = calls::install_tools(c).await;
        let tools = calls::toolchain(c).await;
        self.change(|p| {
            p.error = error.or(p.error.take());
            p.tools = tools;
            p.installing = false;
        });
    }

    async fn check_setup(&self, c: &dyn DaemonCalls) {
        fn check(p: &mut Panel) -> &mut DeviceCheck {
            if p.step == 0 {
                &mut p.hub
            } else {
                &mut p.simulators
            }
        }
        self.change(|p| *check(p) = DeviceCheck::Working);
        self.refresh(c).await;
        self.change(|p| {
            let found = !p.devices.is_empty();
            let ready = found || (p.step == 0 && p.warning.is_none());
            *check(p) = if ready {
                DeviceCheck::Ready
            } else {
                DeviceCheck::Failed
            };
        });
    }
}

#[uniffi::export]
impl DevicePanel {
    /// `machine`: name of the machine the daemon runs on, for the setup.
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        state: Arc<DeviceState>,
        machine: String,
        observer: Arc<dyn DevicePanelObserver>,
    ) -> Self {
        let panel = Panel {
            show_setup: !state.pref_bool(SETUP_DONE).unwrap_or(false),
            ..Default::default()
        };
        DevicePanel {
            client,
            state,
            inner: Arc::new(Rules {
                machine,
                panel: Mutex::new(panel),
                observer,
            }),
        }
    }

    pub fn view(&self) -> DevicePanelView {
        lock(&self.inner.panel).view(&self.inner.machine)
    }

    /// The panel shows. Call `refresh_hosts` beside it, then `tick` every 2 s.
    pub async fn opened(&self) {
        let r = Arc::clone(&self.inner);
        job(&self.client, |c| async move { r.open(&c).await }).await;
    }

    /// Every 2 s while the panel shows, one at a time.
    pub async fn tick(&self) {
        let r = Arc::clone(&self.inner);
        let hosts = job(&self.client, |c| async move { r.tick(&c).await }).await;
        if hosts == Some(true)
            && let Some(rt) = self.client.runtime.as_ref()
        {
            let (r, client) = (Arc::clone(&self.inner), Arc::clone(&self.client));
            rt.spawn(async move { r.refresh_hosts(client.as_ref(), false).await });
        }
    }

    /// "Refresh devices", "Retry".
    pub async fn refresh(&self) {
        let r = Arc::clone(&self.inner);
        job(&self.client, |c| async move { r.refresh(&c).await }).await;
    }

    /// `force`: ask the hosts again ("Refresh devices", "Retry" of a host).
    pub async fn refresh_hosts(&self, force: bool) {
        let r = Arc::clone(&self.inner);
        job(
            &self.client,
            |c| async move { r.refresh_hosts(&c, force).await },
        )
        .await;
    }

    pub async fn start_device(&self, id: String) {
        let r = Arc::clone(&self.inner);
        job(&self.client, |c| async move { r.start(&c, &id).await }).await;
    }

    /// One after another. "Stop all devices" gives the running ones.
    pub async fn stop_devices(&self, ids: Vec<String>) {
        let r = Arc::clone(&self.inner);
        job(&self.client, |c| async move { r.stop(&c, ids).await }).await;
    }

    pub async fn install_tools(&self) {
        let r = Arc::clone(&self.inner);
        job(&self.client, |c| async move { r.install(&c).await }).await;
    }

    /// None: back to the list.
    pub fn open_device(&self, id: Option<String>) {
        self.inner.change(|p| p.open = id);
    }

    /// "Float device over chat": the panel closes, the device shows over the chat. None: closed.
    pub fn float_device(&self, id: Option<String>) {
        self.inner.change(|p| {
            if id.is_some() {
                p.open = None;
            }
            p.floating = id;
        });
    }

    /// "Return device to the panel".
    pub fn return_device(&self) {
        self.inner
            .change(|p| p.open = p.floating.take().or(p.open.take()));
    }

    pub fn dismiss_error(&self) {
        self.inner.change(|p| p.error = None);
    }

    /// The same warning does not come back.
    pub fn dismiss_warning(&self) {
        self.inner
            .change(|p| p.dismissed_warning = p.warning.clone());
    }

    /// "Set up devices".
    pub fn show_setup(&self) {
        self.inner.change(|p| {
            p.show_setup = true;
            p.step = 0;
            p.hub = DeviceCheck::Idle;
            p.simulators = DeviceCheck::Idle;
        });
    }

    /// The button of the step shown.
    pub async fn check_setup(&self) {
        let r = Arc::clone(&self.inner);
        job(&self.client, |c| async move { r.check_setup(&c).await }).await;
    }

    /// "Continue" and "Back".
    pub fn setup_step(&self, step: u32) {
        self.inner.change(|p| p.step = step.min(2));
    }

    /// "Done".
    pub fn finish_setup(&self) -> Result<(), StateError> {
        self.state.set_pref(SETUP_DONE, true.into())?;
        self.inner.change(|p| p.show_setup = false);
        Ok(())
    }
}

/// Written from `DeviceSurfaceViews.swift`.
#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    struct Quiet;
    impl DevicePanelObserver for Quiet {
        fn on_change(&self) {}
    }
    fn rules() -> Rules {
        Rules {
            machine: "Studio".into(),
            panel: Mutex::default(),
            observer: Arc::new(Quiet),
        }
    }
    fn view(r: &Rules) -> DevicePanelView {
        lock(&r.panel).view(&r.machine)
    }
    fn list(state: &str) -> (&'static str, u16, String) {
        let d = format!(
            r#"{{"id":"A","name":"iPhone","platform":"ios","runtime":"iOS 27.0","state":"{state}","is_available":true}}"#
        );
        (
            "GET /api/devices/discovery",
            200,
            format!(r#"{{"devices":[{d}]}}"#),
        )
    }
    fn focus(at: i64) -> (&'static str, u16, String) {
        (
            "GET /api/devices/focus",
            200,
            format!(r#"{{"device_id":"A","at":{at}}}"#),
        )
    }

    #[tokio::test]
    async fn starting_a_device_opens_it() {
        let r = rules();
        assert!(view(&r).empty.unwrap().loading);
        r.refresh(&Script::new([list("Shutdown")])).await;
        assert_eq!(view(&r).stage, DevicePanelStage::List);
        let s = Script::new([
            ("POST /api/devices/A/boot", 200, String::new()),
            list("Booted"),
        ]);
        r.start(&s, "A").await;
        s.done();
        let v = view(&r);
        assert!(matches!(v.stage, DevicePanelStage::Open { .. }));
        assert!(v.busy.is_empty() && v.starting.is_none() && v.offers_stop_all);
        let s = Script::new([
            ("POST /api/devices/A/shutdown", 500, "Invalid device".into()),
            list("Shutdown"),
        ]);
        r.stop(&s, vec!["A".into()]).await;
        let v = view(&r);
        assert_eq!((v.open_id, v.can_stop_all), (None, false));
        let e = v.error.unwrap();
        assert_eq!(
            e.text,
            "This device is no longer available. Refresh devices."
        );
        assert_eq!(e.details.as_deref(), Some("Invalid device"));
    }

    #[tokio::test]
    async fn a_device_that_does_not_start_goes_back_to_the_list() {
        let r = rules();
        let boot = ("POST /api/devices/A/boot", 500, "No luck".to_string());
        r.start(&Script::new([boot, list("Shutdown")]), "A").await;
        let v = view(&r);
        assert_eq!(v.stage, DevicePanelStage::List);
        assert_eq!(v.error.unwrap().details, None);
    }

    #[tokio::test]
    async fn the_panel_follows_the_device_an_agent_opens() {
        let r = rules();
        lock(&r.panel).show_setup = true;
        let tools = ("GET /api/devices/toolchain", 404, String::new());
        r.open(&Script::new([list("Booted"), tools, focus(5)]))
            .await;
        assert!(matches!(view(&r).stage, DevicePanelStage::Setup { .. }));
        // The same one: nothing. Every third tick reads the list.
        r.tick(&Script::new([focus(5)])).await;
        r.tick(&Script::new([focus(5)])).await;
        let s = Script::new([list("Booted"), focus(6), list("Booted")]);
        r.tick(&s).await;
        s.done();
        assert!(matches!(view(&r).stage, DevicePanelStage::Open { .. }));
        // A device is open: the lists wait.
        for i in 4..=15 {
            assert!(!r.tick(&Script::new([focus(6)])).await, "{i}");
        }
        lock(&r.panel).open = None;
        lock(&r.panel).ticks = 29;
        assert!(r.tick(&Script::new([list("Booted"), focus(6)])).await);
    }

    #[tokio::test]
    async fn a_lost_request_keeps_the_list() {
        let r = rules();
        r.refresh(&Script::new([list("Booted")])).await;
        let none = || {
            Script::new([
                ("GET /api/devices/discovery", 0, String::new()),
                ("GET /api/devices", 0, String::new()),
            ])
        };
        r.refresh(&none()).await;
        assert_eq!(view(&r).devices.len(), 1);
        let r = rules();
        r.refresh(&none()).await;
        assert!(view(&r).empty.unwrap().failed);
    }

    #[tokio::test]
    async fn the_setup_checks_the_hub_then_the_simulators() {
        let r = rules();
        lock(&r.panel).show_setup = true;
        let empty = |w: &str| {
            Script::new([(
                "GET /api/devices/discovery",
                200,
                format!(r#"{{"devices":[],"warning":{w}}}"#),
            )])
        };
        let ready = |r: &Rules| match view(r).stage {
            DevicePanelStage::Setup { setup } => setup.can_continue,
            _ => panic!(),
        };
        r.check_setup(&empty(r#""no simctl""#)).await;
        assert!(!ready(&r));
        assert_eq!(view(&r).warning.as_deref(), Some("no simctl"));
        r.check_setup(&empty("null")).await;
        assert!(ready(&r));
        lock(&r.panel).step = 1;
        r.check_setup(&empty("null")).await;
        assert!(!ready(&r));
        r.check_setup(&Script::new([list("Shutdown")])).await;
        assert!(ready(&r));
    }
}
