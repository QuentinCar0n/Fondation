use super::*;

fn editable() -> Bot {
    let mut b = bot();
    b.policy.allowed_folders = vec!["/Users/me/Docs".into()];
    b
}

fn patch(change: BotSettingsChange, bot: &Bot) -> Option<Value> {
    let p = bot_settings_patch(change, bot.clone(), "/Users/me".into())?;
    Some(serde_json::from_str(&p).unwrap())
}

#[test]
fn a_change_of_the_policy_keeps_what_the_machine_has_now() {
    let mut b = editable();
    b.policy.allowed_apps.push("com.apple.Notes".into());
    b.policy.approval_timeout_secs = 600;
    b.policy.auto_resume = false;
    let path = "/Users/me/Invoices".into();
    assert_eq!(
        patch(BotSettingsChange::AddFolder { path }, &b).unwrap(),
        json!({ "policy": { "allowedApps": ["com.apple.Safari", "com.apple.Notes"],
            "allowedFolders": ["/Users/me/Docs", "/Users/me/Invoices"],
            "approvalTimeoutSecs": 600, "autoResume": false } })
    );
    let bundle_ids = vec!["com.apple.Notes".to_string()];
    let apps = patch(BotSettingsChange::SetApps { bundle_ids }, &editable()).unwrap();
    assert_eq!(apps["policy"]["allowedApps"], json!(["com.apple.Notes"]));
    let same = editable().policy.allowed_apps;
    assert_eq!(
        patch(BotSettingsChange::SetApps { bundle_ids: same }, &editable()),
        None
    );
}

#[test]
fn a_change_of_a_limit_keeps_the_others() {
    let mut b = editable();
    b.limits.max_turn_secs = 900;
    b.limits.max_cost_usd_per_day = 2.5;
    let count = BotSettingsChange::MaxActions { count: 80 };
    let want = json!({ "limits": { "maxTurnSecs": 900, "maxActionsPerTurn": 80, "maxCostUsdPerDay": 2.5 } });
    assert_eq!(patch(count, &b), Some(want));
}

#[test]
fn simple_fields_and_engines_go_alone() {
    let b = editable();
    let name = BotSettingsChange::Name {
        value: "Night Ops".into(),
    };
    assert_eq!(patch(name, &b), Some(json!({ "name": "Night Ops" })));
    let mode = BotSettingsChange::Mode {
        mode: BotMode::Supervised,
    };
    assert_eq!(patch(mode, &b), Some(json!({ "mode": "supervised" })));
    let engine = |engine| BotSettingsChange::Engine { engine };
    let xai = BotEngine::native("xai", "grok-4.7", "BOT_XAI_API_KEY");
    let want = json!({ "kind": "native", "vendor": "xai", "model": "grok-4.7", "secretId": "BOT_XAI_API_KEY" });
    assert_eq!(
        patch(engine(xai.clone()), &b),
        Some(json!({ "engine": want }))
    );
    let native = Bot {
        engine: xai.clone(),
        ..b.clone()
    };
    assert_eq!(patch(engine(xai.clone()), &native), None);
    assert!(patch(engine(b.engine), &native).is_some());
    assert_eq!(
        bot_settings_saved(engine(xai), native),
        "Engine set to grok-4.7"
    );
}

#[test]
fn nothing_is_sent_for_a_change_already_there() {
    use BotSettingsChange::*;
    for change in [
        Name {
            value: "Scout".into(),
        },
        Mode {
            mode: BotMode::Auto,
        },
        AddApp {
            bundle_id: "com.apple.Safari".into(),
        },
        RemoveApp {
            bundle_id: "com.apple.Notes".into(),
        },
        MaxTurn { secs: 1800 },
        AutoResume { on: true },
        AddFolder {
            path: "~/Docs/".into(),
        },
    ] {
        assert_eq!(patch(change.clone(), &editable()), None, "{change:?}");
    }
}

#[test]
fn a_folder_under_home_is_written_whole() {
    let path = "~/Pictures/".into();
    let p = patch(BotSettingsChange::AddFolder { path }, &editable()).unwrap();
    assert_eq!(
        p["policy"]["allowedFolders"],
        json!(["/Users/me/Docs", "/Users/me/Pictures"])
    );
    let folder = |p| super::settings::folder(p, "/Users/me");
    assert_eq!((folder("~"), folder("/")), ("/Users/me".into(), "/".into()));
}

#[test]
fn the_confirmation_says_what_was_stored() {
    let mut b = editable();
    b.policy.approval_timeout_secs = 90;
    b.limits.max_turn_secs = 600;
    b.limits.max_cost_usd_per_day = 2.5;
    for (change, text) in [
        (
            BotSettingsChange::ApprovalTimeout { secs: 60 },
            "Approval timeout set to 1.5 min",
        ),
        (
            BotSettingsChange::MaxTurn { secs: 600 },
            "Turn duration set to 10 min",
        ),
        (
            BotSettingsChange::MaxCost { usd: 3.0 },
            "Spending per day set to $2.50",
        ),
    ] {
        assert_eq!(bot_settings_saved(change, b.clone()), text);
    }
    assert_eq!(bot_dollars_text(5.0), "5");
}

#[test]
fn a_number_is_sent_once_and_within_its_range() {
    for (draft, shown, last, max, sent) in [
        ("45", "30", None, 1440, Some(45)),
        ("45", "30", Some(45), 1440, None),
        ("45", "45", Some(45), 1440, None),
        // A value that is not whole is not rewritten when nothing was typed.
        ("2.50", "2.50", None, 1000, None),
        ("1.5", "1.5", None, 1440, None),
        ("3", "2.50", None, 1000, Some(3)),
        ("0", "5", None, 1000, Some(1)),
        ("5000", "5", None, 1000, Some(1000)),
        ("abc", "5", None, 1000, None),
        ("1000", "1000", None, 1000, None),
        ("9999", "1000", None, 1000, None),
    ] {
        assert_eq!(
            bot_number_to_send(draft.into(), shown.into(), last, 1, max),
            sent,
            "{draft}"
        );
    }
}

#[test]
fn the_settings_are_in_four_sections() {
    let extras = |channels, reachable, schedules| BotSettingsExtras {
        channels,
        reachable,
        schedules,
    };
    let value = |b: &Bot, e: BotSettingsExtras, item| {
        let sections = bot_settings_sections(b.clone(), None, e);
        let mut rows = sections.into_iter().flat_map(|s| s.rows);
        rows.find(|r| r.item == item).unwrap().value
    };
    let none = || extras(None, None, None);
    let sections = bot_settings_sections(editable(), None, none());
    let titles: Vec<_> = sections.iter().map(|s| s.title.as_str()).collect();
    assert_eq!(
        titles,
        [
            "What it can do",
            "When it speaks first",
            "Who it is",
            "Where it lives"
        ]
    );
    use BotSettingsItem::*;
    let items: Vec<_> = sections
        .iter()
        .flat_map(|s| s.rows.iter().map(|r| r.item))
        .collect();
    assert_eq!(
        items,
        [
            Autonomy, CanUse, Limits, ChecksIn, Schedules, Engine, Persona, Memory, Channels, Team,
            Workspace
        ]
    );
    let mut b = editable();
    assert_eq!(
        value(&b, none(), Limits).as_deref(),
        Some("30 min · 300 actions")
    );
    b.limits.max_turn_secs = 5400;
    b.limits.max_actions_per_turn = 1;
    assert_eq!(
        value(&b, none(), Limits).as_deref(),
        Some("1 h 30 min · 1 action")
    );
    assert_eq!(
        [45, 3600].map(super::settings::seconds_text),
        ["45 s", "1 h"]
    );
    for item in [Schedules, Team, Channels] {
        assert_eq!(value(&b, none(), item), None);
    }
    let team = |n| value(&b, extras(None, Some(n), None), Team).unwrap();
    assert_eq!([0, 1, 3].map(team), ["Alone", "1 bot", "3 bots"]);
    let schedules = |n| value(&b, extras(None, None, Some(n)), Schedules).unwrap();
    assert_eq!([0, 2].map(schedules), ["None", "2"]);
    let off = extras(Some(BotChannels::default()), None, None);
    assert_eq!(value(&b, off, Channels).as_deref(), Some("Off"));
    let persona = |text: &str| {
        value(
            &Bot {
                persona: text.into(),
                ..editable()
            },
            none(),
            Persona,
        )
        .unwrap()
    };
    assert_eq!(
        (persona(""), persona("  Careful\nsecond line")),
        ("Default".into(), "Careful".into())
    );
    assert_eq!(persona(&"a".repeat(40)).chars().count(), 28);
    assert_eq!(value(&b, none(), Workspace).as_deref(), Some("This Mac"));
    b.workspace.kind = "vm".into();
    assert_eq!(value(&b, none(), Workspace).as_deref(), Some("Virtual Mac"));
}

// ---- Engines ----

fn vendors() -> Vec<NativeVendor> {
    let json = json!([
        { "vendor": "anthropic", "label": "Anthropic", "models": ["claude-opus-5-5", "claude-sonnet-5"],
          "defaultModel": "claude-opus-5-5", "secretId": "BOT_ANTHROPIC_API_KEY", "hasKey": true },
        { "vendor": 7 },
        { "vendor": "xai", "label": "xAI Grok", "models": ["grok-4.7", "grok-4.7-mini"],
          "defaultModel": "grok-4.7", "secretId": "BOT_XAI_API_KEY", "hasKey": false }]);
    native_vendors(json.to_string()).unwrap()
}

fn draft(vendor: &str, model: &str, secret: &str) -> NativeEngineDraft {
    NativeEngineDraft {
        vendor: vendor.into(),
        model: model.into(),
        secret_id: secret.into(),
    }
}

#[test]
fn another_vendor_brings_its_model_and_its_key() {
    let select = |d, v: &str| select_native_vendor(d, v.into(), vendors());
    let xai = draft("xai", "grok-4.7", "BOT_XAI_API_KEY");
    assert_eq!(
        select(
            draft("anthropic", "claude-sonnet-5", "BOT_ANTHROPIC_API_KEY"),
            "xai"
        ),
        xai
    );
    assert_eq!(
        select(draft("anthropic", "claude-opus-5-5", "BOT_MY_KEY"), "xai"),
        xai
    );
    let own = draft("xai", "grok-4.7-mini", "BOT_MY_XAI_KEY");
    assert_eq!(select(own.clone(), "xai"), own);
    assert_eq!(select(own.clone(), "mistral"), own);
}

#[test]
fn a_draft_starts_with_a_vendor_that_has_a_key() {
    let first = |v| native_engine_draft(BotEngine::provider("claude", "opus"), v).map(|d| d.vendor);
    assert_eq!(first(vendors()).as_deref(), Some("anthropic"));
    let mut none = vendors();
    none.reverse();
    none.iter_mut().for_each(|v| v.has_key = false);
    assert_eq!(first(none).as_deref(), Some("xai"));
    assert_eq!(first(vec![]), None);
    let stored = BotEngine::native("xai", "grok-3", "BOT_XAI_API_KEY");
    let d = native_engine_draft(stored, vendors()).unwrap();
    assert_eq!(d, draft("xai", "grok-3", "BOT_XAI_API_KEY"));
    assert_eq!(
        native_model_options(d, vendors()),
        ["grok-4.7", "grok-4.7-mini", "grok-3"]
    );
    let known = draft("xai", "grok-4.7", "BOT_XAI_API_KEY");
    assert_eq!(
        native_model_options(known, vendors()),
        ["grok-4.7", "grok-4.7-mini"]
    );
}

#[test]
fn key_fields_and_warnings() {
    let hint = |has| native_key_hint(has, "the Mac".into(), "xAI Grok".into());
    assert_eq!(
        (hint(true), hint(false)),
        ("Saved on the Mac".into(), "Paste your xAI Grok key".into())
    );
    for ok in ["", "xai-abc123", "  xai-abc123\n"] {
        assert_eq!(native_key_problem(ok.into()), None);
    }
    for bad in [
        "https://vault.example/key",
        "op://Private/xai/key",
        "op:item",
        "  op:item",
        "\n op://x ",
    ] {
        assert!(native_key_problem(bad.into()).is_some(), "{bad}");
    }
    for low in [0.0, -1.0, 0.004, f64::NAN] {
        assert!(bot_cost_limit_warning(low).is_some());
    }
    assert!(bot_cost_limit_warning(0.01).is_none() && bot_cost_limit_warning(5.0).is_none());
}

#[test]
fn the_cost_of_the_day() {
    let line = |s: &str| bot_day_cost(s.into()).unwrap().line;
    let head = r#""day":"2026-12-15","limitUsd":5.0,"inputTokens":0,"outputTokens":0,"requests":1"#;
    assert_eq!(
        line(&format!(r#"{{{head},"usd":1.234}}"#)),
        "1.23 $ of 5.00 $ today"
    );
    assert_eq!(
        line(&format!(
            r#"{{{head},"usd":null,"error":"Today's spend could not be read"}}"#
        )),
        "Today's spend could not be read (limit 5.00 $)"
    );
    assert!(bot_day_cost("not json".into()).is_none());
}

#[test]
fn the_engine_in_a_line() {
    let claude = BotProviderName {
        instance_id: "claude".into(),
        label: "Claude".into(),
        models: vec![],
    };
    let line = |e, p| bot_engine_summary(e, p, vec![]);
    assert_eq!(
        line(BotEngine::provider("claude", "opus"), vec![claude]).as_deref(),
        Some("Claude · opus")
    );
    let grok = BotEngine::native("xai", "grok", "K");
    assert_eq!(line(grok, vec![]).as_deref(), Some("xAI · grok"));
    assert_eq!(line(BotEngine::default(), vec![]), None);
}
