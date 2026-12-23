//! Routes du composer : déclencheurs `@` (fichiers et dossiers du projet),
//! `$` (skills) et `/` (commandes du provider et des skills).
//!
//! - `GET /api/projects/{project_id}/paths?q=&limit=` : chemins suivis ou non ignorés,
//!   dossiers inclus, triés par pertinence floue.
//! - `GET /api/composer/catalog?project_id=` : skills (`~/.claude/skills`, `<projet>/.claude/skills`)
//!   et commandes (`~/.claude/commands`, `<projet>/.claude/commands`).

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;

type ApiError = (StatusCode, String);

#[derive(Clone)]
pub struct ComposerState {
    pub rt: Arc<FondationRuntime>,
    /// Dossier personnel où chercher `~/.claude/skills` et `~/.claude/commands` (surchargé en test).
    pub home: PathBuf,
}

pub fn composer_router(rt: Arc<FondationRuntime>) -> Router {
    let home = fondation_platform::paths::home_dir_or("/");
    composer_router_with_home(rt, home)
}

pub fn composer_router_with_home(rt: Arc<FondationRuntime>, home: PathBuf) -> Router {
    Router::new()
        .route("/api/projects/{project_id}/paths", get(api_paths))
        .route("/api/composer/catalog", get(api_catalog))
        .with_state(ComposerState { rt, home })
}

// ── @ : fichiers et dossiers ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectPathEntry {
    pub path: String,
    /// `file` ou `directory`.
    pub kind: String,
}

#[derive(Deserialize)]
pub struct PathsQuery {
    #[serde(default)]
    q: String,
    limit: Option<usize>,
}

async fn api_paths(
    State(s): State<ComposerState>,
    AxumPath(project_id): AxumPath<String>,
    Query(q): Query<PathsQuery>,
) -> Result<Json<Vec<ProjectPathEntry>>, ApiError> {
    let root =
        s.rt.resolve_project_root(&project_id)
            .ok_or_else(|| (StatusCode::NOT_FOUND, "project not found".to_string()))?;
    let limit = q.limit.unwrap_or(50).clamp(1, 500);
    let query = q.q;
    let out = tokio::task::spawn_blocking(move || {
        let all = list_project_paths(&root);
        filter_paths(all, &query, limit)
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(out))
}

/// Fichiers du projet (git si possible, sinon parcours borné) plus les dossiers qui les contiennent.
pub fn list_project_paths(root: &Path) -> Vec<ProjectPathEntry> {
    let files = git_files(root).unwrap_or_else(|| walk_files(root, 20_000));
    let mut dirs = BTreeSet::new();
    for f in &files {
        let mut cur = Path::new(f).parent();
        while let Some(p) = cur {
            if p.as_os_str().is_empty() {
                break;
            }
            if !dirs.insert(p.to_string_lossy().to_string()) {
                break;
            }
            cur = p.parent();
        }
    }
    let mut out: Vec<ProjectPathEntry> = dirs
        .into_iter()
        .map(|path| ProjectPathEntry {
            path,
            kind: "directory".into(),
        })
        .collect();
    out.extend(files.into_iter().map(|path| ProjectPathEntry {
        path,
        kind: "file".into(),
    }));
    out
}

fn git_files(root: &Path) -> Option<Vec<String>> {
    let o = fondation_git::git_command(root)
        .args([
            "ls-files",
            "--cached",
            "--others",
            "--exclude-standard",
            "-z",
        ])
        .output()
        .ok()?;
    if !o.status.success() {
        return None;
    }
    let mut v: Vec<String> = o
        .stdout
        .split(|b| *b == 0)
        .filter(|s| !s.is_empty())
        .map(|s| String::from_utf8_lossy(s).to_string())
        .collect();
    v.sort();
    v.dedup();
    Some(v)
}

fn walk_files(root: &Path, cap: usize) -> Vec<String> {
    const SKIP: &[&str] = &[".git", "node_modules", "target", ".build", "DerivedData"];
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&dir) else {
            continue;
        };
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().to_string();
            let p = e.path();
            let Ok(ft) = e.file_type() else { continue };
            if ft.is_dir() {
                if !SKIP.contains(&name.as_str()) {
                    stack.push(p);
                }
            } else if let Ok(rel) = p.strip_prefix(root) {
                // `/` on every system, as git lists them and as the apps match them.
                let rel = rel.to_string_lossy().to_string();
                #[cfg(windows)]
                let rel = rel.replace('\\', "/");
                out.push(rel);
                if out.len() >= cap {
                    out.sort();
                    return out;
                }
            }
        }
    }
    out.sort();
    out
}

/// Score flou : nom exact > préfixe du nom > sous-chaîne du nom > sous-chaîne du chemin > sous-séquence.
pub fn fuzzy_score(path: &str, query: &str) -> Option<i64> {
    let q = query.trim().to_lowercase();
    if q.is_empty() {
        return Some(0);
    }
    let p = path.to_lowercase();
    let name = p.rsplit('/').next().unwrap_or(&p);
    let depth = p.matches('/').count() as i64;
    let base = if name == q {
        1000
    } else if name.starts_with(&q) {
        800
    } else if name.contains(&q) {
        600
    } else if p.contains(&q) {
        400
    } else {
        let mut it = p.chars();
        if q.chars().all(|c| it.any(|x| x == c)) {
            200
        } else {
            return None;
        }
    };
    Some(base - depth * 5 - (p.len() as i64).min(200) / 10)
}

pub fn filter_paths(
    all: Vec<ProjectPathEntry>,
    query: &str,
    limit: usize,
) -> Vec<ProjectPathEntry> {
    let mut scored: Vec<(i64, ProjectPathEntry)> = all
        .into_iter()
        .filter_map(|e| fuzzy_score(&e.path, query).map(|s| (s, e)))
        .collect();
    // À score égal, fichiers avant dossiers, puis ordre des chemins.
    scored.sort_by(|a, b| {
        b.0.cmp(&a.0)
            .then_with(|| (a.1.kind == "directory").cmp(&(b.1.kind == "directory")))
            .then_with(|| a.1.path.cmp(&b.1.path))
    });
    scored.into_iter().take(limit).map(|(_, e)| e).collect()
}

// ── $ et / : skills et commandes ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CatalogEntry {
    pub name: String,
    pub description: String,
    /// `personal` (dossier personnel) ou `project`.
    pub scope: String,
    /// Chemin absolu du SKILL.md ou du fichier de commande ("View instructions").
    pub path: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComposerCatalog {
    pub skills: Vec<CatalogEntry>,
    pub commands: Vec<CatalogEntry>,
}

#[derive(Deserialize)]
pub struct CatalogQuery {
    project_id: Option<String>,
}

async fn api_catalog(
    State(s): State<ComposerState>,
    Query(q): Query<CatalogQuery>,
) -> Result<Json<ComposerCatalog>, ApiError> {
    let root = q
        .project_id
        .as_deref()
        .and_then(|id| s.rt.resolve_project_root(id));
    let home = s.home.clone();
    let cat = tokio::task::spawn_blocking(move || scan_catalog(&home, root.as_deref()))
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(cat))
}

pub fn scan_catalog(home: &Path, project_root: Option<&Path>) -> ComposerCatalog {
    let mut cat = ComposerCatalog::default();
    let mut known = vec![home.to_path_buf()];
    known.extend(project_root.map(Path::to_path_buf));
    let mut roots = vec![(home.join(".claude"), "personal")];
    if let Some(r) = project_root {
        roots.push((r.join(".claude"), "project"));
    }
    for (base, scope) in roots {
        cat.skills
            .extend(scan_skills(&base.join("skills"), scope, &known));
        cat.commands
            .extend(scan_commands(&base.join("commands"), scope, &known));
    }
    // Plugins activés : listés comme skills personnels nommés `plugin:skill`.
    for (plugin, dir) in enabled_plugin_dirs(home) {
        let prefix = |mut e: CatalogEntry| {
            e.name = format!("{plugin}:{}", e.name);
            e
        };
        cat.skills.extend(
            scan_skills(&dir.join("skills"), "personal", &known)
                .into_iter()
                .map(prefix),
        );
        cat.commands.extend(
            scan_commands(&dir.join("commands"), "personal", &known)
                .into_iter()
                .map(prefix),
        );
    }
    cat.skills
        .sort_by(|a, b| a.name.cmp(&b.name).then(a.scope.cmp(&b.scope)));
    cat.commands
        .sort_by(|a, b| a.name.cmp(&b.name).then(a.scope.cmp(&b.scope)));
    cat
}

/// Dossiers d'installation des plugins activés (`~/.claude/settings.json` > `enabledPlugins`,
/// chemins lus dans `~/.claude/plugins/installed_plugins.json`). Renvoie `(nom du plugin, dossier)`.
fn enabled_plugin_dirs(home: &Path) -> Vec<(String, PathBuf)> {
    let read = |p: PathBuf| -> Option<serde_json::Value> {
        serde_json::from_str(&std::fs::read_to_string(p).ok()?).ok()
    };
    let Some(settings) = read(home.join(".claude/settings.json")) else {
        return vec![];
    };
    let Some(installed) = read(home.join(".claude/plugins/installed_plugins.json")) else {
        return vec![];
    };
    let Some(enabled) = settings.get("enabledPlugins").and_then(|v| v.as_object()) else {
        return vec![];
    };
    let mut out = Vec::new();
    for (key, on) in enabled {
        if on.as_bool() != Some(true) {
            continue;
        }
        let Some(path) = installed
            .get("plugins")
            .and_then(|p| p.get(key))
            .and_then(|v| v.as_array())
            .and_then(|a| a.first())
            .and_then(|e| e.get("installPath"))
            .and_then(|v| v.as_str())
        else {
            continue;
        };
        let name = key.split('@').next().unwrap_or(key).to_string();
        out.push((name, PathBuf::from(path)));
    }
    out.sort();
    out
}

/// Sous Windows, faux si un lien mène `p` hors des lecteurs (partage réseau) : il n'est pas ouvert.
fn reachable(p: &Path, known: &[PathBuf]) -> bool {
    fondation_platform::drive_path::check(p, known).is_ok()
}

/// Un skill = dossier contenant `SKILL.md` (nom et description lus dans le frontmatter).
fn scan_skills(dir: &Path, scope: &str, known: &[PathBuf]) -> Vec<CatalogEntry> {
    if !reachable(dir, known) {
        return vec![];
    }
    let Ok(rd) = std::fs::read_dir(dir) else {
        return vec![];
    };
    let mut out = Vec::new();
    for e in rd.flatten() {
        let md = e.path().join("SKILL.md");
        if !reachable(&md, known) {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(&md) else {
            continue;
        };
        let fm = frontmatter(&text);
        let dir_name = e.file_name().to_string_lossy().to_string();
        out.push(CatalogEntry {
            name: fm.name.unwrap_or(dir_name),
            description: fm.description.unwrap_or_default(),
            scope: scope.into(),
            path: md.to_string_lossy().to_string(),
        });
    }
    out
}

/// Une commande = fichier `.md` ; les sous-dossiers donnent un nom `dossier:fichier`.
fn scan_commands(dir: &Path, scope: &str, known: &[PathBuf]) -> Vec<CatalogEntry> {
    let mut out = Vec::new();
    if !reachable(dir, known) {
        return out;
    }
    let mut stack = vec![(dir.to_path_buf(), String::new())];
    while let Some((d, prefix)) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&d) else {
            continue;
        };
        for e in rd.flatten() {
            let p = e.path();
            let name = e.file_name().to_string_lossy().to_string();
            if !reachable(&p, known) {
                continue;
            }
            if p.is_dir() {
                if prefix.matches(':').count() < 3 {
                    stack.push((p, format!("{prefix}{name}:")));
                }
                continue;
            }
            let Some(stem) = name.strip_suffix(".md") else {
                continue;
            };
            let text = std::fs::read_to_string(&p).unwrap_or_default();
            let fm = frontmatter(&text);
            let description = fm.description.unwrap_or_else(|| first_line(&fm.body));
            out.push(CatalogEntry {
                name: format!("{prefix}{stem}"),
                description,
                scope: scope.into(),
                path: p.to_string_lossy().to_string(),
            });
        }
    }
    out
}

struct Frontmatter {
    name: Option<String>,
    description: Option<String>,
    body: String,
}

fn frontmatter(text: &str) -> Frontmatter {
    let mut fm = Frontmatter {
        name: None,
        description: None,
        body: text.to_string(),
    };
    let Some(rest) = text.strip_prefix("---") else {
        return fm;
    };
    let Some(end) = rest.find("\n---") else {
        return fm;
    };
    for line in rest[..end].lines() {
        let Some((k, v)) = line.split_once(':') else {
            continue;
        };
        let v = v.trim().trim_matches('"').trim_matches('\'').to_string();
        match k.trim() {
            "name" if !v.is_empty() => fm.name = Some(v),
            "description" if !v.is_empty() => fm.description = Some(v),
            _ => {}
        }
    }
    fm.body = rest[end + 4..].to_string();
    fm
}

fn first_line(body: &str) -> String {
    body.lines()
        .map(|l| l.trim().trim_start_matches('#').trim())
        .find(|l| !l.is_empty())
        .unwrap_or_default()
        .chars()
        .take(160)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{Body, to_bytes};
    use axum::http::Request;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use serde_json::{Value, json};
    use tower::ServiceExt;

    fn write(p: &Path, text: &str) {
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, text).unwrap();
    }

    #[test]
    fn fuzzy_ranks_name_matches_first() {
        let all = vec![
            ProjectPathEntry {
                path: "src/deep/readme_notes.txt".into(),
                kind: "file".into(),
            },
            ProjectPathEntry {
                path: "README.md".into(),
                kind: "file".into(),
            },
            ProjectPathEntry {
                path: "src".into(),
                kind: "directory".into(),
            },
        ];
        let r = filter_paths(all.clone(), "readme", 10);
        assert_eq!(r[0].path, "README.md");
        assert_eq!(r.len(), 2);
        assert!(filter_paths(all.clone(), "zzz", 10).is_empty());
        let empty: Vec<_> = filter_paths(all.clone(), "", 10)
            .into_iter()
            .map(|e| e.path)
            .collect();
        assert_eq!(empty, vec!["README.md", "src/deep/readme_notes.txt", "src"]);
        assert_eq!(filter_paths(all, "", 2).len(), 2);
        assert!(fuzzy_score("src/lib.rs", "slr").is_some());
    }

    #[test]
    fn lists_files_and_parent_dirs_without_git() {
        let d = tempfile::tempdir().unwrap();
        write(&d.path().join("a/b/c.txt"), "x");
        write(&d.path().join("top.md"), "x");
        write(&d.path().join("node_modules/x/y.js"), "x");
        let all = list_project_paths(d.path());
        let paths: Vec<_> = all
            .iter()
            .map(|e| (e.path.as_str(), e.kind.as_str()))
            .collect();
        assert!(paths.contains(&("a", "directory")));
        assert!(paths.contains(&("a/b", "directory")));
        assert!(paths.contains(&("a/b/c.txt", "file")));
        assert!(paths.contains(&("top.md", "file")));
        assert!(!paths.iter().any(|(p, _)| p.starts_with("node_modules")));
    }

    #[test]
    fn catalog_reads_skills_and_commands() {
        let home = tempfile::tempdir().unwrap();
        let proj = tempfile::tempdir().unwrap();
        write(
            &home.path().join(".claude/skills/graphify/SKILL.md"),
            "---\nname: graphify\ndescription: \"Build a graph\"\n---\nbody",
        );
        write(
            &home.path().join(".claude/skills/nofm/SKILL.md"),
            "# Title\n",
        );
        write(&home.path().join(".claude/skills/empty/readme.txt"), "x");
        write(
            &proj.path().join(".claude/commands/review.md"),
            "# Review the diff\nsteps",
        );
        write(
            &proj.path().join(".claude/commands/git/ship.md"),
            "---\ndescription: Ship it\n---\n",
        );
        let cat = scan_catalog(home.path(), Some(proj.path()));
        let skills: Vec<_> = cat
            .skills
            .iter()
            .map(|s| (s.name.as_str(), s.scope.as_str()))
            .collect();
        assert_eq!(skills, vec![("graphify", "personal"), ("nofm", "personal")]);
        assert_eq!(cat.skills[0].description, "Build a graph");
        let cmds: Vec<_> = cat
            .commands
            .iter()
            .map(|c| (c.name.as_str(), c.description.as_str(), c.scope.as_str()))
            .collect();
        assert_eq!(
            cmds,
            vec![
                ("git:ship", "Ship it", "project"),
                ("review", "Review the diff", "project")
            ]
        );
    }

    #[test]
    fn catalog_includes_enabled_plugin_skills() {
        let home = tempfile::tempdir().unwrap();
        let on = home.path().join("plugins/cache/m/design/1.0");
        let off = home.path().join("plugins/cache/m/other/1.0");
        write(
            &on.join("skills/ux-copy/SKILL.md"),
            "---\nname: ux-copy\ndescription: Write UX copy\n---\n",
        );
        write(&on.join("commands/critique.md"), "# Critique a design\n");
        write(
            &off.join("skills/hidden/SKILL.md"),
            "---\nname: hidden\n---\n",
        );
        write(
            &home.path().join(".claude/settings.json"),
            r#"{"enabledPlugins":{"design@m":true,"other@m":false}}"#,
        );
        let installed = json!({"version": 2, "plugins": {
            "design@m": [{"scope": "user", "installPath": on.to_string_lossy()}],
            "other@m": [{"scope": "user", "installPath": off.to_string_lossy()}]
        }});
        write(
            &home.path().join(".claude/plugins/installed_plugins.json"),
            &installed.to_string(),
        );
        let cat = scan_catalog(home.path(), None);
        let skills: Vec<_> = cat
            .skills
            .iter()
            .map(|s| (s.name.as_str(), s.scope.as_str(), s.description.as_str()))
            .collect();
        assert_eq!(
            skills,
            vec![("design:ux-copy", "personal", "Write UX copy")]
        );
        assert_eq!(cat.commands[0].name, "design:critique");
        assert_eq!(cat.commands[0].description, "Critique a design");
    }

    #[tokio::test]
    async fn routes_serve_paths_and_catalog() {
        let dir = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let reg = Arc::new(ProviderRegistry::default());
        let rt = FondationRuntime::new(id, store, assets, reg, 0);

        let ws = tempfile::tempdir().unwrap();
        write(&ws.path().join("src/main.rs"), "fn main() {}");
        write(
            &ws.path().join(".claude/skills/lint/SKILL.md"),
            "---\nname: lint\ndescription: Lint\n---\n",
        );

        let app =
            crate::activity::activity_router_with_home(Arc::clone(&rt), home.path().into()).merge(
                composer_router_with_home(Arc::clone(&rt), home.path().into()),
            );

        async fn call(
            app: Router,
            method: &str,
            uri: &str,
            body: Option<Value>,
        ) -> (StatusCode, Value) {
            let mut req = Request::builder().method(method).uri(uri);
            let body = match body {
                Some(b) => {
                    req = req.header("content-type", "application/json");
                    Body::from(b.to_string())
                }
                None => Body::empty(),
            };
            let resp = app.oneshot(req.body(body).unwrap()).await.unwrap();
            let status = resp.status();
            let bytes = to_bytes(resp.into_body(), 4 << 20).await.unwrap();
            (
                status,
                serde_json::from_slice(&bytes).unwrap_or(Value::Null),
            )
        }

        let (st, v) = call(
            app.clone(),
            "POST",
            "/api/sources/local",
            Some(json!({ "path": ws.path().to_string_lossy() })),
        )
        .await;
        assert_eq!(st, StatusCode::OK, "{v}");
        let pid = v["project_id"].as_str().unwrap().to_string();

        let (st, v) = call(
            app.clone(),
            "GET",
            &format!("/api/projects/{pid}/paths?q=main"),
            None,
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v[0]["path"], "src/main.rs");
        assert_eq!(v[0]["kind"], "file");

        let (st, _) = call(app.clone(), "GET", "/api/projects/nope/paths", None).await;
        assert_eq!(st, StatusCode::NOT_FOUND);

        let (st, v) = call(
            app,
            "GET",
            &format!("/api/composer/catalog?project_id={pid}"),
            None,
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(v["skills"][0]["name"], "lint");
        assert_eq!(v["skills"][0]["scope"], "project");
    }
}
