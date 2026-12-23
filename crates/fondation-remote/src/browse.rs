//! Navigateur de dossiers de "Add project" (`GET /api/sources/browse`).

use std::path::{Path, PathBuf};

use axum::Json;
use axum::extract::{Query, State};
use serde::{Deserialize, Serialize};

use crate::activity::ActivityState;

/// Requête du navigateur de dossiers de "Add project".
#[derive(Deserialize)]
pub struct BrowseQuery {
    path: Option<String>,
}

#[derive(Serialize)]
pub struct BrowseEntry {
    pub name: String,
    pub path: String,
}

#[derive(Serialize)]
pub struct BrowseListing {
    pub path: String,
    pub parent: Option<String>,
    pub home: String,
    pub exists: bool,
    pub entries: Vec<BrowseEntry>,
    /// Plus de `BROWSE_MAX_ENTRIES` sous-dossiers : la liste est coupée.
    #[serde(default)]
    pub truncated: bool,
}

/// Plafond de la liste renvoyée par le navigateur de dossiers.
pub const BROWSE_MAX_ENTRIES: usize = 500;

/// Liste les sous-dossiers visibles d'un dossier de l'hôte (`~` et chemin vide = dossier personnel).
/// Sous Windows, un partage réseau ou un périphérique hors de `known` (les projets) et de `home`
/// est refusé sans être ouvert.
pub fn browse_dir(home: &Path, raw: Option<&str>, known: &[PathBuf]) -> BrowseListing {
    let raw = raw.unwrap_or("").trim();
    let path = if raw.is_empty() || raw == "~" {
        home.to_path_buf()
    } else if let Some(rest) = fondation_platform::paths::strip_home_prefix(raw) {
        home.join(rest)
    } else {
        PathBuf::from(raw)
    };
    // Chemins relatifs refusés ; `..` et liens résolus avant de lister (jamais le contenu des fichiers).
    let mut roots = known.to_vec();
    roots.push(home.to_path_buf());
    if !path.is_absolute() || fondation_platform::drive_path::check(&path, &roots).is_err() {
        let home_s = home.to_string_lossy().to_string();
        return BrowseListing {
            path: raw.to_string(),
            parent: None,
            home: home_s,
            exists: false,
            entries: Vec::new(),
            truncated: false,
        };
    }
    let path = path.canonicalize().unwrap_or(path);
    let mut entries: Vec<BrowseEntry> = std::fs::read_dir(&path)
        .map(|rd| {
            rd.filter_map(|e| e.ok())
                .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
                .filter_map(|e| {
                    let name = e.file_name().to_string_lossy().to_string();
                    if name.starts_with('.') {
                        return None;
                    }
                    Some(BrowseEntry {
                        path: e.path().to_string_lossy().to_string(),
                        name,
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    entries.sort_by_key(|e| e.name.to_lowercase());
    let truncated = entries.len() > BROWSE_MAX_ENTRIES;
    entries.truncate(BROWSE_MAX_ENTRIES);
    BrowseListing {
        truncated,
        exists: path.is_dir(),
        parent: path.parent().map(|p| p.to_string_lossy().to_string()),
        path: path.to_string_lossy().to_string(),
        home: home.to_string_lossy().to_string(),
        entries,
    }
}

pub(crate) async fn api_browse(
    State(s): State<ActivityState>,
    Query(q): Query<BrowseQuery>,
) -> Json<BrowseListing> {
    let home = s.home.clone();
    let known = s.rt.known_folders();
    let listing = tokio::task::spawn_blocking(move || browse_dir(&home, q.path.as_deref(), &known))
        .await
        .unwrap_or(BrowseListing {
            path: String::new(),
            parent: None,
            home: String::new(),
            exists: false,
            entries: Vec::new(),
            truncated: false,
        });
    Json(listing)
}

#[cfg(test)]
mod tests {
    use super::browse_dir;

    #[test]
    fn lists_visible_subfolders_sorted() {
        let dir = std::env::temp_dir().join(format!("fondation-browse-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("Zeta")).unwrap();
        std::fs::create_dir_all(dir.join("alpha")).unwrap();
        std::fs::create_dir_all(dir.join(".hidden")).unwrap();
        std::fs::write(dir.join("file.txt"), "x").unwrap();
        let l = browse_dir(&dir, Some("~"), &[]);
        let names: Vec<_> = l.entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, vec!["alpha", "Zeta"]);
        assert!(l.exists);
        let missing = browse_dir(&dir, Some("~/nope"), &[]);
        assert!(!missing.exists && missing.entries.is_empty());
        let relative = browse_dir(&dir, Some("alpha"), &[]);
        assert!(
            !relative.exists && relative.entries.is_empty(),
            "relative paths are refused"
        );
        let up = browse_dir(&dir, Some(&format!("{}/alpha/..", dir.display())), &[]);
        assert_eq!(up.entries.len(), 2, "dot-dot is resolved");
        assert!(!up.path.ends_with(".."));
        for i in 0..(super::BROWSE_MAX_ENTRIES + 3) {
            std::fs::create_dir_all(dir.join("many").join(format!("d{i:04}"))).unwrap();
        }
        let many = browse_dir(&dir, Some("~/many"), &[]);
        assert!(many.truncated && many.entries.len() == super::BROWSE_MAX_ENTRIES);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
