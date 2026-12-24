use super::team::is_team_bot_id;
use super::*;
use crate::logic::plan::CallPlan;
use crate::request::RequestMethod::{self, *};

fn api_error(status: u16, message: &str, code: Option<&str>) -> BotApiError {
    BotApiError {
        status,
        message: message.into(),
        code: code.map(Into::into),
    }
}

fn line(plan: &CallPlan) -> (RequestMethod, &str) {
    (plan.method, plan.path.as_str())
}

const TOKEN: &str = "The daemon asks for its API token for this change. Make it from the Fondation app on the Mac that runs the daemon, or through Fondation Connect.";

// ---- Refusals ----

#[test]
fn a_code_decides_before_the_text() {
    use NativeRefusal::*;
    let typed = |status, message: &str, code: Option<&str>| {
        bot_error_view(api_error(status, message, code), true).refusal
    };
    for (status, message, want) in [
        (
            400,
            "Invalid secretId: the Anthropic key must be stored",
            Some(InvalidSecretId),
        ),
        (400, "invalid_secret_id: the xAI key", Some(InvalidSecretId)),
        (
            400,
            "model_vendor_mismatch: not one of the models",
            Some(ModelVendorMismatch),
        ),
        (
            400,
            "The key must be one line of printable characters, without spaces",
            Some(BadKey),
        ),
        (400, r#"The body must be {"key": "..."}"#, Some(BadKey)),
        (404, "Unknown vendor", Some(UnknownVendor)),
        (503, "The vault is not ready yet", Some(VaultNotReady)),
        (400, "Engine not available yet", Some(EngineUnavailable)),
        (
            401,
            "This bot action needs the Fondation API token (Authorization: Bearer), even on this Mac.",
            Some(LocalTokenRequired),
        ),
        (400, "Name must be 1 to 64 characters", None),
        (500, "Internal error", None),
    ] {
        assert_eq!(typed(status, message, None), want, "{message}");
        let shown = bot_error_view(api_error(status, message, None), true).message;
        assert_eq!(
            shown,
            want.map_or(message.to_string(), NativeRefusal::message)
        );
    }
    assert_eq!(
        typed(400, "the model has no price", Some("unpriced_model")),
        Some(UnpricedModel)
    );
    assert_eq!(
        typed(503, "x", Some("vault_unavailable")),
        Some(VaultNotReady)
    );
    assert_eq!(typed(404, "Unknown vendor", Some("not_found")), None);
    assert_eq!(
        typed(503, "Engine not available yet", Some("a_code_from_later")),
        None
    );
}

#[test]
fn a_refusal_goes_under_its_field_when_it_is_drawn() {
    let field = |code: &str, native| bot_error_view(api_error(400, "x", Some(code)), native).field;
    assert_eq!(
        field("model_vendor_mismatch", true),
        Some(NativeField::Model)
    );
    assert_eq!(field("model_vendor_mismatch", false), None);
    assert_eq!(field("invalid_secret_id", true), Some(NativeField::Key));
    assert_eq!(field("invalid_secret_id", false), None);
    for native in [true, false] {
        assert_eq!(
            field("engine_unavailable", native),
            Some(NativeField::Engine)
        );
        for other in [
            "local_token_required",
            "operate_required",
            "conflict",
            "key_transport_refused",
        ] {
            assert_eq!(field(other, native), None);
        }
    }
}

#[test]
fn a_typed_key_stays_only_when_nobody_answered() {
    let keeps = |status, code| keeps_native_key(api_error(status, "x", code));
    assert!(keeps(0, None));
    for gateway in [502, 503, 504] {
        assert!(keeps(gateway, None) && !keeps(gateway, Some("internal")));
    }
    assert!(!keeps(400, None) && !keeps(500, None) && !keeps(401, Some("local_token_required")));
}

#[test]
fn every_bot_error_has_a_text() {
    let e = |status, b: &str| bot_api_error(status, b.into());
    assert_eq!(e(204, ""), None);
    assert_eq!(
        e(0, "timeout").unwrap().message,
        "Could not reach the daemon"
    );
    let refused = e(400, r#"{"error":"Pick one","code":"unpriced_model"}"#).unwrap();
    assert_eq!(refused, api_error(400, "Pick one", Some("unpriced_model")));
}

// ---- Secrets ----

#[test]
fn a_key_travels_only_on_the_device_or_through_connect() {
    let path = |url: &str| bot_secret_path(url.into(), false);
    for ok in [
        "http://127.0.0.1:7433",
        "http://localhost:7433",
        "http://[::1]:7433",
        "https://127.0.0.1:7433",
    ] {
        assert_eq!(path(ok), BotSecretPath::Protected, "{ok}");
    }
    for no in [
        "http://mac.local:7433",
        "http://192.168.1.20:7433",
        "http://example.com",
        "https://mac.example.ts.net",
        "http://127.0.0.1.example.com:7433",
        "http://evil.example\\@127.0.0.1/",
        "ws://127.0.0.1:7433",
    ] {
        assert_eq!(path(no), BotSecretPath::Exposed, "{no}");
    }
    assert_eq!(
        bot_secret_path("http://mac.local".into(), true),
        BotSecretPath::Protected
    );
    let call = |vendor: &str, key: Option<&str>, path| match native_key_call(
        vendor.into(),
        key.map(Into::into),
        path,
    ) {
        BotSecretCall::Send { plan } => Ok(plan),
        BotSecretCall::Refused { error } => Err(error.code.unwrap()),
    };
    let sent = call(
        "anthropic",
        Some("  sk-ant-secret\n"),
        BotSecretPath::Protected,
    )
    .unwrap();
    assert_eq!(line(&sent), (Put, "/api/bots/native/keys/anthropic"));
    assert_eq!(body(&sent), json!({ "key": "sk-ant-secret" }));
    assert!(!format!("{sent:?}").contains("sk-ant"), "never in a log");
    let gone = call("xai", None, BotSecretPath::Protected).unwrap();
    assert_eq!(
        (line(&gone), gone.body.as_ref()),
        ((Delete, "/api/bots/native/keys/xai"), None)
    );
    assert_eq!(
        call("xai", Some("  \n"), BotSecretPath::Protected).unwrap_err(),
        "bad_key"
    );
    assert_eq!(
        call("../x", Some("k"), BotSecretPath::Protected).unwrap_err(),
        "unknown_vendor"
    );
    assert_eq!(
        call("xai", Some("k"), BotSecretPath::Exposed).unwrap_err(),
        "key_transport_refused"
    );
}

// ---- Routes ----

#[test]
fn proactive_routes() {
    let id = || "bot_a".to_string();
    let today = bot_plan(BotCall::Today { id: id() });
    assert_eq!(line(&today), (Get, "/api/bots/bot_a/today"));
    let settings =
        bot_proactive_settings(r#"{"enabled":true,"heartbeatMinutes":20}"#.into()).unwrap();
    let settings = bot_proactive_settings_json(settings);
    let save = bot_plan(BotCall::SaveProactiveSettings { id: id(), settings });
    assert_eq!(
        (line(&save), &body(&save)["heartbeatMinutes"]),
        ((Put, "/api/bots/bot_a/proactive"), &json!(20))
    );
    let snooze = bot_plan(BotCall::LoopAction {
        id: id(),
        loop_id: "loop_1".into(),
        action: BotLoopAction::Snooze { until_ms: Some(42) },
    });
    assert_eq!(line(&snooze), (Post, "/api/bots/bot_a/loops/loop_1/snooze"));
    assert_eq!(body(&snooze), json!({ "until": 42 }));
    let dismiss = bot_plan(BotCall::DismissSuggestion {
        id: id(),
        suggestion_id: "sug_1".into(),
    });
    assert_eq!(
        line(&dismiss),
        (Post, "/api/bots/bot_a/memory/suggestions/sug_1/dismiss")
    );
    let accept = bot_file_path(
        id(),
        BotFile::AcceptSuggestion {
            suggestion_id: "sug_1".into(),
        },
    );
    assert_eq!(accept, "/api/bots/bot_a/memory/suggestions/sug_1/accept");
    assert_eq!(
        line(&bot_plan(BotCall::Cost { id: id() })),
        (Get, "/api/bots/bot_a/cost")
    );
    assert_eq!(
        line(&bot_plan(BotCall::Vendors)),
        (Get, "/api/bots/native/vendors")
    );
    let patch = bot_plan(BotCall::Update {
        id: id(),
        patch: r#"{"name":"x"}"#.into(),
    });
    assert_eq!(
        (line(&patch), body(&patch)),
        ((Patch, "/api/bots/bot_a"), json!({ "name": "x" }))
    );
    let save = bot_plan(BotCall::SaveTeam {
        id: id(),
        reachable: vec!["bot_b".into()],
    });
    assert_eq!(
        (line(&save), body(&save)),
        (
            (Put, "/api/bots/bot_a/team"),
            json!({ "reachable": ["bot_b"] })
        )
    );
    let room = bot_plan(BotCall::SaveRoom {
        enabled: true,
        members: vec!["bot_a".into()],
    });
    assert_eq!(line(&room), (Put, "/api/bots/room"));
    assert_eq!(
        body(&room),
        json!({ "enabled": true, "members": ["bot_a"] })
    );
}

#[test]
fn a_memory_file_is_never_overwritten_blindly() {
    let saved = |status, b: &str, etag: Option<&str>| {
        bot_file_saved(status, b.into(), etag.map(Into::into))
    };
    let etag = |e: Option<&str>| BotFileSave::Saved {
        etag: e.map(Into::into),
    };
    let failed = |m: &str| BotFileSave::Failed { message: m.into() };
    assert_eq!(saved(200, "", Some("\"v2\"")), etag(Some("\"v2\"")));
    assert_eq!(
        saved(200, r#"{"etag":"\"abc\""}"#, None),
        etag(Some("\"abc\""))
    );
    assert_eq!(saved(204, "", Some("")), etag(None));
    assert_eq!(
        saved(409, r#"{"error":"MEMORY.md changed"}"#, None),
        BotFileSave::Conflict
    );
    assert_eq!(saved(412, "", None), BotFileSave::Conflict);
    assert_eq!(
        saved(500, r#"{"error":"disk full"}"#, None),
        failed("disk full")
    );
    assert_eq!(saved(0, "", None), failed("Could not reach the daemon"));
    let text = "# Memory\n\n- Receipts go to ~/Documents/Receipts, one folder per month.\n- Alex prefers short replies in Mail, signed \"Q\".\n- Never archive mail from the bank.\n";
    assert_eq!(
        bot_file_etag(text.into()),
        "\"a7a283964859ea9ea8e9cfa878dbd08dae0762de80a23423289606267b47150b\""
    );
    assert_eq!(
        bot_file_etag(String::new()),
        "\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\""
    );
}

#[test]
fn only_the_capture_of_a_card_is_fetched() {
    let path = |p: &str| bot_preview_path(p.into());
    let ok = "/api/bots/bot_a/cards/botreq-1/preview";
    assert_eq!(
        (path(ok).as_deref(), path(&ok[1..]).as_deref()),
        (Some(ok), Some(ok))
    );
    for no in [
        "/api/bots/bot_a/memory",
        "/api/bots/../cards/x/preview",
        "/api/bots/a/cards/b/preview?x=1",
        "https://evil.example/api/bots/a/cards/b/preview",
    ] {
        assert_eq!(path(no), None, "{no}");
    }
    let ring = bot_preview_ring(vec![0.5, 0.25, 0.1, 0.1], 1280.0, 800.0).unwrap();
    assert_eq!(
        (ring.x, ring.y, ring.width, ring.height),
        (640.0, 200.0, 128.0, 80.0)
    );
    assert_eq!(bot_preview_ring(vec![0.5, 0.25], 1280.0, 800.0), None);
    use BotPreviewStep::*;
    for (attempt, status, drawn, step) in [
        (0, 200, true, Show),
        (0, 404, false, Hide),
        (0, 0, false, Retry { after_ms: 600 }),
        (1, 503, false, Retry { after_ms: 1200 }),
        (2, 200, false, Unavailable),
    ] {
        assert_eq!(bot_preview_step(attempt, status, drawn), step);
    }
}

// ---- Channels ----

const SECRET: &str = "123456789:AAbbccddeeffgghhiijjkkllmmnnoopp_-12";

fn view(status: u16, b: &str) -> Result<BotChannels, BotChannelError> {
    match bot_channels_answer(status, b.into()) {
        BotChannelsAnswer::View { channels } => Ok(channels),
        BotChannelsAnswer::Failed { error } => Err(error),
    }
}

fn status(health: &str, code: Option<&str>, error: Option<&str>) -> BotChannelStatus {
    BotChannelStatus {
        health: health.into(),
        last_error: error.map(Into::into),
        last_error_code: code.map(Into::into),
        ignored_unknown: 0,
        unsupported: 0,
        last_message_ms: None,
    }
}

#[test]
fn the_view_of_the_channels() {
    let v = view(200, r#"{"telegram":{"enabled":true,"hasToken":true,"botUsername":"ops_bot","allowedUserIds":[4503599627370495],"status":{"health":"connected","lastError":null,"ignoredUnknown":3,"unsupported":0,"lastMessageMs":1765790000000},"recentUnknown":[{"id":"999","name":"Bob"}]},"imessage":null}"#).unwrap();
    let t = v.telegram.unwrap();
    assert_eq!(
        (t.allowed_user_ids[0], t.status.ignored_unknown),
        (4503599627370495, 3)
    );
    assert_eq!(
        (t.username.as_deref(), t.recent_unknown[0].name.as_str()),
        (Some("ops_bot"), "Bob")
    );
    assert_eq!(
        (t.status.last_message_ms, v.imessage),
        (Some(1765790000000), None)
    );
    let v = view(200, r#"{"telegram":null,"imessage":{"enabled":false,"allowedHandles":["+33612345678","a@b.fr"],"status":{"health":"disabled","lastError":null,"ignoredUnknown":0,"unsupported":2,"lastMessageMs":null}}}"#).unwrap();
    assert_eq!(
        v.imessage.unwrap().allowed_handles,
        ["+33612345678", "a@b.fr"]
    );
    assert_eq!(
        view(200, "nope").unwrap_err().message,
        "Unexpected answer from the Mac."
    );
}

#[test]
fn channel_errors_follow_the_code() {
    let e = |status, b: &str| bot_channel_error(status, b.into()).unwrap();
    let taken = e(
        409,
        r#"{"error":"This token is used by another bot (Ops).","code":"telegram_token_in_use"}"#,
    );
    assert_eq!(
        (taken.kind, taken.message.as_str()),
        (
            BotChannelRefusal::Refused,
            "This token is used by another bot (Ops)."
        )
    );
    let token = e(401, r#"{"error":"anything","code":"local_token_required"}"#);
    assert_eq!(
        (token.kind, token.message.as_str()),
        (BotChannelRefusal::LocalTokenRequired, TOKEN)
    );
    assert_eq!(
        e(401, r#"{"error":"needs the token"}"#).kind,
        BotChannelRefusal::Refused
    );
    for (status, b) in [
        (0, ""),
        (502, ""),
        (503, "<html>Service Unavailable</html>"),
        (504, ""),
    ] {
        let none = e(status, b);
        assert_eq!(
            (none.kind, none.message.as_str(), none.code),
            (
                BotChannelRefusal::NoAnswer,
                "Could not reach the Mac.",
                None
            )
        );
    }
    assert_eq!(
        e(502, r#"{"error":"x","code":"channel_failed"}"#).kind,
        BotChannelRefusal::Refused
    );
    assert_eq!(
        e(404, "").message,
        "Fondation on the Mac has no bot channels yet. Update it."
    );
    assert_eq!(
        e(400, "<html>123456789:secret</html>").message,
        "The Mac refused the request (400)."
    );
    let echoed = e(
        400,
        &format!(r#"{{"error":"bad {SECRET}","code":"bad_telegram_token"}}"#),
    );
    assert!(!format!("{echoed:?}").contains("AAbbcc"));
}

fn channel(call: BotChannelCall, path: BotSecretPath) -> Result<CallPlan, BotChannelError> {
    match bot_channel_plan("bot_a".into(), call, path) {
        BotChannelPlan::Send { plan } => Ok(plan),
        BotChannelPlan::Refused { error } => Err(error),
    }
}

#[test]
fn channel_calls() {
    let telegram = |token: Option<&str>, path| {
        let call = BotChannelCall::SaveTelegram {
            enabled: true,
            token: token.map(Into::into),
            allowed_user_ids: vec![4503599627370495, 7],
        };
        channel(call, path)
    };
    let safe = BotSecretPath::Protected;
    let spaced = format!("  {SECRET}\n");
    let sent = telegram(Some(&spaced), safe).unwrap();
    assert_eq!(line(&sent), (Put, "/api/bots/bot_a/channels/telegram"));
    assert_eq!(
        body(&sent),
        json!({ "enabled": true, "token": SECRET, "allowedUserIds": [4503599627370495i64, 7] })
    );
    for blank in [None, Some(""), Some("  \n")] {
        assert_eq!(body(&telegram(blank, safe).unwrap()).get("token"), None);
    }
    let refused = telegram(Some(SECRET), BotSecretPath::Exposed).unwrap_err();
    assert_eq!(
        (refused.kind, refused.code),
        (BotChannelRefusal::PathRefused, None)
    );
    assert!(telegram(None, BotSecretPath::Exposed).is_ok());
    let test = |c: &str, to: Option<&str>| {
        channel(
            BotChannelCall::Test {
                channel: c.into(),
                to: to.map(Into::into),
            },
            safe,
        )
    };
    let sent = test("telegram", Some("7")).unwrap();
    assert_eq!(
        (line(&sent), body(&sent)),
        (
            (Post, "/api/bots/bot_a/channels/telegram/test"),
            json!({ "to": "7" })
        )
    );
    assert_eq!(test("imessage", None).unwrap().body, None);
    assert_eq!(
        test("../../x", None).unwrap_err().code.as_deref(),
        Some("not_found")
    );
    let off = channel(
        BotChannelCall::Disable {
            channel: "imessage".into(),
        },
        safe,
    )
    .unwrap();
    assert_eq!(line(&off), (Delete, "/api/bots/bot_a/channels/imessage"));
    let bad = bot_channel_plan("../x".into(), BotChannelCall::Read, safe);
    assert!(
        matches!(bad, BotChannelPlan::Refused { error } if error.code.as_deref() == Some("invalid_bot_id"))
    );
}

#[test]
fn the_health_of_a_channel_in_words() {
    let of = |s: BotChannelStatus, enabled| {
        let h = bot_channel_header(Some(s), enabled);
        (h.line, h.is_error)
    };
    let is = |s: &str, e| (s.to_string(), e);
    assert_eq!(of(status("disabled", None, None), false), is("Off", false));
    assert_eq!(
        of(status("connecting", None, None), true),
        is("Connecting…", false)
    );
    assert_eq!(
        of(status("connected", None, None), true),
        is("Connected", false)
    );
    assert_eq!(of(status("connected", None, None), false), is("Off", false));
    let text = "Telegram refused this token.";
    for enabled in [true, false] {
        assert_eq!(
            of(status("error", None, Some(text)), enabled),
            is(text, true)
        );
    }
    let connected = |code, error| of(status("connected", code, Some(error)), true);
    assert_eq!(
        connected(None, "Too late."),
        is("Connected. Last reply not sent: Too late.", true)
    );
    assert_eq!(
        connected(Some("history_changed"), "History changed."),
        is("Connected. History changed.", false)
    );
    assert_eq!(
        connected(Some("channel_failed"), "Not saved."),
        is("Connected. Not saved.", true)
    );
    let badge = |s: Option<BotChannelStatus>, enabled| {
        let h = bot_channel_header(s, enabled);
        (h.badge, h.tone)
    };
    assert_eq!(
        badge(None, false),
        ("Not set up".into(), BotChannelTone::Off)
    );
    assert_eq!(
        badge(Some(status("error", None, None)), true),
        ("Stopped".into(), BotChannelTone::Error)
    );
    assert_eq!(
        badge(Some(status("connected", None, None)), true).1,
        BotChannelTone::Connected
    );
    assert_eq!(
        badge(Some(status("connecting", None, None)), true).1,
        BotChannelTone::Pending
    );
    let ignored = |n| {
        let s = BotChannelStatus {
            ignored_unknown: n,
            ..status("connected", None, None)
        };
        bot_channel_header(Some(s), true).ignored
    };
    assert_eq!(
        ignored(3).as_deref(),
        Some("3 messages from unknown senders")
    );
    assert_eq!(
        ignored(1).as_deref(),
        Some("1 message from an unknown sender")
    );
    assert_eq!(ignored(0), None);
}

fn telegram(allowed: &[i64], status: BotChannelStatus, unknown: &[(&str, &str)]) -> BotTelegram {
    BotTelegram {
        enabled: true,
        has_token: true,
        username: None,
        allowed_user_ids: allowed.into(),
        status,
        recent_unknown: unknown
            .iter()
            .map(|(id, name)| BotUnknownSender {
                id: (*id).into(),
                name: (*name).into(),
            })
            .collect(),
    }
}

fn states(g: &BotChannelGuide) -> Vec<BotGuideStepState> {
    g.steps.iter().map(|s| s.state).collect()
}

#[test]
fn the_telegram_guide_checks_itself() {
    use BotGuideStepState::*;
    let none = bot_telegram_guide(None);
    assert_eq!(states(&none), [Todo; 3]);
    assert_eq!(
        none.steps[0].link.as_deref(),
        Some("https://t.me/BotFather")
    );
    let connected = || status("connected", None, None);
    let mut t = telegram(&[42], connected(), &[("42", "Alex"), ("7", "Eve")]);
    t.username = some("ops_bot");
    let g = bot_telegram_guide(Some(t));
    assert_eq!(states(&g), [Done; 3]);
    assert_eq!(
        (g.steps[1].detail.as_deref(), g.steps[2].detail.as_deref()),
        (Some("@ops_bot"), Some("Alex"))
    );
    assert_eq!(g.steps[2].link.as_deref(), Some("https://t.me/ops_bot"));
    assert_eq!(
        (g.people[0].name.as_str(), g.people[0].subtitle.as_deref()),
        ("Alex", Some("42"))
    );
    assert_eq!((g.waiting.len(), g.waiting[0].id.as_str()), (1, "7"));
    let g = bot_telegram_guide(Some(telegram(
        &[],
        status("disabled", None, None),
        &[("7", "Eve")],
    )));
    assert_eq!(
        (g.steps[2].state, g.steps[2].detail.as_deref()),
        (NeedsAction, Some("1 person wrote: allow below"))
    );
    let refused = status("error", Some("token_refused"), Some("Unauthorized"));
    assert_eq!(
        bot_telegram_guide(Some(telegram(&[], refused, &[]))).steps[1].state,
        NeedsAction
    );
    let g = bot_telegram_guide(Some(telegram(&[99], connected(), &[])));
    assert_eq!(
        (g.people[0].name.as_str(), &g.people[0].subtitle),
        ("99", &None)
    );
}

#[test]
fn the_imessage_guide_follows_the_codes() {
    use BotGuideStepState::*;
    let guide = |handle: &str, status| {
        let i = BotImessage {
            enabled: true,
            allowed_handles: vec![handle.into()],
            status,
        };
        bot_imessage_guide(Some(i))
    };
    assert_eq!(states(&bot_imessage_guide(None)), [Todo; 4]);
    let g = guide(
        "+33600000000",
        status("error", Some("full_disk_access"), Some("No access")),
    );
    assert_eq!((g.steps[1].state, g.steps[3].state), (NeedsAction, Done));
    assert_eq!(g.steps[3].detail.as_deref(), Some("+33600000000"));
    let running = status("connected", None, None);
    assert_eq!(
        states(&guide("a@b.c", running.clone())),
        [Done, Done, Todo, Done]
    );
    let replied = BotChannelStatus {
        last_message_ms: Some(5),
        ..running
    };
    assert_eq!(states(&guide("a@b.c", replied.clone())), [Done; 4]);
    let code = some("automation_messages");
    let blocked = BotChannelStatus {
        last_error_code: code,
        last_error: some("x"),
        ..replied
    };
    assert_eq!(guide("a@b.c", blocked).steps[2].state, NeedsAction);
}

// ---- Team ----

const ROOM: &str = "thr_019b2a6f3c1e7d40a8e2b5c9d0f1a2b3";

#[test]
fn ids_of_a_team() {
    for ok in ["bot_a", "bot_A-9_z", &format!("bot_{}", "x".repeat(64))] {
        assert!(is_team_bot_id(ok.into()));
    }
    for no in [
        "bot_",
        "a",
        "bot_../x",
        "bot_é",
        &format!("bot_{}", "x".repeat(65)),
    ] {
        assert!(!is_team_bot_id(no.into()));
    }
    assert_eq!(
        bot_team(r#"{"reachable":["bot_b"]}"#.into()),
        Some(vec!["bot_b".into()])
    );
}

#[test]
fn an_old_read_never_replaces_the_room() {
    let on = json!({ "enabled": true, "threadId": ROOM, "members": ["bot_a"] }).to_string();
    let off = json!({ "enabled": false, "threadId": null, "members": [] }).to_string();
    let mac = || "mac".to_string();
    let s = BotRoomState::new();
    let started = s.begin_read();
    assert!(s.written(on.clone(), mac()));
    s.read(200, off.clone(), mac(), started);
    s.read(404, String::new(), mac(), started);
    assert!(s.is_room(some(ROOM)) && !s.is_room(None) && !s.is_room(some("thr_2")));
    let (first, second) = (s.begin_read(), s.begin_read());
    s.read(200, on.clone(), mac(), second);
    s.read(200, off, mac(), first);
    assert!(s.room().unwrap().enabled);
    // A failure keeps the room of the same machine, and forgets the one of another.
    s.read(500, String::new(), mac(), s.begin_read());
    assert!(s.is_room(some(ROOM)));
    s.read(500, String::new(), "other".into(), s.begin_read());
    assert_eq!(s.room(), None);
    // The room is off: its thread is still the room.
    let kept = json!({ "enabled": false, "threadId": ROOM, "members": [] }).to_string();
    s.read(200, kept, mac(), s.begin_read());
    assert!(s.is_room(some(ROOM)));
    s.read(404, String::new(), mac(), s.begin_read());
    assert_eq!(s.room(), None);
}

#[test]
fn team_refusals() {
    for (status, b, text) in [
        (0, "", "Could not reach the Mac."),
        (401, r#"{"error":"x","code":"local_token_required"}"#, TOKEN),
        (
            403,
            r#"{"error":"x","code":"operate_required"}"#,
            "This connection cannot change bots.",
        ),
        (
            404,
            r#"{"error":"x","code":"not_found"}"#,
            "This bot no longer exists.",
        ),
        (
            400,
            r#"{"error":"At most 256 bots","code":"bad_request"}"#,
            "At most 256 bots",
        ),
        (
            409,
            r#"{"error":"x","code":"room_read_only"}"#,
            "The team room is read-only. Write to a bot in its own thread.",
        ),
        (
            404,
            "",
            "This Mac runs an older Fondation without bot teams. Update Fondation.",
        ),
        (
            502,
            "<html>echo</html>",
            "The Mac refused the change (502).",
        ),
    ] {
        assert_eq!(
            bot_team_error_text(bot_api_error(status, b.into()).unwrap()),
            text
        );
    }
}

// ---- Virtual machines ----

fn vm(extra: Value) -> BotVm {
    let mut o = json!({ "id": "vm_1", "name": "Work VM", "cpuCount": 4, "memoryBytes": 8589934592u64,
        "diskBytes": 85899345920u64, "installed": true, "guestConnected": false, "guestReady": false,
        "guestOutdated": false });
    o.as_object_mut()
        .unwrap()
        .extend(extra.as_object().unwrap().clone());
    bot_vm(o.to_string()).unwrap()
}

#[test]
fn a_virtual_machine_says_its_state() {
    for (extra, text) in [
        (json!({ "state": "created" }), "Created"),
        (
            json!({ "state": "downloading", "progress": 0.42 }),
            "Downloading macOS 42%",
        ),
        (json!({ "state": "downloading" }), "Downloading macOS"),
        (
            json!({ "state": "installing", "progress": 0.29 }),
            "Installing macOS 29%",
        ),
        (
            json!({ "state": "installing", "progress": 1.5 }),
            "Installing macOS 100%",
        ),
        (json!({ "state": "stopped" }), "Stopped"),
        (json!({ "state": "starting" }), "Starting"),
        (
            json!({ "state": "running", "guestConnected": true }),
            "Running",
        ),
        (
            json!({ "state": "running" }),
            "Running, guest not connected",
        ),
        (json!({ "state": "stopping" }), "Stopping"),
        (
            json!({ "state": "failed", "error": "disk full" }),
            "Failed: disk full",
        ),
        (json!({ "state": "failed" }), "Failed"),
        (json!({ "state": "Running" }), "Unknown state"),
    ] {
        let v = vm(extra.clone());
        assert_eq!(v.status_text, text);
        assert_eq!(v.allows_actions, text != "Unknown state");
    }
    assert!(vm(json!({ "state": "running", "guestConnected": true })).needs_setup);
    assert!(
        !vm(json!({ "state": "running", "guestConnected": true, "guestReady": true })).needs_setup
    );
    assert!(!vm(json!({ "state": "created", "installed": false })).needs_setup);
    assert_eq!(bot_vms(r#"[{"id":"vm_bad"},42]"#.into()), []);
}

#[test]
fn the_sizes_a_mac_can_give() {
    let host = |memory_gb: u64, disk_gb: u64| {
        let o = json!({ "supported": true, "maxCpu": 8, "maxMemoryBytes": memory_gb << 30,
            "defaultCpu": 4, "defaultMemoryBytes": 8u64 << 30, "defaultDiskBytes": 80u64 << 30,
            "minDiskBytes": disk_gb << 30 });
        bot_vm_host(o.to_string()).unwrap()
    };
    assert_eq!(host(16, 64).memory_choices_gb, [4, 6, 8, 10, 12, 14, 16]);
    assert_eq!(host(9, 64).memory_choices_gb, [4, 6, 8]);
    assert_eq!(host(3, 64).memory_choices_gb, [0u32; 0]);
    assert_eq!(host(16, 64).disk_choices_gb, [64, 80, 128, 256]);
    assert_eq!(host(16, 80).disk_choices_gb, [80, 128, 256]);
    assert_eq!(host(16, 100).disk_choices_gb, [100, 128, 256]);
    assert_eq!(host(16, 64).default_name, "Bot VM");
}

#[test]
fn calls_of_the_virtual_machines() {
    let id = || "vm_0f6c2d1e".to_string();
    let plan = |c| bot_vm_plan(c).unwrap();
    let create = plan(BotVmCall::Create {
        name: "Work VM".into(),
        cpu_count: 4,
        memory_bytes: 8 << 30,
        disk_bytes: 80 << 30,
    });
    assert_eq!(line(&create), (Post, "/api/bots/vms"));
    assert_eq!(
        body(&create),
        json!({ "name": "Work VM", "cpuCount": 4, "memoryBytes": 8u64 << 30, "diskBytes": 80u64 << 30 })
    );
    let update = plan(BotVmCall::Update {
        id: id(),
        name: some("Renamed"),
        cpu_count: None,
        memory_bytes: Some(12 << 30),
    });
    assert_eq!(line(&update), (Patch, "/api/bots/vms/vm_0f6c2d1e"));
    assert_eq!(
        body(&update),
        json!({ "name": "Renamed", "memoryBytes": 12u64 << 30 })
    );
    let install = |image| body(&plan(BotVmCall::Install { id: id(), image }));
    assert_eq!(install(BotVmImage::Latest), json!({ "kind": "latest" }));
    let file = BotVmImage::File {
        path: "/x.ipsw".into(),
    };
    assert_eq!(install(file), json!({ "kind": "file", "path": "/x.ipsw" }));
    assert_eq!(
        line(&plan(BotVmCall::Start { id: id() })),
        (Post, "/api/bots/vms/vm_0f6c2d1e/start")
    );
    assert_eq!(
        line(&plan(BotVmCall::Remove { id: id() })),
        (Delete, "/api/bots/vms/vm_0f6c2d1e")
    );
    let workspace = |vm: Option<&str>| {
        bot_vm_plan(BotVmCall::SetWorkspace {
            bot_id: "bot_a".into(),
            vm_id: vm.map(Into::into),
        })
    };
    let set = workspace(Some("vm_1")).unwrap();
    assert_eq!(line(&set), (Patch, "/api/bots/bot_a"));
    assert_eq!(
        body(&set),
        json!({ "workspace": { "kind": "vm", "vmId": "vm_1" } })
    );
    assert_eq!(
        body(&workspace(None).unwrap()),
        json!({ "workspace": { "kind": "session" } })
    );
    assert!(workspace(Some("vm_1/x")).is_none());
    for bad in [
        "../host",
        "vm_1/stop",
        "",
        "a b",
        "vm_1?x",
        "vm_é",
        &"x".repeat(65),
    ] {
        assert!(
            bot_vm_plan(BotVmCall::Stop { id: bad.into() }).is_none(),
            "{bad}"
        );
    }
}

#[test]
fn refusals_of_the_virtual_machines() {
    let text = |status, b: Value| bot_vm_error_text(status, b.to_string()).unwrap();
    let coded = |status, code: &str| text(status, json!({ "error": "daemon text", "code": code }));
    assert_eq!(coded(401, "local_token_required"), TOKEN);
    assert_eq!(
        coded(409, "vm_limit"),
        "Two virtual machines already run on this Mac. Stop one first."
    );
    assert_eq!(coded(400, "bad_request"), "daemon text");
    assert_eq!(coded(409, "guest_unavailable"), "daemon text");
    assert_eq!(
        text(409, json!({ "code": "vm_failed" })),
        "The Mac refused the request."
    );
    assert_eq!(
        text(409, json!({ "code": "guest_unavailable", "error": "" })),
        "The guest helper in the virtual machine does not answer."
    );
    assert_eq!(
        text(409, json!({ "error": "no code here" })),
        "The Mac refused the request (409)."
    );
    assert_eq!(
        bot_vm_error_text(0, String::new()).unwrap(),
        "Could not reach the Mac."
    );
    let old = "This Mac runs an older Fondation without virtual machines. Update Fondation.";
    assert_eq!(bot_vm_error_text(405, String::new()).unwrap(), old);
    assert_eq!(bot_vm_error_text(204, String::new()), None);
    // Every code of the contract has its own text.
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../docs/bots/error-codes.json"
    );
    let contract: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let codes: Vec<_> = contract["codes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["code"].as_str().unwrap())
        .collect();
    for code in [
        "helper_unavailable",
        "vm_not_found",
        "vm_in_use",
        "vm_not_ready",
        "vm_not_running",
        "vm_busy",
        "vm_limit",
        "guest_outdated",
        "unsupported_host",
    ] {
        assert!(codes.contains(&code));
        assert_ne!(coded(409, code), "daemon text", "{code}");
    }
}
