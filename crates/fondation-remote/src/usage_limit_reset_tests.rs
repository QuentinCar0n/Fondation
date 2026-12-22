use super::*;
use crate::usage_limits::LimitWindow;

const NOW: i64 = 1_797_800_000_000;

fn grant(over: Value) -> Value {
    let mut g = json!({ "id": "grant_a", "resets_left": 1, "usable_now": true });
    g.as_object_mut()
        .unwrap()
        .extend(over.as_object().unwrap().clone());
    g
}

fn offer(next: &str, grants: Value) -> Value {
    json!({ "eligible": true, "next_grant_id": next, "grants": grants })
}

#[test]
fn claude_offer_gives_one_choice_per_kind() {
    let block = offer(
        "weekly_b",
        json!([
            grant(
                json!({ "id": "weekly_a", "clears": ["seven_day"], "ends_at": "2027-01-02T00:00:00Z" })
            ),
            grant(
                json!({ "id": "weekly_b", "clears": ["seven_day"], "ends_at": "2027-02-02T00:00:00Z" })
            ),
            grant(json!({ "id": "fable_a", "gives_back_weekly": true, "type": "weekly" })),
            grant(json!({ "id": "session_a", "type": "session", "resets_left": 2 })),
            grant(json!({ "id": "full_a", "clears": ["five_hour", "seven_day"] })),
        ]),
    );
    let c = claude_offer(&block, NOW).unwrap();
    let got: Vec<_> = c
        .options
        .iter()
        .map(|o| (o.kind.as_str(), o.id.as_str(), o.available_count))
        .collect();
    assert_eq!(
        got,
        [
            ("session", "session_a", 2),
            ("weekly", "weekly_b", 2),
            ("fable", "fable_a", 1),
            ("full", "full_a", 1),
        ],
        "Anthropic's next reset is the one picked in its kind"
    );
    assert_eq!(c.available_count, 6);
    assert_eq!(
        c.next_expires_at_ms,
        parse_rfc3339_ms("2027-02-02T00:00:00Z")
    );
}

#[test]
fn claude_offer_leaves_out_what_cannot_be_used_now() {
    for unusable in [
        json!({ "usable_now": false }),
        json!({ "usable_now": null }),
        json!({ "paused": true }),
        json!({ "resets_left": 0 }),
        json!({ "resets_left": -1 }),
        json!({ "ends_at": "2026-01-01T00:00:00Z" }),
        json!({ "ends_at": "soon" }),
        json!({ "id": "../../etc" }),
        json!({ "id": 4 }),
    ] {
        let block = offer("grant_a", json!([grant(unusable.clone())]));
        assert_eq!(claude_offer(&block, NOW), None, "{unusable}");
    }
    let one = json!([grant(json!({}))]);
    assert!(claude_offer(&offer("grant_a", one.clone()), NOW).is_some());
    assert_eq!(claude_offer(&offer("gone", one.clone()), NOW), None);
    for block in [
        Value::Null,
        json!({}),
        json!({ "eligible": false, "next_grant_id": "grant_a", "grants": one }),
        json!({ "eligible": true, "next_grant_id": "grant_a" }),
        json!({ "eligible": true, "grants": one }),
    ] {
        assert_eq!(claude_offer(&block, NOW), None, "{block}");
    }
}

/// A one-answer Anthropic: gives its address and what it was asked.
async fn anthropic(
    status: u16,
    answer: Value,
) -> (
    String,
    tokio::sync::mpsc::UnboundedReceiver<(String, String, Value)>,
) {
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
    let app = Router::new().fallback(
        move |uri: axum::http::Uri, headers: axum::http::HeaderMap, body: axum::body::Bytes| {
            let auth = headers["authorization"].to_str().unwrap().to_string();
            let body = serde_json::from_slice(&body).unwrap_or(Value::Null);
            tx.send((uri.to_string(), auth, body)).unwrap();
            let answer = answer.clone();
            async move { (StatusCode::from_u16(status).unwrap(), Json(answer)) }
        },
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (base, rx)
}

#[tokio::test]
async fn claude_offer_is_read_beside_the_limits() {
    let http = reqwest::Client::new();
    let answer = json!({ "cedar_ember": offer("grant_a", json!([grant(json!({}))])) });
    let (base, mut asked) = anthropic(200, answer).await;
    let c = read_claude_offer(&http, &base, "tok", NOW).await.unwrap();
    assert_eq!(c.options[0].id, "grant_a");
    let (uri, auth, _) = asked.recv().await.unwrap();
    assert_eq!(uri, "/api/oauth/usage?cedar_ember=1&skip_spend=1");
    assert_eq!(auth, "Bearer tok");

    let (base, _asked) = anthropic(500, json!({})).await;
    assert_eq!(read_claude_offer(&http, &base, "tok", NOW).await, None);
}

#[tokio::test]
async fn claude_claim_names_the_reset_and_the_attempt() {
    let http = reqwest::Client::new();
    let (base, mut asked) = anthropic(200, json!({ "result": "reset" })).await;
    let out = claim_claude(&http, &base, "tok", "org-1", "grant_a", "att-1").await;
    assert_eq!(out, Outcome::Reset);
    let (uri, auth, body) = asked.recv().await.unwrap();
    assert_eq!(uri, "/api/organizations/org-1/reset_rate_limits");
    assert_eq!(auth, "Bearer tok");
    assert_eq!(
        body,
        json!({ "program": "cedar_ember", "grant_id": "grant_a", "request_id": "att-1" })
    );
}

/// An answer that does not say what happened keeps the attempt open; it is never a success.
#[tokio::test]
async fn claude_answers_map_to_outcomes() {
    let http = reqwest::Client::new();
    for (status, answer, code, settled) in [
        (
            200,
            json!({ "result": "already_used" }),
            "already_redeemed",
            true,
        ),
        (
            200,
            json!({ "result": "not_limited" }),
            "nothing_to_reset",
            true,
        ),
        (200, json!({ "result": "ineligible" }), "no_credit", true),
        (200, json!({ "result": "cooldown" }), "failed", true),
        (
            200,
            json!({ "result": "unavailable" }),
            "unconfirmed",
            false,
        ),
        (
            200,
            json!({ "result": "something_new" }),
            "unconfirmed",
            false,
        ),
        (200, json!({}), "unconfirmed", false),
        (401, json!({}), "failed", true),
        (429, json!({}), "failed", true),
        (500, json!({}), "unconfirmed", false),
    ] {
        let (base, _asked) = anthropic(status, answer.clone()).await;
        let out = claim_claude(&http, &base, "tok", "org", "g", "a").await;
        assert_eq!(
            (out.code(), out.settled()),
            (code, settled),
            "{status} {answer}"
        );
    }
    let nobody = claim_claude(&http, "http://127.0.0.1:1", "tok", "org", "g", "a").await;
    assert_eq!((nobody.code(), nobody.settled()), ("failed", true));
}

/// A `codex` that answers `initialize`, then `consume` with `answer`, and writes what it got.
#[cfg(unix)]
fn fake_codex(dir: &Path, answer: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let bin = dir.join("codex");
    let log = dir.join("asked");
    let script = format!(
        "#!/bin/sh\nwhile read -r line; do\n  echo \"$CODEX_HOME $line\" >> '{}'\n  case \"$line\" in\n    *'\"initialize\"'*) echo '{{\"id\":1,\"result\":{{}}}}' ;;\n    *consume*) {answer} ;;\n  esac\ndone\n",
        log.display()
    );
    std::fs::write(&bin, script).unwrap();
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    bin
}

#[cfg(unix)]
#[tokio::test]
async fn codex_answers_map_to_outcomes() {
    let result = |o: &str| format!("echo '{{\"id\":2,\"result\":{{\"outcome\":\"{o}\"}}}}'");
    let error = |m: &str| format!("echo '{{\"id\":2,\"error\":{{\"message\":\"{m}\"}}}}'");
    for (answer, code, settled) in [
        (result("reset"), "reset", true),
        (result("alreadyRedeemed"), "already_redeemed", true),
        (result("nothingToReset"), "nothing_to_reset", true),
        (result("noCredit"), "no_credit", true),
        (result("somethingNew"), "unconfirmed", false),
        (error("Invalid request: unknown variant"), "failed", true),
        (
            error("codex account authentication required"),
            "failed",
            true,
        ),
        (error("stream closed"), "unconfirmed", false),
        ("exit 1".into(), "unconfirmed", false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let bin = fake_codex(dir.path(), &answer);
        let out = redeem_codex(&bin, Some(Path::new("/acc/work")), "att-1").await;
        assert_eq!((out.code(), out.settled()), (code, settled), "{answer}");
        let asked = std::fs::read_to_string(dir.path().join("asked")).unwrap();
        let consume = asked.lines().find(|l| l.contains("consume")).unwrap();
        assert!(consume.starts_with("/acc/work "), "{consume}");
        assert!(
            consume.contains(r#""params":{"idempotencyKey":"att-1"}"#),
            "{consume}"
        );
    }
    let missing = redeem_codex(Path::new("/nowhere/codex"), None, "a").await;
    assert_eq!((missing.code(), missing.settled()), ("failed", true));
}

fn cfg(id: &str, driver: &str, args: &[&str]) -> ProviderInstanceConfig {
    ProviderInstanceConfig {
        instance_id: id.into(),
        label: id.into(),
        driver_kind: driver.into(),
        binary_path: None,
        args: args.iter().map(|a| a.to_string()).collect(),
        default_model: None,
        enabled: true,
        appearance: Default::default(),
    }
}

#[test]
fn a_card_leads_to_its_account_and_every_instance_on_it() {
    let home = tempfile::tempdir().unwrap();
    let configs = [
        cfg("claude-default", "claude", &[]),
        cfg("claude-work", "claude", &["CLAUDE_CONFIG_DIR=/acc/work"]),
        cfg("claude-work-2", "claude", &["CLAUDE_CONFIG_DIR=/acc/work"]),
        cfg("codex-main", "codex", &[]),
        cfg("codex-work", "codex", &["CODEX_HOME=/acc/codex"]),
    ];
    let on = |account: &str| {
        let target = find_target(home.path(), &configs, account).expect(account);
        instances_on(home.path(), &configs, &target)
    };
    assert_eq!(on("claude-default"), ["claude-default"]);
    assert_eq!(on("claude-work"), ["claude-work", "claude-work-2"]);
    assert_eq!(on("codex"), ["codex-main", "codex-default"]);
    assert_eq!(on("codex-work"), ["codex-work"]);
    assert_eq!(find_target(home.path(), &configs, "antigravity"), None);
    assert_eq!(find_target(home.path(), &configs, "bot-x"), None);
}

#[test]
fn threads_wait_while_a_plan_window_is_still_full() {
    let account = |windows: &[(&str, f64)], error: Option<&str>| LimitAccount {
        key: "claude-default".into(),
        label: "Claude".into(),
        plan: None,
        windows: windows
            .iter()
            .map(|(id, used)| LimitWindow {
                id: (*id).into(),
                label: (*id).into(),
                used_percent: *used,
                window_minutes: None,
                resets_at_ms: None,
            })
            .collect(),
        observed_at_ms: 0,
        email: None,
        reset_credits: None,
        error: error.map(String::from),
    };
    let open = [
        ("five_hour", 0.0),
        ("seven_day", 80.0),
        ("monthly_spend", 100.0),
    ];
    assert!(limits_are_open(&account(&open, None)));
    assert!(!limits_are_open(&account(&open, Some("offline"))));
    let weekly_full = [("five_hour", 0.0), ("seven_day", 100.0)];
    assert!(!limits_are_open(&account(&weekly_full, None)));
}

#[tokio::test]
async fn route_refuses_before_anything_is_sent() {
    use axum::body::Body;
    use axum::http::Request;
    use tower::ServiceExt;
    let dir = tempfile::tempdir().unwrap();
    let id = fondation_auth::HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let rt = FondationRuntime::new(
        id,
        Arc::new(fondation_store::FondationStore::open(&dir.path().join("db")).unwrap()),
        Arc::new(fondation_auth::AssetStore::new(dir.path().join("assets")).unwrap()),
        Arc::new(fondation_providers::ProviderRegistry::default()),
        0,
    );
    let app = router().with_state(rt);
    let ask = |body: Value| {
        let req = Request::post("/api/usage/limits/reset-credit")
            .header("content-type", "application/json")
            .body(Body::from(body.to_string()))
            .unwrap();
        app.clone().oneshot(req)
    };
    // No API token: an agent's shell on this Mac cannot spend a reset.
    let res = ask(json!({ "account": "codex", "attempt_id": "a" }))
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::UNAUTHORIZED);
}
