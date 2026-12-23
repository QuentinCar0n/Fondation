use std::collections::BTreeMap;

use chrono::NaiveDate;
use serde_json::{Value, json};

use super::mcp;
use super::{
    CATEGORIES, Day, HealthStore, Kind, SettingsPatch, SyncBody, SyncError, context_text, period,
    stats, summarize,
};

fn today() -> NaiveDate {
    NaiveDate::from_ymd_opt(2026, 12, 15).unwrap()
}

fn day(date: &str, value: f64) -> Day {
    Day {
        date: date.into(),
        value,
        min: None,
        max: None,
        count: None,
        parts: BTreeMap::new(),
    }
}

fn store() -> (tempfile::TempDir, HealthStore) {
    let dir = tempfile::tempdir().unwrap();
    let s = HealthStore::open(dir.path());
    (dir, s)
}

fn enable(s: &HealthStore, allowed: &[&str]) {
    s.set_settings(SettingsPatch {
        enabled: Some(true),
        access: Some(allowed.iter().map(|c| (c.to_string(), true)).collect()),
    })
    .unwrap();
}

fn body(cat: &str, days: Vec<Day>) -> SyncBody {
    SyncBody {
        device: Some("iPhone".into()),
        days: BTreeMap::from([(cat.to_string(), days)]),
    }
}

fn text_of(result: &Value) -> String {
    result["content"][0]["text"]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

#[test]
fn off_by_default_and_sync_refused_while_off() {
    let (_d, s) = store();
    assert!(!s.enabled());
    assert!(s.allowed_categories().is_empty());
    let r = s.sync(body("steps", vec![day("2026-12-14", 8000.0)]), 1, today());
    assert_eq!(r, Err(SyncError::Off));
    assert!(s.days("steps").is_empty());
}

#[test]
fn sync_merges_by_date_and_persists() {
    let (dir, s) = store();
    enable(&s, &["steps"]);
    s.sync(
        body(
            "steps",
            vec![day("2026-12-13", 5000.0), day("2026-12-14", 6000.0)],
        ),
        1,
        today(),
    )
    .unwrap();
    // The same day again replaces it.
    s.sync(
        body(
            "steps",
            vec![day("2026-12-14", 9000.0), day("2026-12-15", 100.0)],
        ),
        2,
        today(),
    )
    .unwrap();
    let days = s.days("steps");
    assert_eq!(
        days.iter().map(|d| d.value).collect::<Vec<_>>(),
        vec![5000.0, 9000.0, 100.0]
    );
    let again = HealthStore::open(dir.path());
    assert_eq!(again.days("steps").len(), 3);
    assert_eq!(again.last_sync(), (2, Some("iPhone".into())));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(dir.path().join("health.json"))
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o600);
    }
    #[cfg(windows)]
    assert!(fondation_platform::secret_file::is_private(&dir.path().join("health.json")).unwrap());
}

#[test]
fn sync_rejects_bad_input_without_echoing_values() {
    let (_d, s) = store();
    enable(&s, &[]);
    let r = s.sync(
        body(
            "steps",
            vec![day("2026-13-01", 1.0), day("2026-12-01", f64::NAN)],
        ),
        1,
        today(),
    );
    let Err(SyncError::Invalid(errors)) = r else {
        panic!("expected invalid")
    };
    assert_eq!(errors.len(), 2);
    assert!(errors.iter().all(|e| !e.contains("NaN")));
    assert!(matches!(
        s.sync(body("bloodType", vec![day("2026-12-01", 1.0)]), 1, today()),
        Err(SyncError::Invalid(_))
    ));
    // Days in the future (beyond tomorrow, time zones aside) are refused.
    assert!(matches!(
        s.sync(body("steps", vec![day("2027-01-30", 1.0)]), 1, today()),
        Err(SyncError::Invalid(_))
    ));
}

#[test]
fn old_days_are_dropped() {
    let (_d, s) = store();
    enable(&s, &[]);
    s.sync(
        body(
            "weight",
            vec![day("2025-01-01", 80.0), day("2026-12-01", 79.0)],
        ),
        1,
        today(),
    )
    .unwrap();
    assert_eq!(s.days("weight").len(), 1);
}

#[test]
fn delete_forgets_days_and_reads_keeps_settings() {
    let (_d, s) = store();
    enable(&s, &["steps"]);
    s.sync(body("steps", vec![day("2026-12-14", 1.0)]), 1, today())
        .unwrap();
    mcp::call(&s, "thr_1", "health_categories", &json!({}));
    assert_eq!(s.reads().len(), 1);
    s.delete_data();
    assert!(s.days("steps").is_empty());
    assert!(s.reads().is_empty());
    assert_eq!(s.last_sync(), (0, None));
    assert!(s.allowed("steps"));
}

#[test]
fn unknown_access_category_is_refused() {
    let (_d, s) = store();
    let r = s.set_settings(SettingsPatch {
        enabled: None,
        access: Some(BTreeMap::from([("dna".to_string(), true)])),
    });
    assert!(r.is_err());
}

#[test]
fn periods() {
    let p = period("7d", None, None, today()).unwrap();
    assert_eq!(p.days(), 7);
    assert_eq!(p.from, NaiveDate::from_ymd_opt(2026, 12, 9).unwrap());
    let prev = p.previous();
    assert_eq!(prev.to, NaiveDate::from_ymd_opt(2026, 12, 8).unwrap());
    assert_eq!(prev.days(), 7);
    assert_eq!(period("1y", None, None, today()).unwrap().days(), 365);
    assert!(period("2w", None, None, today()).is_err());
    let custom = period("", Some("2026-12-01"), Some("2026-12-10"), today()).unwrap();
    assert_eq!(custom.days(), 10);
    assert!(period("", Some("2026-12-10"), Some("2026-12-01"), today()).is_err());
}

#[test]
fn stats_totals_and_measures() {
    let p = period("7d", None, None, today()).unwrap();
    let days = vec![
        day("2026-12-13", 4000.0),
        day("2026-12-14", 6000.0),
        day("2026-12-01", 99999.0),
    ];
    let s = stats(Kind::Total, &days, p);
    assert_eq!(s.days_with_data, 2);
    assert_eq!(s.avg, Some(5000.0));
    assert_eq!(s.total, Some(10000.0));
    assert_eq!((s.min, s.max), (Some(4000.0), Some(6000.0)));

    let mut hr = day("2026-12-14", 60.0);
    hr.min = Some(52.0);
    hr.max = Some(71.0);
    let m = stats(Kind::Measure, &[day("2026-12-13", 58.0), hr], p);
    assert_eq!(m.total, None);
    assert_eq!((m.min, m.max), (Some(52.0), Some(71.0)));
    assert_eq!(m.latest, Some(("2026-12-14".into(), 60.0)));
}

#[test]
fn summary_compares_with_previous_period_and_buckets() {
    let c = super::category("steps").unwrap();
    let mut days = Vec::new();
    for i in 0..14 {
        let d = today() - chrono::Duration::days(i);
        // This week 11000, the week before 10000.
        days.push(day(
            &d.format("%Y-%m-%d").to_string(),
            if i < 7 { 11000.0 } else { 10000.0 },
        ));
    }
    let p = period("7d", None, None, today()).unwrap();
    let s = summarize(c, &days, p, None);
    assert_eq!(s["average"], json!(11000.0));
    assert_eq!(s["previousAverage"], json!(10000.0));
    assert_eq!(s["changePercent"], json!(10.0));
    assert_eq!(s["granularity"], "day");
    assert_eq!(s["series"].as_array().unwrap().len(), 7);
    let wide = summarize(c, &days, period("6m", None, None, today()).unwrap(), None);
    assert_eq!(wide["granularity"], "week");
    // Monday weeks: 2026-12-15 is a Tuesday, so 14 days span 3 weeks.
    assert_eq!(wide["series"].as_array().unwrap().len(), 3);
}

#[test]
fn sleep_summary_has_stage_averages() {
    let c = super::category("sleep").unwrap();
    let mut night = day("2026-12-14", 420.0);
    night.parts = BTreeMap::from([("deep".into(), 60.0), ("rem".into(), 90.0)]);
    let mut night2 = day("2026-12-13", 400.0);
    night2.parts = BTreeMap::from([("deep".into(), 80.0), ("rem".into(), 70.0)]);
    let s = summarize(
        c,
        &[night, night2],
        period("7d", None, None, today()).unwrap(),
        None,
    );
    assert_eq!(s["stageAverages"]["deep"], json!(70.0));
    assert_eq!(s["stageAverages"]["rem"], json!(80.0));
}

#[test]
fn context_lists_only_given_categories() {
    let (_d, s) = store();
    enable(&s, &["steps"]);
    s.sync(
        SyncBody {
            device: Some("iPhone".into()),
            days: BTreeMap::from([
                ("steps".into(), vec![day("2026-12-14", 12345.0)]),
                ("weight".into(), vec![day("2026-12-14", 80.0)]),
            ]),
        },
        1,
        today(),
    )
    .unwrap();
    let text = context_text(&s, &["steps"], period("7d", None, None, today()).unwrap());
    assert!(text.contains("Steps"));
    assert!(text.contains("12,345"));
    assert!(!text.contains("Weight"));
}

#[test]
fn mcp_is_off_until_enabled_and_logs_denials() {
    let (_d, s) = store();
    assert!(mcp::session_for(&s, 1, "thr_1").is_empty());
    let r = mcp::call(&s, "thr_1", "health_summary", &json!({}));
    assert_eq!(r["isError"], json!(true));
    assert_eq!(s.reads().len(), 1);
    assert!(!s.reads()[0].allowed);

    // On, but nothing allowed: still no server.
    enable(&s, &[]);
    assert!(mcp::session_for(&s, 1, "thr_1").is_empty());
}

#[test]
fn mcp_reads_allowed_categories_only() {
    let (_d, s) = store();
    enable(&s, &["steps"]);
    let session = mcp::session_for(&s, 7433, "thr_9");
    assert_eq!(session.servers.len(), 1);
    assert_eq!(
        session.servers[0].url,
        "http://127.0.0.1:7433/mcp/health/thr_9"
    );

    let today_s = super::today().format("%Y-%m-%d").to_string();
    s.sync(
        SyncBody {
            device: None,
            days: BTreeMap::from([
                ("steps".into(), vec![day(&today_s, 7000.0)]),
                ("weight".into(), vec![day(&today_s, 80.0)]),
            ]),
        },
        1,
        super::today(),
    )
    .unwrap();

    let denied = mcp::call(
        &s,
        "thr_9",
        "health_summary",
        &json!({ "category": "weight" }),
    );
    assert_eq!(denied["isError"], json!(true));
    assert!(!text_of(&denied).contains("80"));

    let all = mcp::call(&s, "thr_9", "health_summary", &json!({ "range": "7d" }));
    assert_eq!(all["isError"], json!(false));
    let parsed: Value = serde_json::from_str(&text_of(&all)).unwrap();
    let cats: Vec<&str> = parsed["summaries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| x["category"].as_str().unwrap())
        .collect();
    assert_eq!(cats, vec!["steps"]);

    let reads = s.reads();
    assert_eq!(reads.len(), 2);
    assert!(!reads[0].allowed);
    assert_eq!(reads[0].categories, vec!["weight"]);
    assert!(reads[1].allowed);
    assert_eq!(reads[1].thread_id.as_deref(), Some("thr_9"));
    // The log holds what was read, never values.
    let log = serde_json::to_string(&reads).unwrap();
    assert!(!log.contains("7000"));

    // Turning a category off takes effect on the next call.
    s.set_settings(SettingsPatch {
        enabled: None,
        access: Some(BTreeMap::from([("steps".to_string(), false)])),
    })
    .unwrap();
    let off = mcp::call(
        &s,
        "thr_9",
        "health_summary",
        &json!({ "category": "steps" }),
    );
    assert_eq!(off["isError"], json!(true));
}

#[test]
fn mcp_rpc_lists_read_only_tools() {
    let (_d, s) = store();
    let r = mcp::rpc(
        &s,
        "thr_1",
        json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" }),
    )
    .unwrap();
    let tools = r["result"]["tools"].as_array().unwrap();
    assert_eq!(tools.len(), 2);
    assert!(
        tools
            .iter()
            .all(|t| t["annotations"]["readOnlyHint"] == json!(true))
    );
    assert!(
        mcp::rpc(
            &s,
            "thr_1",
            json!({ "jsonrpc": "2.0", "method": "notifications/initialized" })
        )
        .is_none()
    );
}

#[test]
fn reads_are_capped() {
    let (_d, s) = store();
    for _ in 0..(super::MAX_READS + 10) {
        mcp::call(&s, "t", "health_categories", &json!({}));
    }
    assert_eq!(s.reads().len(), super::MAX_READS);
}

#[test]
fn every_category_has_a_unit() {
    assert!(
        CATEGORIES
            .iter()
            .all(|c| !c.unit.is_empty() && !c.label.is_empty())
    );
}

async fn http_summary(s: &HealthStore, q: super::RangeQuery) -> (u16, Value) {
    let resp = super::summary_response(s, &q);
    let status = resp.status().as_u16();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap();
    (status, serde_json::from_slice(&bytes).unwrap())
}

fn sync_steps_and_weight(s: &HealthStore) {
    let today_s = super::today().format("%Y-%m-%d").to_string();
    s.sync(
        SyncBody {
            device: None,
            days: BTreeMap::from([
                ("steps".into(), vec![day(&today_s, 7000.0)]),
                ("weight".into(), vec![day(&today_s, 80.0)]),
            ]),
        },
        1,
        super::today(),
    )
    .unwrap();
}

#[tokio::test]
async fn summary_route_is_refused_while_health_is_off() {
    let (_d, s) = store();
    enable(&s, &["steps", "weight"]);
    sync_steps_and_weight(&s);
    s.set_settings(SettingsPatch {
        enabled: Some(false),
        access: None,
    })
    .unwrap();

    let (status, body) = http_summary(&s, super::RangeQuery::default()).await;
    assert_eq!(status, 403);
    assert!(body["error"].as_str().unwrap().contains("off"));
    assert!(body.get("summaries").is_none());
    let reads = s.reads();
    assert_eq!(reads.len(), 1);
    assert!(!reads[0].allowed);
    assert_eq!(reads[0].tool, "app_summary");
    assert_eq!(reads[0].thread_id, None);
}

#[tokio::test]
async fn summary_route_reads_allowed_categories_only() {
    let (_d, s) = store();
    enable(&s, &["steps"]);
    sync_steps_and_weight(&s);

    // A category the user did not allow: 403, nothing returned, the denial logged.
    let (status, body) = http_summary(
        &s,
        super::RangeQuery {
            category: Some("weight".into()),
            ..Default::default()
        },
    )
    .await;
    assert_eq!(status, 403);
    assert!(!body.to_string().contains("80"));
    assert_eq!(s.reads().last().unwrap().categories, vec!["weight"]);
    assert!(!s.reads().last().unwrap().allowed);

    // No category: the allowed ones only, never the others.
    let (status, body) = http_summary(&s, super::RangeQuery::default()).await;
    assert_eq!(status, 200);
    let cats: Vec<&str> = body["summaries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| x["category"].as_str().unwrap())
        .collect();
    assert_eq!(cats, vec!["steps"]);
    let last = s.reads().last().unwrap().clone();
    assert!(last.allowed);
    assert_eq!(last.tool, "app_summary");
    assert_eq!(last.categories, vec!["steps"]);

    // An allowed category by name.
    let (status, body) = http_summary(
        &s,
        super::RangeQuery {
            category: Some("steps".into()),
            range: Some("30d".into()),
            ..Default::default()
        },
    )
    .await;
    assert_eq!(status, 200);
    assert_eq!(body["summaries"][0]["category"], json!("steps"));

    // Bad input stays a 400.
    let (status, _) = http_summary(
        &s,
        super::RangeQuery {
            category: Some("nope".into()),
            ..Default::default()
        },
    )
    .await;
    assert_eq!(status, 400);
}

#[test]
fn tool_and_route_share_one_gate() {
    let (_d, s) = store();
    enable(&s, &["steps"]);
    sync_steps_and_weight(&s);
    let req = super::SummaryRequest {
        category: Some("weight"),
        ..Default::default()
    };
    assert_eq!(
        super::read_summary(&s, None, "app_summary", req),
        Err(super::SummaryRefusal::NotAllowed("weight".into()))
    );
    let tool = mcp::call(
        &s,
        "thr_1",
        "health_summary",
        &json!({ "category": "weight" }),
    );
    assert_eq!(tool["isError"], json!(true));
}
