//! The profile image: initials, the crop, and when to download it (`AccountAvatar.swift`).
//! Reading and writing the images is the app's.

use crate::logic::swift_text::prefix;

/// Drawn when the account has no image.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct AvatarFallback {
    /// Two letters at most, "?" without a name.
    pub initials: String,
    /// 0 to 1: the disc is HSB (hue, 0.45, 0.62), the letters are white.
    pub hue: f64,
}

fn initials(name: &str, email: &str) -> String {
    let words: Vec<&str> = name
        .split(|c: char| c.is_whitespace() || c == '-' || c == '_')
        .filter(|w| !w.is_empty())
        .collect();
    // An e-mail gives its first two parts, a name its first and its last word.
    let local = email.split('@').find(|p| !p.is_empty()).unwrap_or("");
    let parts: Vec<&str> = local
        .split(['.', '_', '-', '+'])
        .filter(|w| !w.is_empty())
        .collect();
    let (first, second) = match (words.as_slice(), parts.as_slice()) {
        ([one], _) => (*one, ""),
        ([first, .., last], _) => (*first, *last),
        (_, [first, second, ..]) => (*first, *second),
        (_, [one]) => (*one, ""),
        _ => return "?".into(),
    };
    format!("{}{}", prefix(first, 1), prefix(second, 1)).to_uppercase()
}

/// `seed`: the id of the profile, else the account id of the session, else empty. The hue of an
/// account never changes.
#[uniffi::export]
pub fn avatar_fallback(name: String, email: String, seed: String) -> AvatarFallback {
    let hash = seed.bytes().fold(2_166_136_261u32, |h, b| {
        (h ^ u32::from(b)).wrapping_mul(16_777_619)
    });
    AvatarFallback {
        initials: initials(&name, &email),
        hue: f64::from(hash % 360) / 360.0,
    }
}

/// A round crop over a square: at zoom 1 the image fills it. Everything but the size of the image
/// is in points of the screen.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct AvatarCrop {
    pub image_width: f64,
    pub image_height: f64,
    /// Side of the square.
    pub viewport: f64,
    /// 1 to 6.
    pub zoom: f64,
    /// How far the image was moved from the center.
    pub offset_x: f64,
    pub offset_y: f64,
}

/// What to draw and to cut.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct AvatarCropLayout {
    /// The crop with its zoom and its offset in range.
    pub crop: AvatarCrop,
    /// Size of the whole image on the screen.
    pub shown_width: f64,
    pub shown_height: f64,
    /// The square to cut, in pixels of the image.
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
    /// Side of the JPEG to send: 1024 at most, never larger than the cut. Quality 0.9, on white,
    /// without metadata.
    pub upload_side: u32,
}

/// Call it for each gesture, with the new zoom and offset. An image is opened at 3000 pixels at
/// most, with its orientation applied.
#[uniffi::export]
pub fn avatar_crop_layout(crop: AvatarCrop) -> AvatarCropLayout {
    let (w, h) = (crop.image_width, crop.image_height);
    let zoom = crop.zoom.clamp(1.0, 6.0);
    let scale = crop.viewport / w.min(h).max(1.0) * zoom;
    let axis = |size: f64, offset: f64| {
        let shown = size * scale;
        let most = ((shown - crop.viewport) / 2.0).max(0.0);
        let offset = offset.max(-most).min(most);
        let from = ((shown - crop.viewport) / 2.0 - offset) / scale;
        let to = (from + crop.viewport / scale).ceil().min(size);
        (shown, offset, from.floor().max(0.0), to)
    };
    let (shown_width, offset_x, x0, x1) = axis(w, crop.offset_x);
    let (shown_height, offset_y, y0, y1) = axis(h, crop.offset_y);
    let width = (x1 - x0).max(0.0);
    AvatarCropLayout {
        crop: AvatarCrop {
            zoom,
            offset_x,
            offset_y,
            ..crop
        },
        shown_width,
        shown_height,
        x: x0 as u32,
        y: y0 as u32,
        width: width as u32,
        height: (y1 - y0).max(0.0) as u32,
        upload_side: width.round().clamp(1.0, 1024.0) as u32,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AvatarStep {
    /// The image on screen is the right one.
    Keep,
    /// The account has none: show the initials and delete every file of `cache_prefix`.
    Clear { cache_prefix: String },
    /// Read `cache_file` (512 pixels at most). When it is not there or cannot be drawn, call
    /// again with `cache_failed`.
    ReadCache { cache_file: String },
    /// `GET /v1/account/avatar?size=512&v=<etag>`. If the profile still has this etag, write
    /// `cache_file`, delete the other files of `cache_prefix`, and show it. A failure keeps the
    /// image on screen; the next load of the profile tries again.
    Download {
        etag: String,
        cache_file: String,
        cache_prefix: String,
    },
}

/// Name of a cached image: letters, digits and `-` only, so an etag cannot leave the folder.
fn safe(s: &str) -> String {
    let kept = s.chars().filter(|c| c.is_alphanumeric() || *c == '-');
    kept.take(64).collect()
}

/// After each load of the profile. `etag`: of its image, none without one. `shown_etag`: of the
/// image on screen.
#[uniffi::export]
pub fn avatar_step(
    account_id: String,
    etag: Option<String>,
    shown_etag: Option<String>,
    cache_failed: bool,
) -> AvatarStep {
    let cache_prefix = format!("{}-", safe(&account_id));
    let Some(etag) = etag else {
        return AvatarStep::Clear { cache_prefix };
    };
    if shown_etag.as_ref() == Some(&etag) {
        return AvatarStep::Keep;
    }
    let cache_file = format!("{cache_prefix}{}.jpg", safe(&etag));
    if cache_failed {
        AvatarStep::Download {
            etag,
            cache_file,
            cache_prefix,
        }
    } else {
        AvatarStep::ReadCache { cache_file }
    }
}

/// The error under the photo when the service gave no text.
#[uniffi::export]
pub fn avatar_change_failure(removing: bool, message: Option<String>) -> String {
    message.filter(|m| !m.is_empty()).unwrap_or_else(|| {
        if removing {
            "The photo could not be removed."
        } else {
            "The photo could not be saved."
        }
        .into()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn initials_from_name_then_email() {
        for (name, email, expected) in [
            ("Ada Lovelace", "x@y.z", "AL"),
            ("  jean-luc  picard ", "", "JP"),
            ("Ada", "", "A"),
            ("", "grace.hopper@example.test", "GH"),
            ("", "linus@example.test", "L"),
            ("", "", "?"),
        ] {
            assert_eq!(initials(name, email), expected);
        }
        // FNV-1a of "a" is 0xe40c292c.
        let hue = avatar_fallback(String::new(), String::new(), "a".into()).hue;
        assert_eq!(hue, f64::from(0xe40c_292c_u32 % 360) / 360.0);
    }

    fn crop(zoom: f64, offset_x: f64, offset_y: f64) -> AvatarCropLayout {
        avatar_crop_layout(AvatarCrop {
            image_width: 2000.0,
            image_height: 1000.0,
            viewport: 200.0,
            zoom,
            offset_x,
            offset_y,
        })
    }

    #[test]
    fn crop_fills_viewport_and_clamps_pan() {
        let rect = |l: AvatarCropLayout| (l.x, l.y, l.width, l.height);
        let c = crop(1.0, 0.0, 0.0);
        assert_eq!((c.shown_width, c.shown_height), (400.0, 200.0));
        assert_eq!(rect(c), (500, 0, 1000, 1000));
        assert_eq!(c.upload_side, 1000);
        let c = crop(1.0, 1000.0, 50.0);
        assert_eq!((c.crop.offset_x, c.crop.offset_y, c.x), (100.0, 0.0, 0));
        let c = crop(2.0, 0.0, 0.0);
        assert_eq!(rect(c), (750, 250, 500, 500));
        assert_eq!(crop(50.0, 0.0, 0.0).crop.zoom, 6.0);
        assert_eq!(crop(0.1, 0.0, 0.0).crop.zoom, 1.0);
    }

    #[test]
    fn an_image_is_downloaded_once_per_etag() {
        let step = |etag: Option<&str>, shown: Option<&str>, failed| {
            avatar_step(
                "acc".into(),
                etag.map(Into::into),
                shown.map(Into::into),
                failed,
            )
        };
        assert_eq!(step(Some("e1"), Some("e1"), false), AvatarStep::Keep);
        assert_eq!(
            step(Some("e2"), Some("e1"), false),
            AvatarStep::ReadCache {
                cache_file: "acc-e2.jpg".into()
            }
        );
        let AvatarStep::Download {
            etag, cache_file, ..
        } = step(Some("../e"), None, true)
        else {
            panic!("download")
        };
        assert_eq!((etag.as_str(), cache_file.as_str()), ("../e", "acc-e.jpg"));
        assert_eq!(
            step(None, Some("e1"), false),
            AvatarStep::Clear {
                cache_prefix: "acc-".into()
            }
        );
        assert_eq!(
            avatar_change_failure(true, None),
            "The photo could not be removed."
        );
        assert_eq!(
            avatar_change_failure(false, Some("Too big.".into())),
            "Too big."
        );
    }
}
