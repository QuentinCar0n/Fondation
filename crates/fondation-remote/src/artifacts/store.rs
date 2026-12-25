//! Versions of artifacts, outside the timeline: `<data>/artifacts/<id>/index.json` and one
//! `v<N>.html` per version, the page as the agent wrote it (`compose.rs` dresses it on read).

use std::path::{Path, PathBuf};

use fondation_auth::write_atomic;
use fondation_protocol::{ArtifactCard, artifact_state};
use serde::{Deserialize, Serialize};

/// Versions kept per artifact: the oldest go first, the current one never.
pub(crate) const MAX_VERSIONS: usize = 20;
/// Bytes kept per artifact.
pub(crate) const MAX_ARTIFACT_BYTES: u64 = 16 << 20;
/// Bytes kept for all artifacts: past it the sweep drops the oldest superseded versions.
pub(crate) const MAX_TOTAL_BYTES: u64 = 512 << 20;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct Version {
    pub version: u32,
    pub title: String,
    pub bytes: u64,
    pub height_px: u32,
    pub created_at_ms: i64,
    /// What changed, in the agent's words.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct Index {
    pub id: String,
    pub thread_id: String,
    /// The card in the thread.
    pub item_id: String,
    pub title: String,
    pub kind: String,
    pub design: String,
    /// `fondation_protocol::artifact_state`.
    pub state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// The version the card shows, 0 while there is none.
    pub current: u32,
    /// Oldest first.
    pub versions: Vec<Version>,
    pub updated_at_ms: i64,
}

impl Index {
    pub fn card(&self) -> ArtifactCard {
        ArtifactCard {
            id: self.id.clone(),
            kind: self.kind.clone(),
            state: self.state.clone(),
            version: self.current,
            version_count: self.versions.len() as u32,
            error: self.error.clone(),
            design: self.design.clone(),
        }
    }

    pub fn version(&self, n: u32) -> Option<&Version> {
        self.versions.iter().find(|v| v.version == n)
    }

    pub fn pending(&self) -> bool {
        self.state == artifact_state::CREATING || self.state == artifact_state::UPDATING
    }
}

pub(crate) fn new_id() -> String {
    format!("art_{}", uuid::Uuid::now_v7().simple())
}

/// Ids come from agents and URLs and name a folder: nothing but `art_` and hex digits.
pub(crate) fn valid_id(id: &str) -> bool {
    id.strip_prefix("art_")
        .is_some_and(|h| h.len() == 32 && h.bytes().all(|b| b.is_ascii_hexdigit()))
}

pub(crate) struct ArtifactStore {
    root: PathBuf,
}

impl ArtifactStore {
    pub fn new(data_dir: &Path) -> Self {
        Self {
            root: data_dir.join("artifacts"),
        }
    }

    fn dir(&self, id: &str) -> PathBuf {
        self.root.join(id)
    }

    fn page(&self, id: &str, version: u32) -> PathBuf {
        self.dir(id).join(format!("v{version}.html"))
    }

    pub fn load(&self, id: &str) -> Option<Index> {
        if !valid_id(id) {
            return None;
        }
        let bytes = std::fs::read(self.dir(id).join("index.json")).ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    pub fn save(&self, index: &Index) -> Result<(), String> {
        let bytes = serde_json::to_vec(index).map_err(|e| e.to_string())?;
        write_atomic(&self.dir(&index.id).join("index.json"), &bytes)
            .map_err(|e| format!("artifact_store_failed: {e}"))
    }

    pub fn html(&self, id: &str, version: u32) -> Option<String> {
        if !valid_id(id) {
            return None;
        }
        std::fs::read_to_string(self.page(id, version)).ok()
    }

    /// Writes `html` as the next version of `index`, makes it current and drops what the limits
    /// no longer keep. The caller saves the index: until then the previous version is current.
    pub fn add_version(
        &self,
        index: &mut Index,
        html: &str,
        height_px: u32,
        note: Option<String>,
        now_ms: i64,
    ) -> Result<(), String> {
        let version = index.versions.last().map_or(0, |v| v.version) + 1;
        write_atomic(&self.page(&index.id, version), html.as_bytes())
            .map_err(|e| format!("artifact_store_failed: {e}"))?;
        index.versions.push(Version {
            version,
            title: index.title.clone(),
            bytes: html.len() as u64,
            height_px,
            created_at_ms: now_ms,
            note,
        });
        index.current = version;
        while index.versions.len() > 1
            && (index.versions.len() > MAX_VERSIONS
                || index.versions.iter().map(|v| v.bytes).sum::<u64>() > MAX_ARTIFACT_BYTES)
        {
            self.drop_oldest(index);
        }
        Ok(())
    }

    fn drop_oldest(&self, index: &mut Index) {
        let old = index.versions.remove(0);
        let _ = std::fs::remove_file(self.page(&index.id, old.version));
    }

    /// A copy of an artifact under a new id, for the copy of its card a fork made.
    pub fn copy(&self, from: &Index, thread_id: &str, item_id: &str) -> Result<Index, String> {
        let mut index = Index {
            id: new_id(),
            thread_id: thread_id.into(),
            item_id: item_id.into(),
            ..from.clone()
        };
        index.versions.clear();
        for v in &from.versions {
            let Some(html) = self.html(&from.id, v.version) else {
                continue;
            };
            write_atomic(&self.page(&index.id, v.version), html.as_bytes())
                .map_err(|e| format!("artifact_store_failed: {e}"))?;
            index.versions.push(v.clone());
        }
        self.save(&index)?;
        Ok(index)
    }

    pub fn all(&self) -> Vec<Index> {
        std::fs::read_dir(&self.root)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|e| self.load(e.file_name().to_str()?))
            .collect()
    }

    pub fn delete(&self, id: &str) {
        if valid_id(id) {
            let _ = std::fs::remove_dir_all(self.dir(id));
        }
    }

    /// Brings the whole store under `cap`: superseded versions go, oldest first.
    pub fn trim_total(&self, cap: u64) {
        let mut all = self.all();
        let mut total: u64 = all.iter().flat_map(|i| &i.versions).map(|v| v.bytes).sum();
        while total > cap {
            let Some(index) = all
                .iter_mut()
                .filter(|i| i.versions.len() > 1)
                .min_by_key(|i| i.versions[0].created_at_ms)
            else {
                break;
            };
            total -= index.versions[0].bytes;
            self.drop_oldest(index);
            if self.save(index).is_err() {
                break;
            }
        }
    }
}
