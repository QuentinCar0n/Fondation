//! Drawing on the page, screenshots and recordings: names, texts and how long they stay.

use std::sync::Mutex;

use crate::client::lock;
use crate::logic::viewer::ViewPoint;

/// Local date and time of the device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct LocalTime {
    pub year: i32,
    pub month: u8,
    pub day: u8,
    pub hour: u8,
    pub minute: u8,
    pub second: u8,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BrowserCapture {
    Screenshot,
    Recording,
}

/// "Fondation Preview 2026-12-14 at 10.02.11.png". `recording_extension`: of the container the
/// platform writes, "mp4" for example (the Mac writes "mov").
#[uniffi::export]
pub fn browser_capture_name(
    kind: BrowserCapture,
    at: LocalTime,
    recording_extension: String,
) -> String {
    let (name, extension) = match kind {
        BrowserCapture::Screenshot => ("Preview", "png"),
        BrowserCapture::Recording => ("Recording", recording_extension.as_str()),
    };
    format!(
        "Fondation {name} {:04}-{:02}-{:02} at {:02}.{:02}.{:02}.{extension}",
        at.year, at.month, at.day, at.hour, at.minute, at.second
    )
}

/// Pixels of a recording: even, since H.264 refuses odd sides. `None`: there is no page.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct BrowserRecordingSize {
    pub width: u32,
    pub height: u32,
}

#[uniffi::export]
pub fn browser_recording_size(width: f64, height: f64) -> Option<BrowserRecordingSize> {
    (width > 1.0 && height > 1.0).then(|| BrowserRecordingSize {
        width: width as u32 / 2 * 2,
        height: height as u32 / 2 * 2,
    })
}

/// What just happened, for the toast.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BrowserToast {
    ScreenshotFailed,
    /// A card: name of the file, "Attach to chat", "Copy path", "Show in folder".
    ScreenshotSaved,
    /// The folder refused the file.
    ScreenshotCopied,
    RecordingNotStarted,
    /// A card, as for a screenshot. It stays until it is dismissed.
    RecordingSaved,
    RecordingNotSaved,
    PathCopied,
    ScreenshotPathNotCopied,
    RecordingPathNotCopied,
    CookiesCleared,
    CacheCleared,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BrowserToastView {
    pub text: String,
    /// None: until it is dismissed.
    pub shown_ms: Option<u32>,
}

#[uniffi::export]
pub fn browser_toast(toast: BrowserToast) -> BrowserToastView {
    use BrowserToast::*;
    BrowserToastView {
        text: match toast {
            ScreenshotFailed => "Screenshot failed",
            ScreenshotSaved => "Screenshot saved",
            ScreenshotCopied => "Screenshot copied to clipboard",
            RecordingNotStarted => "Unable to start recording",
            RecordingSaved => "Recording saved",
            RecordingNotSaved => "Unable to save recording",
            PathCopied => "Copied!",
            ScreenshotPathNotCopied => "Unable to copy screenshot path",
            RecordingPathNotCopied => "Unable to copy recording path",
            CookiesCleared => "Cookies cleared",
            CacheCleared => "Cache cleared",
        }
        .into(),
        shown_ms: match toast {
            ScreenshotSaved => Some(8_000),
            RecordingSaved => None,
            _ => Some(2_200),
        },
    }
}

/// The strokes over the page ("Draw on the preview"). A screenshot takes them when there are any.
#[derive(Default, uniffi::Object)]
pub struct BrowserDrawing {
    strokes: Mutex<Vec<Vec<ViewPoint>>>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BrowserDrawingView {
    pub strokes: Vec<Vec<ViewPoint>>,
    pub can_undo: bool,
    pub can_clear: bool,
}

#[uniffi::export]
impl BrowserDrawing {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// `begins`: the finger just came down.
    pub fn draw(&self, at: ViewPoint, begins: bool) -> BrowserDrawingView {
        self.change(|s| match s.last_mut() {
            Some(stroke) if !begins => stroke.push(at),
            _ => s.push(vec![at]),
        })
    }

    pub fn undo(&self) -> BrowserDrawingView {
        self.change(|s| drop(s.pop()))
    }

    /// "Clear drawing", "Done".
    pub fn clear(&self) -> BrowserDrawingView {
        self.change(Vec::clear)
    }
}

impl BrowserDrawing {
    fn change(&self, f: impl FnOnce(&mut Vec<Vec<ViewPoint>>)) -> BrowserDrawingView {
        let mut s = lock(&self.strokes);
        f(&mut s);
        BrowserDrawingView {
            strokes: s.clone(),
            can_undo: !s.is_empty(),
            can_clear: !s.is_empty(),
        }
    }
}

/// Written from `SurfaceViews.swift` and `BrowserRecording.swift`.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn captures_are_named_by_the_time() {
        let at = LocalTime {
            year: 2026,
            month: 12,
            day: 4,
            hour: 10,
            minute: 2,
            second: 11,
        };
        assert_eq!(
            browser_capture_name(BrowserCapture::Recording, at, "mov".into()),
            "Fondation Recording 2026-12-04 at 10.02.11.mov"
        );
        assert_eq!(
            browser_capture_name(BrowserCapture::Screenshot, at, "mov".into()),
            "Fondation Preview 2026-12-04 at 10.02.11.png"
        );
        let size = browser_recording_size(801.9, 600.0).unwrap();
        assert_eq!((size.width, size.height), (800, 600));
        assert_eq!(browser_recording_size(1.0, 600.0), None);
        assert_eq!(browser_toast(BrowserToast::RecordingSaved).shown_ms, None);
        assert_eq!(
            browser_toast(BrowserToast::CacheCleared).shown_ms,
            Some(2_200)
        );
    }

    #[test]
    fn strokes_are_undone_one_by_one() {
        let d = BrowserDrawing::new();
        let p = |x| ViewPoint::new(x, 0.0);
        d.draw(p(1.0), true);
        d.draw(p(2.0), false);
        let v = d.draw(p(3.0), true);
        assert_eq!(v.strokes, [vec![p(1.0), p(2.0)], vec![p(3.0)]]);
        assert_eq!(d.undo().strokes.len(), 1);
        let v = d.undo();
        assert!(!v.can_undo && v.strokes.is_empty());
        assert!(d.undo().strokes.is_empty());
        // A move without a start is a stroke too.
        assert_eq!(d.draw(p(1.0), false).strokes.len(), 1);
        assert!(!d.clear().can_clear);
    }
}
