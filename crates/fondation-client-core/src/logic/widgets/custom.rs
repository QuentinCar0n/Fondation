//! The widgets the user made: the list, the gallery, the buttons (`CustomWidgetStore`,
//! `CustomWidgetClient`, `CustomWidgetsModel`, `CustomWidgetActionIntent`,
//! `CustomWidgetProvider`). The list stays on the device, so that a widget is drawn at once.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use serde::Deserialize;
use serde_json::json;

use super::bindings::text;
use super::model::{Template, Widget, WidgetFamily};
use super::tree::{WidgetTree, tree};
use crate::client::{FondationClient, lock};
use crate::logic::calls::DaemonCalls;
use crate::logic::clock::LocalClock;
use crate::logic::drivers::job;
use crate::logic::plan::segment;
use crate::logic::{private_file, swift};

const PATH: &str = "/api/widgets";
const FILE: &str = "custom-widgets.json";
const TIMEOUT_MS: u64 = 15_000;
/// The machine reads the sources again.
const SLOW_MS: u64 = 40_000;
const MINUTE_MS: i64 = 60_000;

#[uniffi::export(with_foreign)]
pub trait CustomWidgetsObserver: Send + Sync {
    /// Draw the widgets again.
    fn on_change(&self);
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CustomWidgetInfo {
    pub id: String,
    pub name: String,
    pub description: String,
    /// The conversation that made it.
    pub thread_id: Option<String>,
    /// The sources that failed, one per line.
    pub errors: Option<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CustomWidgetTemplateInfo {
    pub id: String,
    pub name: String,
    pub description: String,
    /// The start of a message that asks for one.
    pub prompt: String,
}

/// When a widget on the home screen is drawn again.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WidgetSchedule {
    /// Now, then each minute of the next hour with a clock, or midnight with a count of days.
    pub draw_at_ms: Vec<i64>,
    /// Load the list again.
    pub load_at_ms: i64,
}

#[derive(Default)]
struct State {
    widgets: Vec<Widget>,
    templates: Vec<Template>,
    version: Option<u64>,
    error: Option<String>,
}

pub(super) struct List {
    state: Mutex<State>,
    file: PathBuf,
    observer: Option<Arc<dyn CustomWidgetsObserver>>,
}

#[derive(Deserialize)]
struct Kept {
    widgets: Vec<Widget>,
    templates: Vec<Template>,
}

#[derive(Deserialize)]
struct Listed {
    version: u64,
    widgets: Vec<Widget>,
}

#[derive(Deserialize)]
struct Gallery {
    templates: Vec<Template>,
}

/// The answer read, or the text to show.
async fn ask<T: serde::de::DeserializeOwned>(
    c: &dyn DaemonCalls,
    method: &'static str,
    path: String,
    timeout_ms: u64,
) -> Result<T, String> {
    let a = c
        .call(method, format!("{PATH}{path}"), None, timeout_ms)
        .await;
    if a.status == 0 {
        return Err("The machine did not answer.".into());
    }
    if a.ok() {
        return serde_json::from_str(&a.body)
            .map_err(|_| "The machine answered something this version cannot read.".into());
    }
    let o = swift::json_object(&a.body).unwrap_or_default();
    let errors = o.get("errors").and_then(|e| e.as_array());
    Err(match (errors, o.get("error")) {
        (Some(e), _) => e.iter().map(text).collect::<Vec<_>>().join("\n"),
        (None, Some(e)) => text(e),
        _ => format!("HTTP {}", a.status),
    })
}

impl List {
    pub(super) fn new(folder: &Path, observer: Option<Arc<dyn CustomWidgetsObserver>>) -> Self {
        let file = folder.join(FILE);
        let kept: Option<Kept> = std::fs::read_to_string(&file)
            .ok()
            .and_then(|t| serde_json::from_str(&t).ok());
        let (widgets, templates) = kept.map(|k| (k.widgets, k.templates)).unwrap_or_default();
        List {
            state: Mutex::new(State {
                widgets,
                templates,
                ..Default::default()
            }),
            file,
            observer,
        }
    }

    /// Kept on the device, and drawn again, only when the lists changed.
    fn change(&self, f: impl FnOnce(&mut State)) {
        let changed = {
            let mut s = lock(&self.state);
            let before = (s.widgets.clone(), s.templates.clone());
            f(&mut s);
            let changed = before.0 != s.widgets || before.1 != s.templates;
            if changed {
                let all = json!({"widgets": s.widgets, "templates": s.templates});
                private_file::write(&self.file, &all.to_string());
            }
            changed
        };
        if let Some(o) = self.observer.as_ref().filter(|_| changed) {
            o.on_change();
        }
    }

    fn fail(&self, error: Option<String>) {
        lock(&self.state).error = error;
    }

    fn replace(&self, w: Widget) {
        self.change(|s| match s.widgets.iter_mut().find(|x| x.id == w.id) {
            Some(old) => *old = w,
            None => s.widgets.push(w),
        });
    }

    pub(super) fn read<T>(&self, id: &str, f: impl FnOnce(&Widget) -> T) -> Option<T> {
        let s = lock(&self.state);
        s.widgets.iter().find(|w| w.id == id).map(f)
    }

    pub(super) async fn load(&self, c: &dyn DaemonCalls, templates: bool) -> bool {
        let done = match ask::<Listed>(c, "GET", String::new(), TIMEOUT_MS).await {
            Ok(list) => {
                self.change(|s| {
                    s.error = None;
                    s.version = Some(list.version);
                    s.widgets = list.widgets;
                });
                true
            }
            Err(e) => {
                self.fail(Some(e));
                false
            }
        };
        if (templates || lock(&self.state).templates.is_empty())
            && let Ok(g) = ask::<Gallery>(c, "GET", "/templates".into(), TIMEOUT_MS).await
        {
            self.change(|s| s.templates = g.templates);
        }
        done
    }

    /// The change shows at once; the machine then does it, and what it answers is the truth.
    pub(super) async fn run(&self, c: &dyn DaemonCalls, id: &str, action: &str) {
        self.change(|s| {
            if let Some(w) = s.widgets.iter_mut().find(|w| w.id == id) {
                w.apply(action);
            }
        });
        let path = format!("/{}/actions/{}", segment(id), segment(action));
        if let Ok(w) = ask(c, "POST", path, SLOW_MS).await {
            self.replace(w);
        }
    }

    pub(super) async fn refresh(&self, c: &dyn DaemonCalls, id: &str) {
        let path = format!("/{}/refresh", segment(id));
        if let Ok(w) = ask(c, "POST", path, SLOW_MS).await {
            self.replace(w);
        }
    }

    pub(super) async fn install(&self, c: &dyn DaemonCalls, template: &str) -> Option<String> {
        let path = format!("/templates/{}", segment(template));
        match ask::<Widget>(c, "POST", path, SLOW_MS).await {
            Ok(w) => {
                let id = w.id.clone();
                self.fail(None);
                self.replace(w);
                Some(id)
            }
            Err(e) => {
                self.fail(Some(e));
                None
            }
        }
    }

    pub(super) async fn delete(&self, c: &dyn DaemonCalls, id: &str) {
        self.change(|s| s.widgets.retain(|w| w.id != id));
        let path = format!("{PATH}/{}", segment(id));
        c.call("DELETE", path, None, TIMEOUT_MS).await;
    }
}

pub(super) fn schedule(w: Option<&Widget>, clock: LocalClock) -> WidgetSchedule {
    let now = clock.now_ms;
    let layouts = w.map_or(String::new(), |w| {
        serde_json::Value::Object(w.layouts.clone()).to_string()
    });
    let mut draw_at_ms = vec![now];
    if layouts.contains("\"now\"") {
        let next = (now.div_euclid(MINUTE_MS) + 1) * MINUTE_MS;
        draw_at_ms.extend((0..60).map(|i| next + i * MINUTE_MS));
    } else if layouts.contains("| days") {
        draw_at_ms.push(clock.start_ms(clock.today() + 1));
    }
    let minutes = w.map_or(30, |w| w.refresh_minutes).max(5);
    WidgetSchedule {
        draw_at_ms,
        load_at_ms: now.saturating_add(minutes.saturating_mul(MINUTE_MS)),
    }
}

/// One for the app and its home screen widgets.
#[derive(uniffi::Object)]
pub struct CustomWidgets {
    client: Arc<FondationClient>,
    list: Arc<List>,
}

#[uniffi::export]
impl CustomWidgets {
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        observer: Option<Arc<dyn CustomWidgetsObserver>>,
    ) -> Self {
        let list = Arc::new(List::new(Path::new(&client.data_dir), observer));
        CustomWidgets { client, list }
    }

    pub fn widgets(&self) -> Vec<CustomWidgetInfo> {
        let s = lock(&self.list.state);
        s.widgets
            .iter()
            .map(|w| CustomWidgetInfo {
                id: w.id.clone(),
                name: w.name.clone(),
                description: w.description.clone(),
                thread_id: w.thread_id.clone(),
                errors: w.error_summary(),
                updated_at_ms: w.updated_at_ms,
            })
            .collect()
    }

    pub fn templates(&self) -> Vec<CustomWidgetTemplateInfo> {
        let s = lock(&self.list.state);
        s.templates
            .iter()
            .map(|t| CustomWidgetTemplateInfo {
                id: t.id.clone(),
                name: t.name.clone(),
                description: t.description.clone(),
                prompt: t.prompt.clone(),
            })
            .collect()
    }

    /// Of the last load or install.
    pub fn error(&self) -> Option<String> {
        lock(&self.list.state).error.clone()
    }

    /// `None`: it is not there any more.
    pub fn draw(&self, id: &str, family: WidgetFamily, clock: LocalClock) -> Option<WidgetTree> {
        self.list.read(id, |w| tree(w, family, clock))
    }

    /// A template of the gallery, with its sample data.
    pub fn draw_template(
        &self,
        id: &str,
        family: WidgetFamily,
        clock: LocalClock,
    ) -> Option<WidgetTree> {
        let s = lock(&self.list.state);
        let t = s.templates.iter().find(|t| t.id == id)?;
        Some(tree(&t.widget, family, clock))
    }

    pub fn schedule(&self, id: &str, clock: LocalClock) -> WidgetSchedule {
        self.list
            .read(id, |w| schedule(Some(w), clock))
            .unwrap_or_else(|| schedule(None, clock))
    }

    /// `templates`: the gallery opens. `false`: the last list stays.
    pub async fn load(&self, templates: bool) -> bool {
        let l = Arc::clone(&self.list);
        job(&self.client, |c| async move { l.load(&c, templates).await })
            .await
            .unwrap_or(false)
    }

    /// A button of the widget (`WidgetTap::Action`).
    pub async fn run(&self, id: String, action: String) {
        let l = Arc::clone(&self.list);
        job(&self.client, |c| async move {
            l.run(&c, &id, &action).await;
        })
        .await;
    }

    /// Reads the sources again.
    pub async fn refresh(&self, id: String) {
        let l = Arc::clone(&self.list);
        job(&self.client, |c| async move { l.refresh(&c, &id).await }).await;
    }

    /// Makes a widget from a template: its id. `None`: see `error`.
    pub async fn install(&self, template_id: String) -> Option<String> {
        let l = Arc::clone(&self.list);
        job(&self.client, |c| async move {
            l.install(&c, &template_id).await
        })
        .await?
    }

    pub async fn delete(&self, id: String) {
        let l = Arc::clone(&self.list);
        job(&self.client, |c| async move { l.delete(&c, &id).await }).await;
    }
}
