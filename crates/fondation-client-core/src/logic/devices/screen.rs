//! The live screen of a device: the video when there is one, else pictures (`DeviceOpenView`,
//! `DeviceLiveThumb`).

use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use tokio_util::sync::CancellationToken;

use super::calls::{self, Picture};
use super::touch::{DeviceTouch, DeviceTurn, UNKNOWN_ASPECT};
use super::video::{DeviceProfile, Video, VideoOut, VideoState};
use crate::client::{FondationClient, lock};
use crate::logic::desktop::packets::{DesktopFormat, DesktopFrame};
use crate::logic::viewer::{Link, ViewSize};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceScreenOptions {
    pub device_id: String,
    /// Of `DeviceInfo`. Android devices have no video.
    pub platform: String,
    pub profile: DeviceProfile,
    /// The machine is not on the local network (`is_local_network_host`).
    pub relay: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceScreenView {
    /// The video runs; else the pictures of `on_picture` show.
    pub live_video: bool,
    /// Pixels of the video.
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub fps: u32,
    pub rtt_ms: Option<u32>,
    /// For `DevicePictureLayout::direct`.
    pub direct_touch: bool,
    /// Why there is no video.
    pub reason: Option<String>,
    /// Shown before the first picture.
    pub waiting_text: String,
}

/// Told in order for the video; the pictures come beside it, on another thread.
#[uniffi::export(with_foreign)]
pub trait DeviceScreenObserver: Send + Sync {
    fn on_view(&self, view: DeviceScreenView);
    /// H.264, as for the remote desktop.
    fn on_format(&self, format: DesktopFormat);
    fn on_frame(&self, frame: DesktopFrame);
    /// A JPEG, or a PNG of an older machine. Decode it off the main thread; show it without
    /// animation while there is no video.
    fn on_picture(&self, data: Vec<u8>);
}

struct Screen {
    client: Arc<FondationClient>,
    device: String,
    video: Option<Arc<Link<Video>>>,
    profile: Mutex<DeviceProfile>,
    /// The machine answered once.
    answered: AtomicBool,
    observer: Arc<dyn DeviceScreenObserver>,
}

impl Screen {
    fn look<T>(&self, f: impl FnOnce(&Video) -> T) -> Option<T> {
        self.video.as_ref().map(|v| v.read(f))
    }

    fn view(&self) -> DeviceScreenView {
        let text = if self.answered.load(SeqCst) {
            "Waiting for device video…"
        } else {
            "Connecting video…"
        };
        let mut view = DeviceScreenView {
            live_video: false,
            width: None,
            height: None,
            fps: 0,
            rtt_ms: None,
            direct_touch: false,
            reason: None,
            waiting_text: text.into(),
        };
        self.look(|v| {
            view.live_video = v.state == VideoState::Live;
            view.width = v.size.map(|s| s.0);
            view.height = v.size.map(|s| s.1);
            view.fps = v.fps;
            view.rtt_ms = v.rtt_ms;
            view.direct_touch = v.direct_touch && view.live_video;
            if let VideoState::Unavailable(reason) = &v.state {
                view.reason = reason.clone();
            }
        });
        view
    }

    fn told(&self, out: VideoOut) {
        match out {
            VideoOut::Changed => self.observer.on_view(self.view()),
            VideoOut::Format(f) => self.observer.on_format(f),
            VideoOut::Frame(f) => self.observer.on_frame(f),
        }
    }

    fn answer(&self) {
        if !self.answered.swap(true, SeqCst) {
            self.observer.on_view(self.view());
        }
    }

    /// Pictures while there is no video.
    async fn pictures(self: Arc<Self>) {
        let mut tag = None;
        loop {
            let focus = *lock(&self.profile) == DeviceProfile::Focus;
            let state = self.look(|v| v.state.clone());
            if state == Some(VideoState::Live) {
                self.answer();
                sleep(if focus { 250 } else { 500 }).await;
                continue;
            }
            let wait = match (focus, state) {
                (false, _) => 1200,
                // The video is about to come: do not hold the first picture.
                (true, Some(VideoState::Connecting)) => 400,
                (true, _) => 1500,
            };
            let picture = calls::next_picture(&self.client, &self.device, tag.clone(), wait).await;
            let failed = picture == Picture::Failed;
            if let Picture::New { data, tag: new } = picture {
                self.observer.on_picture(data);
                tag = Some(new);
            }
            self.answer();
            let profile = *lock(&self.profile);
            match profile {
                DeviceProfile::Focus if failed => sleep(700).await,
                DeviceProfile::Focus => {}
                DeviceProfile::Tile => sleep(350).await,
                DeviceProfile::Peek => sleep(1000).await,
            }
        }
    }
}

async fn sleep(ms: u64) {
    tokio::time::sleep(Duration::from_millis(ms)).await;
}

/// A device on the screen. Make one per place it shows, and stop it when the place is hidden: the
/// machine stops a device nobody watches.
#[derive(uniffi::Object)]
pub struct DeviceScreen {
    screen: Arc<Screen>,
    running: Mutex<Option<CancellationToken>>,
}

#[uniffi::export]
impl DeviceScreen {
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        options: DeviceScreenOptions,
        observer: Arc<dyn DeviceScreenObserver>,
    ) -> Self {
        let screen = Arc::new_cyclic(|me: &Weak<Screen>| {
            let me = me.clone();
            let id = options.device_id.clone();
            let video = Video::new(id, options.relay, options.profile);
            let show = Box::new(move |out| {
                if let Some(screen) = me.upgrade() {
                    screen.told(out);
                }
            });
            Screen {
                video: (options.platform != "android")
                    .then(|| Link::new(Arc::clone(&client), video, show)),
                client,
                device: options.device_id,
                profile: Mutex::new(options.profile),
                answered: AtomicBool::new(false),
                observer,
            }
        });
        DeviceScreen {
            screen,
            running: Mutex::new(None),
        }
    }

    pub fn view(&self) -> DeviceScreenView {
        self.screen.view()
    }

    pub fn start(&self) {
        let mut running = lock(&self.running);
        if running.is_some() {
            return;
        }
        let token = CancellationToken::new();
        if let Some(v) = &self.screen.video {
            v.with(Video::start);
        }
        if let Some(rt) = self.screen.client.runtime.as_ref() {
            let work = Arc::clone(&self.screen).pictures();
            let stop = token.clone();
            rt.spawn(async move {
                tokio::select! {
                    _ = stop.cancelled() => {}
                    _ = work => {}
                }
            });
        }
        *running = Some(token);
    }

    pub fn stop(&self) {
        if let Some(token) = lock(&self.running).take() {
            token.cancel();
        }
        if let Some(v) = &self.screen.video {
            v.with(|v, _| v.stop());
        }
    }

    /// The same screen at another place.
    pub fn set_profile(&self, profile: DeviceProfile) {
        *lock(&self.screen.profile) = profile;
        if let Some(v) = &self.screen.video {
            v.with(|v, _| v.set_profile(profile));
        }
    }

    pub fn touch(&self, touch: DeviceTouch) {
        if let Some(v) = &self.screen.video {
            v.with(|v, _| v.touch(touch));
        }
    }

    /// The decoder was lost (the app was in the background).
    pub fn decoder_lost(&self) {
        if let Some(v) = &self.screen.video {
            v.with(|v, _| v.decoder_lost());
        }
    }
}

impl Drop for DeviceScreen {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Texts around the screen of the open device.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DeviceScreenText {
    pub landscape: bool,
    pub turn: DeviceTurn,
    /// Width over height to draw.
    pub aspect: f64,
    /// "iPhone 16 screen, portrait, This machine · iOS 27.0".
    pub label: String,
    /// "Live video" or "Live frames".
    pub value: String,
}

/// `picture`: size of the video, else of the picture. `orientation`: what the last rotation
/// confirmed, `portrait` at the start.
#[uniffi::export]
pub fn device_screen_text(
    name: String,
    runtime: String,
    orientation: String,
    picture: Option<ViewSize>,
    live_video: bool,
) -> DeviceScreenText {
    let size = picture.filter(|p| p.height > 0.0);
    let landscape = orientation != "portrait" || size.is_some_and(|p| p.width > p.height);
    let turn = DeviceTurn::needed(&orientation, picture);
    let side = if landscape { "landscape" } else { "portrait" };
    DeviceScreenText {
        landscape,
        turn,
        aspect: match size.filter(|p| p.width > 0.0) {
            None => UNKNOWN_ASPECT,
            Some(p) if turn == DeviceTurn::None => p.width / p.height,
            Some(p) => p.height / p.width,
        },
        label: format!("{name} screen, {side}, This machine · {runtime}"),
        value: if live_video {
            "Live video"
        } else {
            "Live frames"
        }
        .into(),
    }
}

/// The error when the screen is touched without the tools.
#[uniffi::export]
pub fn device_input_unavailable() -> String {
    "Device input needs agent-device. Install it from the Devices list.".into()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written from `DeviceOpenView`. The loop itself is in `tests/viewers.rs`.
    #[test]
    fn the_label_tells_the_side() {
        let t = |o: &str, w, h| {
            device_screen_text(
                "iPhone".into(),
                "iOS 27.0".into(),
                o.into(),
                Some(ViewSize::new(w, h)),
                true,
            )
        };
        let upright = t("portrait", 100.0, 200.0);
        assert_eq!(
            upright.label,
            "iPhone screen, portrait, This machine · iOS 27.0"
        );
        assert_eq!(
            (upright.aspect, upright.value.as_str()),
            (0.5, "Live video")
        );
        let turned = t("landscapeLeft", 100.0, 200.0);
        assert!(turned.landscape && turned.turn == DeviceTurn::Left);
        assert_eq!(turned.aspect, 2.0);
        assert!(t("portrait", 200.0, 100.0).landscape);
    }
}
