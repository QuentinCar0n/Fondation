//! Written from `ActivityPages.swift`, `UsageExtras.swift`, `UsageLimitsSetup.swift`,
//! `UsageLimitRefill.swift` and `SidebarLimitRing.swift`: the Mac has no tests of these rules.

use serde_json::{Value, json};

use super::figures::{capitalized, file_size, percent};
use super::*;
use crate::logic::clock::{LocalClock, utc};

const MIN: i64 = 60_000;
const NOW: i64 = 1_766_000_000_000;

#[test]
fn figures_are_short_and_american() {
    for (n, text) in [
        (0, "0"),
        (999, "999"),
        (1_000, "1K"),
        (522_400, "522K"),
        (12_340, "12.3K"),
        (2_010_000_000, "2.01B"),
        (40_400_000_000, "40.4B"),
        (1_500_000, "1.5M"),
    ] {
        assert_eq!(usage_compact(n), text);
    }
    assert_eq!(usage_dollars(15_668.94), "$15,668.94");
    assert_eq!(usage_dollars(0.004), "$0.00");
    assert_eq!(usage_dollars(-0.004), "$0.00");
    assert_eq!(usage_dollars(-3.5), "-$3.50");
    for (part, text) in [
        (0.0, "0.0%"),
        (0.0004, "<0.1%"),
        (0.042, "4.2%"),
        (0.374, "37%"),
        (1.0, "100%"),
    ] {
        assert_eq!(percent(part), text);
    }
    assert_eq!(file_size(12_430_000), "12.4 MB");
    assert_eq!(file_size(12_000), "12 KB");
    assert_eq!(file_size(512), "512 bytes");
    assert_eq!(capitalized("my-AGENT two"), "My-Agent Two");
}

// ---- Limits ----

fn window(id: &str, label: &str, used: f64, minutes: i64, resets_in_min: Option<i64>) -> Value {
    json!({"id": id, "label": label, "used_percent": used, "window_minutes": minutes,
        "resets_at_ms": resets_in_min.map(|m| NOW + m * MIN)})
}

fn report() -> String {
    json!({"pools": [
        {"driver": "claude", "key": "claude-default", "label": "Claude", "instance_id": "claude-default",
         "accounts": [{"key": "a1", "label": "Main", "plan": " Max ", "observed_at_ms": 1, "windows": [
            window("seven_day", "Weekly", 20.0, 10_080, Some(5_040)),
            window("five_hour", "Session", 54.4, 300, Some(134)),
            window("opus", "Weekly · Opus", 90.0, 10_080, None)],
            "reset_credits": {"available_count": 2, "next_expires_at_ms": NOW + 3 * 1440 * MIN + 4 * 60 * MIN, "restores_percent": 50}}]},
        {"driver": "claude", "key": "work", "label": "Work", "accent_color": "#3b82f6", "instance_id": "acc_1",
         "accounts": [{"key": "a2", "label": "Work", "plan": null, "windows": [
            window("five_hour", "Session", 10.0, 300, Some(30))]}]},
        {"driver": "claude", "key": "copy", "label": "Copy", "same_account_as": "work",
         "accounts": [{"key": "a3", "label": "Copy", "plan": null, "windows": [
            window("five_hour", "Session", 10.0, 300, Some(30))]}]},
        {"driver": "codex", "label": "Codex", "accounts": [
            {"key": "c", "label": "Codex", "plan": null, "windows": [], "error": "Sign in to Codex to see limits."}]},
        {"driver": "my-agent", "label": "Mine", "accounts": []}],
        "refreshing": true})
    .to_string()
}

#[test]
fn an_answer_is_kept_and_asked_again_ten_times() {
    let answer = |status, tries| usage_limits_answer(status, &report(), tries);
    let again = |again| LimitsAnswer::Report {
        empty: false,
        again,
    };
    assert_eq!(answer(200, 0), again(true));
    assert_eq!(answer(200, 10), again(false));
    assert_eq!(answer(502, 0), LimitsAnswer::Failed);
    assert_eq!(
        usage_limits_answer(200, r#"{"pools":[]}"#, 0),
        LimitsAnswer::Report {
            empty: true,
            again: false
        }
    );
    assert_eq!(
        usage_limits_answer(200, r#"{"pools":[{"driver":"x"}]}"#, 0),
        LimitsAnswer::Failed
    );
    assert_eq!(usage_limits_plan(true).query[0].name, "fresh");
    assert!(usage_limits_plan(false).query.is_empty());
    assert_eq!(
        usage_limits_file("http://127.0.0.1:3773/"),
        "usage-limits-http___127_0_0_1_3773_.json"
    );
}

#[test]
fn the_cards_group_the_windows_of_an_agent() {
    let v = usage_limits_view(&report(), NOW).unwrap();
    assert!(v.can_manage);
    let labels: Vec<&str> = v.groups.iter().map(|g| g.label.as_str()).collect();
    assert_eq!(labels, ["Claude", "Codex", "My-Agent"]);
    let claude = &v.groups[0];
    let cards: Vec<&str> = claude.cards.iter().map(|c| c.label.as_str()).collect();
    // The short window first; two of the same length stay as they came.
    assert_eq!(cards, ["Session", "Weekly", "Weekly · Opus"]);
    assert_eq!(claude.slots, 3);
    let session = &claude.cards[0];
    // 46 and 90: the third bar repeats the second one's account.
    assert_eq!(session.left, 68);
    // 45 % and 10 % of the window left: slower than an even pace.
    assert_eq!(session.faster, Some(false));
    // The next reset gives 10 % to one account of two.
    assert_eq!(session.gain.as_deref(), Some("+5%"));
    assert_eq!(session.gain_in.as_deref(), Some("30m"));
    assert_eq!(session.bars[2].same_account_as.as_deref(), Some("Work"));
    assert_eq!(session.bars[1].accent, 0x3B82F6);
    assert_eq!(session.bars[0].accent, 0xD97757);
    assert_eq!(
        session.bars[0].spoken,
        "Claude Session: 46% left, 45% of the window left, Resets in 2h 14m"
    );
    let opus = &claude.cards[2];
    assert_eq!((opus.faster, opus.gain.as_deref()), (None, None));
    assert_eq!(opus.bars[0].spoken, "Claude Weekly · Opus: 10% left");
    assert_eq!(claude.credits.len(), 1);
    assert_eq!(
        claude.credits[0].summary,
        "2 reset credits banked · next expires in 3d 4h"
    );
    assert_eq!(v.groups[1].notes, ["Sign in to Codex to see limits."]);
    assert_eq!(v.groups[2].notes, ["No accounts reported."]);
    assert_eq!(v.groups[2].slots, 2);
}

#[test]
fn the_ring_and_the_menu_read_the_first_account() {
    let g = usage_limit_gauge(&report(), NOW).unwrap();
    assert_eq!(g.title, "Claude · Max");
    // Session and Weekly only: Opus at 90 % does not count.
    assert_eq!((g.used_percent, g.band), (54, GaugeBand::Half));
    assert_eq!(g.windows[0].label, "Weekly");
    assert_eq!(g.windows[1].left, "46% left");
    assert_eq!(g.windows[1].refill.as_deref(), Some("↻ 2h 14m"));
    assert_eq!(g.spoken, "Usage limit 54 percent used");
    assert_eq!(
        g.spoken_value,
        "Weekly 80 percent left, Session 46 percent left"
    );
    let glance = usage_limit_glance(&report()).unwrap();
    assert_eq!(glance.text, "Claude: 10% left");
    assert_eq!(glance.band, GaugeBand::High);
    // Claude comes first even when another agent is before it.
    let two = json!({"pools": [
        {"driver": "codex", "label": "Codex", "accounts": [{"key": "c", "plan": "Pro", "windows": [window("w", "Weekly", 85.0, 1, None)]}]},
        {"driver": "claude", "label": "Claude", "accounts": [{"key": "a", "plan": "", "windows": [window("x", "Other", 1.0, 1, Some(-1))]}]}]})
    .to_string();
    let g = usage_limit_gauge(&two, NOW).unwrap();
    assert_eq!((g.title.as_str(), g.band), ("Claude", GaugeBand::Low));
    assert_eq!(g.windows[0].refill.as_deref(), Some("resets now"));
    assert_eq!(usage_limit_gauge(r#"{"pools":[]}"#, NOW), None);
}

#[test]
fn a_thread_reads_its_own_account() {
    let of = |id: &str| usage_thread_limits(Some(report()), id, NOW);
    let main = of("claude-default");
    assert_eq!(main.summary, "10% left");
    assert_eq!(main.fill, Some(0.1));
    assert_eq!(main.rows.len(), 3);
    assert_eq!(main.credits.as_deref(), Some("2 banked · expires in 3d 4h"));
    assert_eq!(of("acc_1").summary, "90% left");
    // Another instance of the same agent takes the first card of it.
    assert_eq!(of("claude-new").summary, "10% left");
    assert_eq!(of("codex-default").summary, "No limits reported");
    assert_eq!(usage_thread_limits(None, "x", NOW).fill, None);
    assert!(usage_access_text("Claude-default").contains("Anthropic"));
    assert!(usage_access_text("codex").starts_with("Reads its sign-in"));
    assert_eq!(usage_reset_text(200, " "), "Reset applied.");
    assert_eq!(usage_reset_text(409, "No credit."), "No credit.");
    assert_eq!(usage_reset_text(0, ""), "Could not reach the environment.");
}

// ---- The report ----

fn model(source: &str, name: &str, tokens: u64, cost: f64, price: &str) -> Value {
    json!({"source": source, "provider": source.replace("fondation", "acp"), "model": name, "threads": 1, "messages": 2,
        "input_tokens": tokens / 10, "output_tokens": tokens / 10, "cache_read_tokens": tokens / 2,
        "cache_write_tokens": tokens - tokens / 10 * 2 - tokens / 2, "cost_usd": cost,
        "rates": if price == "unpriced" { Value::Null } else { json!([10.0, 50.0, 1.0, 12.5]) }, "price_source": price})
}

fn period(name: &str, key: &str, claude: f64, codex: f64) -> Value {
    json!({name: key, "messages": 1, "runs": 1, "input_tokens": 1000, "output_tokens": 0, "cache_read_tokens": 0,
        "cache_write_tokens": 0, "cost_usd": claude + codex,
        "sources": {"claude": {"cost_usd": claude, "total_tokens": 600}, "codex": {"cost_usd": codex, "total_tokens": 400}}})
}

/// 2026-12-20T00:00Z.
const SINCE: i64 = 1_797_724_800_000;

fn usage() -> String {
    json!({"since_ms": SINCE, "since_day": "2026-12-18", "totals": {},
        "by_day": [period("day", "2026-12-18", 0.0, 0.0), period("day", "2026-12-19", 30.0, 10.0), period("day", "2026-12-20", 7.0, 0.0)],
        "by_hour": [period("hour", "2026-12-20T00", 1.0, 0.5), period("hour", "2026-12-20T13", 2.0, 0.0), period("hour", "2026-12-19T13", 9.0, 9.0)],
        "by_model": [model("claude", "claude-opus-5-5", 1_000_000, 30.0, "automatic"), model("codex", "gpt-6", 3_000_000, 10.0, "automatic"),
            model("claude", "mystery", 1_200_000, 0.0, "unpriced"), model("fondation", "kimi", 0, 0.0, "")],
        "by_project": [{"project_id": "p", "name": "Atlas", "threads": 3, "messages": 40}],
        "by_thread": [{"thread_id": "t", "title": "Deleted conversation", "deleted": true, "runs": 4, "messages": 9, "input_tokens": 1, "output_tokens": 1,
            "cache_read_tokens": 1, "cache_write_tokens": 1, "cost_usd": 1.0}],
        "agent_scan": {"files_scanned": 1200, "files_cached": 4, "bytes_scanned": 12_430_000}})
    .to_string()
}

fn choice() -> UsageChoice {
    UsageChoice {
        days: 30,
        tokens: false,
        provider: "all".into(),
        agents: "claude,codex".into(),
        agents_on: true,
    }
}

fn view(c: UsageChoice) -> UsageReportView {
    usage_report_view(&usage(), c, utc(2026, 12, 20, 15, 0)).unwrap()
}

#[test]
fn the_cost_page_counts_the_logs_of_the_agents() {
    let v = view(choice());
    assert_eq!(v.total, "$40.00");
    assert_eq!(v.sessions, "1,204 sessions · API estimate");
    let names: Vec<_> = v.providers.iter().map(|p| p.label.as_str()).collect();
    assert_eq!(names, ["acp", "Claude Code", "Codex"]);
    assert_eq!(v.agents[0].amount, "$30.00");
    assert_eq!(v.agents[0].detail, "75.0% of cost · 2.2M tokens");
    assert_eq!(v.agents[1].color, None);
    assert_eq!(v.note, UsageNote::Nothing);
    let totals: Vec<_> = v.totals.iter().map(|f| f.value.as_str()).collect();
    // 2 000 000 read from the cache at 1 in place of 10, the unpriced model left out.
    assert_eq!(totals, ["5.2M", "2.6M", "520K", "520K", "$18.00"]);
    let rows: Vec<_> = v
        .models
        .iter()
        .map(|m| (m.title.as_str(), m.cost.as_str(), m.share.as_str()))
        .collect();
    assert_eq!(
        rows,
        [
            ("claude-opus-5-5", "$30.00", "75%"),
            ("gpt-6", "$10.00", "25%"),
            ("mystery", "Unpriced", ""),
            ("kimi (Fondation, acp)", "–", "")
        ]
    );
    assert_eq!(v.models[1].bar, Some(10.0 / 30.0));
    assert!(v.models[2].unpriced && v.models[2].bar.is_none());
    assert_eq!(
        v.periods.header,
        ["Day", "Claude Code", "Codex", "Total", "Tokens"]
    );
    assert_eq!(
        v.periods.rows[1].cells,
        ["Dec 19", "$30.00", "$10.00", "$40.00", "1K"]
    );
    assert_eq!(v.periods.rows.len(), 3);
    assert_eq!(v.projects.unwrap().rows[0].cells, ["Atlas", "3", "40"]);
    let c = v.conversations.unwrap();
    assert!(c.rows[0].dimmed);
    assert_eq!(c.rows[0].cells[2], "4");
    assert_eq!(
        v.footnotes,
        [
            "Scanned 1200 log files (12.4 MB), 4 from cache. Costs are estimates from public list prices."
        ]
    );
    let types = v.types.unwrap();
    assert_eq!(types.label, "Cost by type");
    // The models with a rate: 400 000 of input at 10, 2 000 000 read at 1.
    assert_eq!(types.segments[0].text, "$4.00");
    assert_eq!(types.segments[1].text, "$2.00");
}

#[test]
fn the_chart_has_round_marks() {
    let c = view(choice()).chart;
    assert_eq!(
        (c.title.as_str(), c.spoken.as_str()),
        ("Daily cost", "Daily cost by provider")
    );
    let texts = |t: &[UsageTick]| t.iter().map(|t| t.text.clone()).collect::<Vec<_>>();
    assert_eq!(texts(&c.y_ticks), ["0", "$10.00", "$20.00", "$30.00"]);
    assert_eq!(texts(&c.x_ticks), ["Dec 18", "Dec 19", "Dec 20"]);
    assert_eq!(c.lines.len(), 2);
    assert_eq!(c.lines[0].points[1], UsagePoint { x: 0.5, y: 1.0 });
    // Nothing is known of the days of another provider.
    let mut other = choice();
    other.provider = "acp".into();
    let v = view(other);
    assert_eq!(v.note, UsageNote::NoTokens);
    assert!(v.chart.lines.is_empty() && v.periods.rows.is_empty() && v.projects.is_none());
    let mut off = choice();
    off.agents_on = false;
    let v = view(off);
    assert_eq!(v.note, UsageNote::AgentsOff);
    assert!(v.chart.lines.is_empty());
}

#[test]
fn the_past_day_is_told_by_the_hour_of_the_user() {
    let mut c = choice();
    (c.days, c.tokens) = (1, true);
    let clock = LocalClock {
        utc_offset_min: 60,
        ..utc(2026, 12, 20, 15, 0)
    };
    let v = usage_report_view(&usage(), c, clock).unwrap();
    assert_eq!(v.chart.title, "Hourly processed tokens");
    assert_eq!(v.chart.lines[0].points.len(), 24);
    let first: Vec<_> = v.periods.rows.iter().map(|r| r.cells[0].as_str()).collect();
    // Yesterday is out of the window.
    assert_eq!(first, ["2 PM", "1 AM"]);
    assert_eq!(v.chart.x_ticks[1].text, "5 AM");
    assert_eq!(v.sessions, "1,204 sessions");
    assert_eq!(v.total, "5.2M");
    assert_eq!(v.agents[0].detail, "42.3% of tokens · $30.00");
    // By tokens, the biggest first.
    assert_eq!(v.models[0].title, "gpt-6");
    assert_eq!(v.footnotes[1], "Past 24h covers the current UTC day.");
}

#[test]
fn a_model_opens_with_its_rates() {
    let d = |id| usage_model_details(&usage(), choice(), id).unwrap();
    let opus = d("claude/claude/claude-opus-5-5");
    assert_eq!(opus.subtitle, "Claude Code · 75% of cost");
    let figures: Vec<_> = opus
        .figures
        .iter()
        .map(|f| format!("{} {}", f.label, f.value))
        .collect();
    assert_eq!(
        figures,
        [
            "Cost $30.00",
            "Tokens 1M",
            "Per 1M tokens $30.00",
            "Cache hit 56%"
        ]
    );
    assert_eq!(opus.types.len(), 2);
    let unknown = d("claude/claude/mystery");
    assert_eq!(unknown.subtitle, "Claude Code");
    assert_eq!(
        unknown.unpriced.as_deref(),
        Some("1.2M tokens have no known price")
    );
    assert_eq!(unknown.types.len(), 1);
    let rates = |m| usage_automatic_rates(Some(usage()), m);
    assert_eq!(rates("gpt-6"), ["10.00", "50.00", "1.00", "12.50"]);
    assert_eq!(rates("mystery"), ["0.00"; 4]);
}

#[test]
fn a_first_scan_says_how_far_it_is() {
    let pending = r#"{"pending":true,"progress":{"files_total":1200,"files_done":300,"bytes_total":0,"bytes_done":0}}"#;
    assert_eq!(
        usage_report_answer(200, pending, 0),
        UsageAnswer::Scanning {
            part: 0.25,
            text: Some("Reading agent logs… 300 of 1,200 files".into())
        }
    );
    assert_eq!(
        usage_report_answer(200, r#"{"pending":true}"#, 0),
        UsageAnswer::Scanning {
            part: 0.0,
            text: None
        }
    );
    assert_eq!(
        usage_report_answer(200, &usage(), 0),
        UsageAnswer::Report { again: false }
    );
    let failed = |status, body: &str| match usage_report_answer(status, body, 0) {
        UsageAnswer::Failed { message } => message,
        other => panic!("{other:?}"),
    };
    assert_eq!(failed(500, "disk full\n"), "disk full");
    assert_eq!(failed(0, ""), "The daemon is not reachable.");
    assert_eq!(failed(200, "{}"), "Unreadable usage report.");
    let plan = usage_report_plan(7, true, 60);
    let query: Vec<_> = plan
        .query
        .iter()
        .map(|q| format!("{}={}", q.name, q.value))
        .collect();
    assert_eq!(query, ["days=7", "agents=true", "progress=true", "tz=60"]);
}

// ---- Prices ----

#[test]
fn prices_are_edited_row_by_row() {
    let saved = r#"[{"model_id":"a","input":1.5,"output":0.25},{"model_id":"b","map_to":"a"}]"#;
    let mut d = usage_price_drafts(saved).unwrap();
    assert_eq!(d[0].rates, ["1.5", "0.25", "", ""]);
    assert!(!usage_prices_changed(d.clone(), saved));
    assert_eq!(
        usage_price_kept_by(d.clone(), "a").as_deref(),
        Some("b maps this model. Remove it from \"Apply to\" or clear its mapping first.")
    );
    assert_eq!(usage_price_kept_by(d.clone(), "b"), None);
    d[1].removed = true;
    assert_eq!(usage_price_kept_by(d.clone(), "a"), None);
    assert!(usage_prices_changed(d.clone(), saved));
    d.push(PriceDraft {
        id: "new:1".into(),
        model: " c ".into(),
        is_new: true,
        map_to: String::new(),
        rates: vec!["0".into(), ".".into(), "2".into(), String::new()],
        removed: false,
    });
    let body: Value = serde_json::from_str(&usage_prices_save_plan(d).body.unwrap()).unwrap();
    assert_eq!(
        body,
        json!([{"model_id": "a", "input": 1.5, "output": 0.25}, {"model_id": "c", "input": 0.0, "cache_read": 2.0}])
    );
    for (text, ok) in [
        ("", true),
        (".", true),
        ("1.25", true),
        ("x", false),
        ("1,2", false),
        ("inf", false),
    ] {
        assert_eq!(usage_rate_allowed(text), ok, "{text}");
    }
    assert_eq!(usage_prices_saved(200, "[]"), PricesSaved::Saved);
    assert_eq!(usage_prices_saved(0, ""), PricesSaved::NoAnswer);
    assert_eq!(
        usage_prices_saved(400, "Enter a model ID."),
        PricesSaved::Refused {
            message: "Enter a model ID.".into()
        }
    );
}
