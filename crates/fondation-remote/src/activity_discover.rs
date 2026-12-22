//! `GET /api/sources/discover` ("Find my projects"): the projects found in the agents'
//! history, each flagged when it is already a project of this daemon.

use std::collections::HashSet;

use axum::Json;
use axum::extract::{Query, State};
use axum::http::StatusCode;
use fondation_git::sources::{DiscoveredProject, discover_projects};
use serde::{Deserialize, Serialize};

use crate::activity::{ActivityState, LimitQuery, existing_roots, internal, normalize_root};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveredEntry {
    #[serde(flatten)]
    pub project: DiscoveredProject,
    pub already_added: bool,
}

pub(crate) async fn api_discover(
    State(s): State<ActivityState>,
    Query(q): Query<LimitQuery>,
) -> Result<Json<Vec<DiscoveredEntry>>, (StatusCode, String)> {
    let limit = q.limit.unwrap_or(50).clamp(1, 500);
    let (home, scratch) = (s.home.clone(), s.scratch.clone());
    let found = tokio::task::spawn_blocking(move || discover_projects(&home, limit, &scratch))
        .await
        .map_err(internal)?;
    let roots: HashSet<String> = existing_roots(&s.rt)?
        .into_iter()
        .map(|(_, r)| normalize_root(&r))
        .collect();
    Ok(Json(
        found
            .into_iter()
            .map(|p| DiscoveredEntry {
                already_added: roots.contains(&normalize_root(&p.path)),
                project: p,
            })
            .collect(),
    ))
}
