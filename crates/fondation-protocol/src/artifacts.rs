//! Artifacts and media an agent shows in a conversation (#29, #30, #31).
//! Contract: docs/specs/2026-12-23-artifacts-and-media.md.

use serde::{Deserialize, Serialize};

use crate::AssetRef;

/// States of an [`ArtifactCard`]. Kept as text on the wire: an older app that meets a state it
/// does not know draws the page it has.
pub mod artifact_state {
    /// The agent announced the artifact, there is no version yet.
    pub const CREATING: &str = "creating";
    pub const READY: &str = "ready";
    /// A new version is on its way. The last good version stays on the card.
    pub const UPDATING: &str = "updating";
    /// The last attempt failed (`error` says why). With `version > 0` the last good version
    /// stays on the card.
    pub const FAILED: &str = "failed";
}

/// Identity, state and versions of an artifact, next to the page its item already carries.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ArtifactCard {
    /// `art_...`: stable for the life of the artifact, whatever happens to its card.
    pub id: String,
    /// `page`, `report`, `chart`, `table`, `diagram`, `dashboard`, `form` or `app`.
    pub kind: String,
    /// See [`artifact_state`].
    pub state: String,
    /// The version the item's `html` shows; 0 while there is none.
    #[serde(default)]
    pub version: u32,
    /// How many versions can still be read.
    #[serde(default)]
    pub version_count: u32,
    /// Why the last attempt failed, in one plain sentence.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// `fondation` (the app's own look) or `own` (the page keeps its own identity).
    #[serde(default = "design_fondation")]
    pub design: String,
}

fn design_fondation() -> String {
    "fondation".into()
}

/// One image, video or audio file of a `media` item. The bytes are in the asset store; every
/// field needed to reserve the space is here.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MediaFile {
    /// `image`, `video` or `audio`.
    pub media_type: String,
    pub hash_blake3: String,
    pub filename: String,
    pub mime: String,
    pub size_bytes: u64,
    /// Displayed size in pixels (rotation applied), for an image or a video.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub caption: Option<String>,
    /// What the file shows, for VoiceOver.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub alt: Option<String>,
    /// Still picture of a video.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub poster: Option<AssetRef>,
    /// Loudness of an audio file from start to end, 0 to 100, evenly spaced.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub waveform: Vec<u8>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::TurnItemKind;

    /// `html_visual` as every app released before artifacts reads it.
    #[derive(Debug, Deserialize, PartialEq)]
    #[serde(tag = "type", rename_all = "snake_case")]
    enum OldKind {
        HtmlVisual {
            title: String,
            html: String,
            height_px: u32,
        },
        #[serde(other)]
        Unknown,
    }

    fn card() -> ArtifactCard {
        ArtifactCard {
            id: "art_1".into(),
            kind: "chart".into(),
            state: artifact_state::READY.into(),
            version: 3,
            version_count: 3,
            error: None,
            design: "fondation".into(),
        }
    }

    #[test]
    fn an_older_app_reads_an_artifact_as_the_visual_it_knows() {
        let new = TurnItemKind::HtmlVisual {
            title: "Focus".into(),
            html: "<p>3 h</p>".into(),
            height_px: 240,
            artifact: Some(card()),
        };
        let want = OldKind::HtmlVisual {
            title: "Focus".into(),
            html: "<p>3 h</p>".into(),
            height_px: 240,
        };
        let json = serde_json::to_vec(&new).unwrap();
        assert_eq!(serde_json::from_slice::<OldKind>(&json).unwrap(), want);
        let rmp = rmp_serde::to_vec_named(&new).unwrap();
        assert_eq!(rmp_serde::from_slice::<OldKind>(&rmp).unwrap(), want);
    }

    #[test]
    fn a_visual_stored_before_artifacts_reads_and_writes_the_same() {
        let old = serde_json::json!({
            "type": "html_visual", "title": "T", "html": "<p>x</p>", "height_px": 80
        });
        let kind: TurnItemKind = serde_json::from_value(old.clone()).unwrap();
        assert!(matches!(
            &kind,
            TurnItemKind::HtmlVisual { artifact: None, .. }
        ));
        assert_eq!(serde_json::to_value(&kind).unwrap(), old);
    }

    #[test]
    fn a_media_item_carries_its_box_and_is_unknown_to_an_older_app() {
        let v = serde_json::json!({
            "type": "media",
            "media": [{
                "media_type": "video", "hash_blake3": "ab", "filename": "a.mp4",
                "mime": "video/mp4", "size_bytes": 10, "width": 1080, "height": 1920,
                "duration_ms": 4200
            }]
        });
        let kind: TurnItemKind = serde_json::from_value(v.clone()).unwrap();
        assert_eq!(serde_json::to_value(&kind).unwrap(), v);
        assert_eq!(
            serde_json::from_value::<OldKind>(v).unwrap(),
            OldKind::Unknown
        );
    }
}
