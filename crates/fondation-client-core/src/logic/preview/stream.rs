//! What the apps hold of the machine's browser: one [`PreviewStream`] per tab shown.

use std::sync::{Arc, LazyLock};

use serde_json::json;

use super::control::{PreviewController, PreviewDrive};
use super::session::{Out, Session};
use crate::client::FondationClient;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::viewer::{Link, ViewPoint, ViewSize};
use crate::request::{QueryItem, RequestMethod};
use crate::transfer::{BytesOptions, FilePart, RequestBody};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewOptions {
    pub thread_id: String,
    pub tab_id: String,
    /// `preview_viewer_id`.
    pub viewer_id: String,
}

/// The name of this device among the viewers, made once. `platform`: `android` or `win`.
#[uniffi::export]
pub fn preview_viewer_id(state: &DeviceState, platform: String) -> Result<String, StateError> {
    let key = if platform == "win" {
        "fondation.mac.previewViewerId"
    } else {
        "fondation.mobile.previewViewerId"
    };
    if let Some(id) = state.pref_str(key) {
        return Ok(id);
    }
    let id = format!("{platform}:{}", uuid::Uuid::new_v4());
    state.set_pref(key, id.clone().into())?;
    Ok(id)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PreviewStatus {
    Connecting,
    Streaming,
    Failed { message: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PreviewDialogKind {
    /// Accept or dismiss.
    Message,
    /// With a text.
    Prompt,
    /// "Username" and "Password".
    Auth,
}

/// A dialog of the page. Without control: "Take control to respond."
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewDialog {
    pub kind: PreviewDialogKind,
    pub message: String,
    /// First text of the field.
    pub default_text: String,
    pub auth_challenge_id: Option<String>,
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewDialogAnswer {
    pub accept: bool,
    /// The text of a prompt, the user name of a sign-in.
    pub text: String,
    pub password: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewFileChooser {
    pub id: String,
    pub multiple: bool,
    /// The `accept` attribute of the page.
    pub accept: String,
    /// "The page asks for a file."
    pub title: String,
    /// "Choose file".
    pub button: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewSelectOption {
    pub label: String,
    pub disabled: bool,
}

/// A list of the page, shown as a sheet ("Choose an option").
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewSelectMenu {
    pub id: String,
    pub options: Vec<PreviewSelectOption>,
    pub selected_index: Option<u32>,
}

/// A file the page sent: read it with `request_bytes`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewDownload {
    pub file_name: String,
    /// "<file_name> from <host> was downloaded instead."
    pub host: Option<String>,
    pub path: String,
    pub query: Vec<QueryItem>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PreviewView {
    pub status: PreviewStatus,
    /// Size of the page in CSS pixels.
    pub viewport: ViewSize,
    pub can_operate: bool,
    /// None before the machine said.
    pub controller: Option<PreviewController>,
    pub generation: i64,
    /// The same in words, with the buttons to show.
    pub drive: PreviewDrive,
    pub dialog: Option<PreviewDialog>,
    pub file_chooser: Option<PreviewFileChooser>,
    pub select_menu: Option<PreviewSelectMenu>,
    pub download: Option<PreviewDownload>,
    /// To run on the machine when its browser cannot start.
    pub host_setup_command: Option<String>,
    /// The page answers but no picture comes (`preview_not_drawing_text`).
    pub not_drawing: bool,
    /// The last tap was on a field: open the keyboard.
    pub keyboard: bool,
    /// The tab is closed: no "Reconnect".
    pub gone: bool,
}

#[uniffi::export]
pub fn preview_not_drawing_text() -> String {
    "The server's browser loaded this page but is not drawing it. Try reloading, or open the page in a browser on this computer.".into()
}

/// One finger over the page, in points of the pane.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum PreviewPan {
    Began {
        at: ViewPoint,
        pane: ViewSize,
    },
    /// Since the start.
    Moved {
        translation: ViewPoint,
    },
    /// Points per second.
    Ended {
        velocity: ViewPoint,
    },
    Canceled,
}

/// Told in order, on a thread of its own.
#[uniffi::export(with_foreign)]
pub trait PreviewObserver: Send + Sync {
    fn on_view(&self, view: PreviewView);
    /// A JPEG of the page.
    fn on_frame(&self, image: Vec<u8>);
}

/// A tab of the machine's browser on this screen. Dropping it leaves the tab.
#[derive(uniffi::Object)]
pub struct PreviewStream {
    client: Arc<FondationClient>,
    options: PreviewOptions,
    link: Arc<Link<Session>>,
}

/// A form without any part.
static EMPTY_FORM: LazyLock<RequestBody> = LazyLock::new(|| RequestBody::Bytes {
    content_type: "multipart/form-data; boundary=fondation".into(),
    data: b"--fondation--\r\n".to_vec(),
});

impl PreviewStream {
    fn act(&self, f: impl FnOnce(&mut Session, &mut super::session::Effects)) {
        self.link.with(|s, _| s.change(f));
    }

    fn operate(&self, body: serde_json::Value) {
        self.act(|s, e| s.operate(body, e));
    }
}

#[uniffi::export]
impl PreviewStream {
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        options: PreviewOptions,
        observer: Arc<dyn PreviewObserver>,
    ) -> Self {
        let show = Box::new(move |out| match out {
            Out::View(v) => observer.on_view(*v),
            Out::Frame(data) => observer.on_frame(data),
        });
        PreviewStream {
            link: Link::new(Arc::clone(&client), Session::new(options.clone()), show),
            client,
            options,
        }
    }

    pub fn view(&self) -> PreviewView {
        self.link.read(|s| s.view.clone())
    }

    /// The largest pictures wanted, in pixels: the size of the pane times the screen's scale.
    /// "Reconnect" stops, then starts with 1280 by 1280.
    pub fn start(&self, max_width: u32, max_height: u32) {
        self.link.with(|s, _| s.start(max_width, max_height));
    }

    pub fn stop(&self) {
        self.link.with(|s, _| s.stop());
    }

    /// The page takes the size of the pane, like a browser of this device. `scale`: pixels per
    /// point of the screen.
    pub fn fit_pane(&self, size: ViewSize, scale: f64) {
        self.link.with(|s, now| {
            s.fit_pane(size, scale, now);
            vec![]
        });
    }

    pub fn take_control(&self) {
        self.act(|s, e| s.send(json!({"type": "takeControl"}), e));
    }

    pub fn release_control(&self) {
        self.act(|s, e| s.send(json!({"type": "releaseControl"}), e));
    }

    /// The calls below take control first when they can.
    pub fn navigate(&self, url: String) {
        self.operate(json!({"type": "navigate", "url": url}));
    }

    pub fn go_back(&self) {
        self.operate(json!({"type": "history", "delta": -1}));
    }

    pub fn go_forward(&self) {
        self.operate(json!({"type": "history", "delta": 1}));
    }

    pub fn reload(&self) {
        self.operate(json!({"type": "reload", "ignoreCache": false}));
    }

    /// Nothing happens without control: show `PreviewDrive::watch_hint`.
    pub fn tap(&self, at: ViewPoint, pane: ViewSize) {
        self.act(|s, e| s.tap(at, pane, e));
    }

    /// A mouse drag: `moved` since `start`. Ended under 6 points, it is a click.
    pub fn mouse_drag(&self, start: ViewPoint, moved: ViewPoint, pane: ViewSize, ended: bool) {
        self.act(|s, e| s.mouse_drag(start, moved, pane, ended, e));
    }

    /// One finger scrolls the page, which goes on after a flick.
    pub fn finger_pan(&self, event: PreviewPan) {
        self.link
            .with(|s, now| s.change(|s, e| s.finger_pan(event, now, e)));
    }

    /// The hidden field of the keyboard changed. True: empty it.
    pub fn typed(&self, old: String, new: String) -> bool {
        let mut clear = false;
        self.act(|s, e| clear = s.typed(&old, &new, e));
        clear
    }

    /// A key of a real keyboard that types no text: an arrow, Tab, Escape. `modifiers`: Alt 1, Ctrl 2,
    /// Shift 8, added.
    pub fn press(&self, key: String, code: String, key_code: u32, modifiers: u32) {
        self.act(|s, e| s.press(&key, &code, key_code, modifiers, e));
    }

    /// Return on the keyboard. Empty the hidden field after it.
    pub fn enter(&self) {
        self.act(|s, e| s.enter(e));
    }

    pub fn answer_dialog(&self, answer: PreviewDialogAnswer) {
        self.act(|s, e| s.answer_dialog(answer, e));
    }

    pub fn answer_select(&self, index: u32) {
        self.act(|s, e| s.answer_select(index, e));
    }

    /// The menu was closed without a choice.
    pub fn close_select(&self) {
        self.act(|s, _| s.view.select_menu = None);
    }

    /// Paths of the files for the page; none cancels its request. The error, or none.
    pub async fn upload(&self, paths: Vec<String>) -> Option<String> {
        let chooser = self.link.read(|s| s.view.file_chooser.clone())?;
        let part = |path: String| FilePart {
            name: "file".into(),
            file_name: std::path::Path::new(&path)
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default(),
            content_type: "application/octet-stream".into(),
            path,
        };
        let body = if paths.is_empty() {
            EMPTY_FORM.clone()
        } else {
            RequestBody::Form {
                parts: paths.into_iter().map(part).collect(),
            }
        };
        let query = [
            ("threadId", &self.options.thread_id),
            ("tabId", &self.options.tab_id),
            ("chooser", &chooser.id),
        ]
        .map(|(name, value)| QueryItem {
            name: name.into(),
            value: value.clone(),
        });
        let options = BytesOptions {
            any_status: true,
            ..Default::default()
        };
        let path = "/api/preview-stream/upload".to_string();
        let answer = self
            .client
            .request_bytes(
                RequestMethod::Post,
                path,
                query.into(),
                Some(body),
                options,
                None,
            )
            .await;
        match answer {
            Ok(r) if (200..300).contains(&r.status) => {
                self.act(|s, _| s.view.file_chooser = None);
                None
            }
            Ok(r) => Some(
                String::from_utf8(r.data.unwrap_or_default())
                    .unwrap_or("The upload was refused.".into()),
            ),
            Err(_) => Some("The upload was refused.".into()),
        }
    }
}

impl Drop for PreviewStream {
    fn drop(&mut self) {
        self.stop();
    }
}

/// How to draw the picture and name it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PreviewPicture {
    /// Pixels of the picture per CSS pixel, 1 at least.
    pub scale: f64,
    /// "Browser page" or "PDF document".
    pub label: String,
}

#[uniffi::export]
pub fn preview_picture(
    frame_width: u32,
    viewport: ViewSize,
    page_url: Option<String>,
) -> PreviewPicture {
    let url = page_url.unwrap_or_default();
    let path = url.split(['?', '#']).next().unwrap_or_default();
    PreviewPicture {
        scale: if viewport.width > 0.0 {
            (f64::from(frame_width) / viewport.width).max(1.0)
        } else {
            1.0
        },
        label: if path.to_lowercase().ends_with(".pdf") {
            "PDF document"
        } else {
            "Browser page"
        }
        .into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written from `PreviewViewerIdentity` and `framePixelScale`.
    #[test]
    fn identity_is_kept_and_pictures_are_named() {
        let d = DeviceState::in_memory();
        let id = preview_viewer_id(&d, "android".into()).unwrap();
        assert!(id.starts_with("android:"));
        assert_eq!(preview_viewer_id(&d, "android".into()).unwrap(), id);
        let v = ViewSize::new(400.0, 800.0);
        let p = preview_picture(800, v, Some("https://a.b/C.PDF?x=1".into()));
        assert_eq!((p.scale, p.label.as_str()), (2.0, "PDF document"));
        let p = preview_picture(200, v, None);
        assert_eq!((p.scale, p.label.as_str()), (1.0, "Browser page"));
    }
}
