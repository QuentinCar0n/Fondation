//! What each HTTP route needs from a client token (security gap A4).
//!
//! Only requests admitted with a client token (`RequestAuth::Client`) are checked here; loopback
//! requests without a bearer, the API token and the Fondation Connect tunnel keep full access.
//!
//! - Reading (GET, HEAD, OPTIONS) is open to every client, apart from a few families: pairing
//!   management (never with a client token), terminals (`terminal:read`), host files
//!   (`filesystem:read`) and the admin surfaces (bots, secrets, device vault, MCP, remote desktop,
//!   Health data, memories), which need full access.
//! - A state-changing request needs the scope of its route family. An unknown state-changing
//!   route needs full access: a new route is closed to scoped clients until it is mapped here.
//! - `POST /api/dispatch` is checked per command (`connection_scopes::refusal`), and the
//!   WebSocket frames per frame (`connection_scopes::gate_frame`).

use axum::http::{Method, StatusCode};
use axum::response::{IntoResponse, Response};
use fondation_protocol::AuthScope;
use serde_json::json;

use super::client_tokens::ClientGrant;

/// What a route needs from a client token.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Need {
    /// Any client.
    Nothing,
    Scope(AuthScope),
    /// Every scope (a link created with "all").
    Full,
    /// Never with a client token: only this machine (loopback, API token) or the tunnel.
    Never,
}

/// The exchange route: open to every peer, the ticket in its body is the credential.
pub const EXCHANGE_PATH: &str = "/api/pair/exchange";

/// Routes a client token never reaches, whatever its scopes: minting pairing links, listing and
/// revoking clients, answering device requests.
fn is_pairing_management(path: &str) -> bool {
    path == "/api/pair" || (path.starts_with("/api/pair/") && path != EXCHANGE_PATH)
}

fn under(path: &str, prefix: &str) -> bool {
    path == prefix
        || path
            .strip_prefix(prefix)
            .is_some_and(|rest| rest.starts_with('/'))
}

/// Admin surfaces: full access for every method.
const FULL_ACCESS: &[&str] = &[
    "/api/bots",
    "/api/kv",
    "/api/secret-providers",
    "/api/device-connectors",
    "/mcp",
    "/api/desktop",
    "/api/health-data",
    "/api/github-app",
    "/api/cloud",
    "/api/presence",
    "/api/memory",
    "/api/memories",
    "/api/observability",
    "/api/mcp-oauth",
    "/api/mcp-servers",
    "/api/policy",
    "/api/labs",
    "/api/diagnostics/processes",
    "/api/import",
];

/// Segments after `/api/projects/{id}/`, or `None`.
fn project_tail(path: &str) -> Option<&str> {
    let rest = path.strip_prefix("/api/projects/")?;
    rest.split_once('/').map(|(_, tail)| tail)
}

/// Segments after `/api/threads/{id}/`, or `None`.
fn thread_tail(path: &str) -> Option<&str> {
    let rest = path.strip_prefix("/api/threads/")?;
    rest.split_once('/').map(|(_, tail)| tail)
}

fn reads_host_files(path: &str) -> bool {
    if let Some(tail) = project_tail(path) {
        let first = tail.split('/').next().unwrap_or("");
        return matches!(first, "files" | "file" | "paths" | "search");
    }
    // `/api/sources/local` lists folders of the Mac.
    under(path, "/api/sources")
        || (path.starts_with("/api/shell/projects/") && path.ends_with("/content-search"))
}

/// What `method path` needs from a client token.
pub fn need(method: &Method, path: &str) -> Need {
    if path == EXCHANGE_PATH {
        return Need::Nothing;
    }
    if is_pairing_management(path) {
        return Need::Never;
    }
    if FULL_ACCESS.iter().any(|p| under(path, p)) {
        return Need::Full;
    }
    let write = !matches!(*method, Method::GET | Method::HEAD | Method::OPTIONS);
    if under(path, "/api/terminals") || under(path, "/api/command-output") {
        return Need::Scope(if write {
            AuthScope::TerminalOperate
        } else {
            AuthScope::TerminalRead
        });
    }
    if !write && reads_host_files(path) {
        return Need::Scope(AuthScope::FilesystemRead);
    }
    if !write {
        return Need::Nothing;
    }
    // Rename and recolor an account from the iPhone; create, delete and sign in need full access.
    if *method == Method::PATCH
        && path
            .strip_prefix("/api/accounts/")
            .is_some_and(|id| !id.is_empty() && !id.contains('/'))
    {
        return Need::Scope(AuthScope::SettingsWrite);
    }
    write_need(path)
}

fn write_need(path: &str) -> Need {
    use AuthScope::*;
    // Checked per command by the route itself.
    if path == "/api/dispatch" {
        return Need::Nothing;
    }
    // A device reports where it looks and registers for pushes, whatever it may change.
    if under(path, "/api/notifications/presence") || path == "/v1/hosts/me/push" {
        return Need::Scope(OrchestrationRead);
    }
    if let Some(tail) = thread_tail(path) {
        if tail.starts_with("requests/") && tail.ends_with("/secret") {
            return Need::Full;
        }
        if tail.starts_with("conflicts") || tail.starts_with("merge-back") {
            return Need::Scope(SourceControlWrite);
        }
        return Need::Scope(OrchestrationOperate);
    }
    if under(path, "/api/threads") {
        // `/api/threads/archive`, `/api/threads/goals/active`.
        return Need::Scope(OrchestrationOperate);
    }
    if let Some(tail) = project_tail(path) {
        let first = tail.split('/').next().unwrap_or("");
        return match first {
            "git" | "prs" => Need::Scope(SourceControlWrite),
            "ignored-files" | "files" | "file" => Need::Scope(FilesystemWrite),
            "clone" => Need::Scope(OrchestrationOperate),
            _ => Need::Full,
        };
    }
    if under(path, "/api/activity") || under(path, "/api/mobile") {
        return Need::Scope(SourceControlWrite);
    }
    for p in [
        "/api/shell",
        "/api/assets",
        "/api/media",
        "/api/voice/transcribe",
        "/api/triage",
        "/api/thread-links",
        "/api/schedules",
    ] {
        if under(path, p) {
            return Need::Scope(OrchestrationOperate);
        }
    }
    for p in [
        "/api/preview",
        "/api/preview-stream",
        "/api/preview-host",
        "/api/devices",
    ] {
        if under(path, p) {
            return Need::Scope(PreviewOperate);
        }
    }
    Need::Full
}

/// The 403 for a client whose grant does not cover `method path`, or `None` to let it through.
pub fn refusal(method: &Method, path: &str, grant: &ClientGrant) -> Option<Response> {
    let (scope, message) = match need(method, path) {
        Need::Nothing => return None,
        Need::Scope(s) if grant.has(s) => return None,
        Need::Full if grant.is_full() => return None,
        Need::Scope(s) => (
            s.as_str(),
            format!(
                "This connection cannot do this: it needs the {} permission.",
                s.as_str()
            ),
        ),
        Need::Full => (
            "all",
            "This connection cannot do this: it needs full access.".to_string(),
        ),
        Need::Never => (
            "this-machine",
            "Pairing is managed on the Mac itself, not from a paired device.".to_string(),
        ),
    };
    tracing::warn!(
        client_id = %grant.id,
        method = %method,
        path,
        needed = scope,
        "client_request_refused"
    );
    Some(
        (
            StatusCode::FORBIDDEN,
            axum::Json(json!({ "error": message, "code": "scope_required", "scope": scope })),
        )
            .into_response(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn grant(scopes: &[AuthScope]) -> ClientGrant {
        ClientGrant {
            id: "cli_t".into(),
            label: "t".into(),
            scopes: scopes.to_vec(),
            revoked: Default::default(),
        }
    }

    #[test]
    fn account_routes() {
        assert_eq!(
            need(&Method::PATCH, "/api/accounts/acc_1"),
            Need::Scope(AuthScope::SettingsWrite)
        );
        assert_eq!(need(&Method::POST, "/api/accounts"), Need::Full);
        assert_eq!(need(&Method::DELETE, "/api/accounts/acc_1"), Need::Full);
        assert_eq!(need(&Method::POST, "/api/accounts/acc_1/login"), Need::Full);
        assert_eq!(need(&Method::GET, "/api/accounts"), Need::Nothing);
        assert_eq!(
            need(&Method::POST, "/api/threads/thr_1/continue-with"),
            Need::Scope(AuthScope::OrchestrationOperate)
        );
    }

    #[test]
    fn route_families_map_to_scopes() {
        use AuthScope::*;
        let p = Method::POST;
        let g = Method::GET;
        assert_eq!(need(&p, "/api/pair/exchange"), Need::Nothing);
        for path in [
            "/api/pair",
            "/api/pair/scoped",
            "/api/pair/clients",
            "/api/pair/clients/cli_1",
            "/api/pair/requests/x/approve",
        ] {
            assert_eq!(need(&g, path), Need::Never, "{path}");
            assert_eq!(need(&Method::DELETE, path), Need::Never, "{path}");
        }
        assert_eq!(need(&g, "/api/shell"), Need::Nothing);
        assert_eq!(need(&g, "/api/threads/thr_1"), Need::Nothing);
        assert_eq!(need(&g, "/ws-json"), Need::Nothing);
        assert_eq!(need(&g, "/api/connection/scopes"), Need::Nothing);
        assert_eq!(need(&p, "/api/dispatch"), Need::Nothing);
        assert_eq!(
            need(&p, "/api/threads/thr_1/retry-turn"),
            Need::Scope(OrchestrationOperate)
        );
        assert_eq!(
            need(&p, "/api/threads/archive"),
            Need::Scope(OrchestrationOperate)
        );
        assert_eq!(
            need(&p, "/api/threads/thr_1/merge-back"),
            Need::Scope(SourceControlWrite)
        );
        assert_eq!(need(&p, "/api/threads/thr_1/requests/r/secret"), Need::Full);
        assert_eq!(need(&g, "/api/terminals"), Need::Scope(TerminalRead));
        assert_eq!(
            need(&p, "/api/terminals/t1/write"),
            Need::Scope(TerminalOperate)
        );
        assert_eq!(
            need(&p, "/api/projects/p/git/push"),
            Need::Scope(SourceControlWrite)
        );
        assert_eq!(
            need(&p, "/api/activity/projects/p/prs/1/action"),
            Need::Scope(SourceControlWrite)
        );
        assert_eq!(
            need(&g, "/api/projects/p/files/first"),
            Need::Scope(FilesystemRead)
        );
        assert_eq!(
            need(&g, "/api/shell/projects/p/content-search"),
            Need::Scope(FilesystemRead)
        );
        assert_eq!(
            need(&p, "/api/projects/p/ignored-files/write"),
            Need::Scope(FilesystemWrite)
        );
        assert_eq!(
            need(&g, "/api/projects/p/file/raw"),
            Need::Scope(FilesystemRead)
        );
        assert_eq!(
            need(&Method::PUT, "/api/projects/p/file"),
            Need::Scope(FilesystemWrite)
        );
        assert_eq!(need(&p, "/api/settings"), Need::Full);
        assert_eq!(need(&Method::PUT, "/api/settings"), Need::Full);
        assert_eq!(need(&g, "/api/settings"), Need::Nothing);
        assert_eq!(need(&g, "/api/bots"), Need::Full);
        assert_eq!(need(&p, "/api/bots/b/pause"), Need::Full);
        assert_eq!(need(&g, "/api/secret-providers"), Need::Full);
        // The person's memories: every read, not only the export.
        for path in [
            "/api/memories",
            "/api/memories/export",
            "/api/memories/search",
            "/api/memories/config",
            "/api/memories/mem_1/history",
        ] {
            assert_eq!(need(&g, path), Need::Full, "{path}");
        }
        assert_eq!(need(&p, "/mcp"), Need::Full);
        assert_eq!(need(&p, "/api/preview"), Need::Scope(PreviewOperate));
        assert_eq!(
            need(&p, "/v1/hosts/me/push"),
            Need::Scope(OrchestrationRead)
        );
        // Unknown state-changing routes are closed by default.
        assert_eq!(need(&p, "/api/something-new"), Need::Full);
        assert_eq!(need(&Method::DELETE, "/api/providers/configs"), Need::Full);
        // Prefixes match whole segments only.
        assert_eq!(need(&g, "/api/botsy"), Need::Nothing);
    }

    #[test]
    fn grants_are_checked_against_the_need() {
        // `settings_extras::scopes_for("read-only")` in fondation-remote.
        let read_only = grant(&[
            AuthScope::OrchestrationRead,
            AuthScope::DiagnosticsRead,
            AuthScope::AccessRead,
            AuthScope::FilesystemRead,
            AuthScope::TerminalRead,
        ]);
        let all = grant(AuthScope::ALL);
        let p = Method::POST;
        assert!(refusal(&Method::GET, "/api/shell", &read_only).is_none());
        assert!(refusal(&Method::GET, "/api/terminals", &read_only).is_none());
        assert!(refusal(&p, "/api/terminals", &read_only).is_some());
        assert!(refusal(&p, "/api/threads/t/retry-turn", &read_only).is_some());
        assert!(refusal(&p, "/api/settings", &read_only).is_some());
        assert!(refusal(&p, "/api/threads/t/retry-turn", &all).is_none());
        assert!(refusal(&p, "/api/settings", &all).is_none());
        // Pairing management stays on the Mac, even for a client with every scope.
        assert!(refusal(&Method::GET, "/api/pair/clients", &all).is_some());
        assert!(refusal(&Method::GET, "/api/pair/scoped", &all).is_some());
        assert!(refusal(&p, "/api/pair/exchange", &read_only).is_none());
    }
}
