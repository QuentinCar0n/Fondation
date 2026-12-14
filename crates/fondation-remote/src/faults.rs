//! Fault injection for tests only.
//!
//! `FONDATION_FAULTS` lists routes that must fail, so client error states can be reached and
//! captured without breaking a real dependency:
//!
//! ```text
//! FONDATION_FAULTS="POST /api/projects/*:500,/api/speech/models:503"
//! ```
//!
//! Each entry is `[METHOD ]<path pattern>:<status>` or `[METHOD ]<path pattern>:delay<ms>`. A status
//! answers at once without running the handler; a delay holds the request, then runs it normally
//! (slow saves, "Checking" states). The pattern matches by path segments, as a prefix: `*` matches
//! any one segment. Without a method, every method matches.
//!
//! The layer exists only in debug builds or with the `test-faults` feature. A release build
//! without that feature ignores the variable completely. It is off by default in every build.

use axum::extract::Request;
use axum::http::{Method, StatusCode};
use axum::middleware::Next;
use axum::response::Response;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Fault {
    Status(StatusCode),
    DelayMs(u64),
}

#[derive(Debug, Clone, PartialEq)]
pub struct FaultRule {
    pub method: Option<Method>,
    pub segments: Vec<String>,
    pub fault: Fault,
}

/// Parses a `FONDATION_FAULTS` value. Malformed entries are skipped.
pub fn parse_faults(raw: &str) -> Vec<FaultRule> {
    raw.split(',')
        .filter_map(|entry| {
            let entry = entry.trim();
            let (route, code) = entry.rsplit_once(':')?;
            let code = code.trim();
            let fault = match code.strip_prefix("delay") {
                Some(ms) => Fault::DelayMs(ms.parse().ok()?),
                None => Fault::Status(StatusCode::from_u16(code.parse().ok()?).ok()?),
            };
            let route = route.trim();
            let (method, path) = match route.split_once(char::is_whitespace) {
                Some((m, p)) => (
                    Some(Method::from_bytes(m.trim().to_ascii_uppercase().as_bytes()).ok()?),
                    p.trim(),
                ),
                None => (None, route),
            };
            if !path.starts_with('/') {
                return None;
            }
            let segments = path
                .split('/')
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect();
            Some(FaultRule {
                method,
                segments,
                fault,
            })
        })
        .collect()
}

/// Fault of the first rule matching this request, if any.
pub fn match_fault(rules: &[FaultRule], method: &Method, path: &str) -> Option<Fault> {
    let parts: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    rules
        .iter()
        .find(|r| {
            r.method.as_ref().is_none_or(|m| m == method)
                && r.segments.len() <= parts.len()
                && r.segments
                    .iter()
                    .zip(&parts)
                    .all(|(want, got)| want == "*" || want == got)
        })
        .map(|r| r.fault)
}

#[cfg(any(debug_assertions, feature = "test-faults"))]
fn rules() -> &'static [FaultRule] {
    static RULES: std::sync::OnceLock<Vec<FaultRule>> = std::sync::OnceLock::new();
    RULES.get_or_init(|| {
        let rules = std::env::var("FONDATION_FAULTS")
            .map(|raw| parse_faults(&raw))
            .unwrap_or_default();
        if !rules.is_empty() {
            tracing::warn!(
                count = rules.len(),
                "test fault injection active (FONDATION_FAULTS)"
            );
        }
        rules
    })
}

/// Middleware: answers a matching request with the injected status, without running the handler.
pub async fn inject_faults(req: Request, next: Next) -> Response {
    #[cfg(any(debug_assertions, feature = "test-faults"))]
    match match_fault(rules(), req.method(), req.uri().path()) {
        Some(Fault::Status(status)) => {
            use axum::response::IntoResponse;
            return (status, axum::Json(serde_json::json!({ "error": format!("Injected test fault ({})", status.as_u16()) }))).into_response();
        }
        Some(Fault::DelayMs(ms)) => tokio::time::sleep(std::time::Duration::from_millis(ms)).await,
        None => {}
    }
    next.run(req).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_and_matches_rules() {
        let rules = parse_faults(
            "POST /api/projects/*:500, /api/speech/models:503, bad, /x:1000, GET nopath:500, POST /api/schedules:delay2500",
        );
        assert_eq!(rules.len(), 3);
        assert_eq!(
            match_fault(&rules, &Method::POST, "/api/projects/p1/rename"),
            Some(Fault::Status(StatusCode::INTERNAL_SERVER_ERROR))
        );
        assert_eq!(match_fault(&rules, &Method::GET, "/api/projects/p1"), None);
        assert_eq!(
            match_fault(&rules, &Method::DELETE, "/api/speech/models/base"),
            Some(Fault::Status(StatusCode::SERVICE_UNAVAILABLE))
        );
        assert_eq!(
            match_fault(&rules, &Method::POST, "/api/schedules"),
            Some(Fault::DelayMs(2500))
        );
        assert_eq!(match_fault(&rules, &Method::GET, "/api/speech"), None);
        assert_eq!(match_fault(&rules, &Method::GET, "/api/health"), None);
        assert!(parse_faults("").is_empty());
    }
}
