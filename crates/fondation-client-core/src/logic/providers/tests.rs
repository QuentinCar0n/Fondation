//! Written from the Swift pages: the Mac has no tests of these rules.

use std::collections::HashMap;

use serde_json::{Value, json};

use super::*;
use crate::logic::account::provider_accounts;
use crate::logic::models::provider_list;

fn list(s: &[&str]) -> Vec<String> {
    s.iter().map(|s| s.to_string()).collect()
}

#[test]
fn commands_of_the_known_programs() {
    let c = provider_commands("claude", "");
    assert_eq!(c.update.as_deref(), Some("claude update"));
    assert_eq!(c.sign_out.as_deref(), Some("claude auth logout"));
    assert_eq!(c.sign_in_methods[0].id, "default");
    let own = provider_commands("claude", r"C:\Program Files\it's\claude.exe");
    assert_eq!(
        own.update.as_deref(),
        Some(r"& 'C:\Program Files\it''s\claude.exe' update")
    );
    let open = provider_commands("acp", "opencode");
    assert_eq!(
        open.update.as_deref(),
        Some("npm install -g --force opencode-ai")
    );
    assert_eq!(
        (open.sign_out, provider_sign_in("acp", "x", "")),
        (None, None)
    );
    assert_eq!(provider_commands("acp", "other").install, None);
    let gemini = provider_commands("acp", r"C:\npm\gemini.cmd");
    assert_eq!(gemini.sign_in_methods[2].label, "Gemini API key");
    let sign_in = |d, m| provider_sign_in(d, "", m).unwrap();
    assert_eq!(sign_in("claude", "default"), "claude auth login");
    assert_eq!(sign_in("claude", "apiKey"), "claude setup-token");
    assert_eq!(sign_in("codex", "apiKey"), "codex login --with-api-key");
}

#[test]
fn a_chain_stops_at_the_first_failure() {
    assert_eq!(provider_command_chain(list(&["a"])), "a");
    assert_eq!(
        provider_command_chain(list(&["a", "b", "c"])),
        "a; if ($?) { b; if ($?) { c } }"
    );
    let p = |driver: &str| InstalledProvider {
        driver: driver.into(),
        binary: String::new(),
    };
    assert_eq!(
        provider_update_all(vec![p("codex"), p("claude"), p("claude"), p("replay")]),
        "claude update; if ($?) { npm install -g @openai/codex@latest }"
    );
    assert!(provider_update_all(vec![p("replay")]).starts_with("echo"));
}

#[test]
fn the_address_is_read_and_masked() {
    let claude = r#"{"oauthAccount":{"emailAddress":"alex@example.com"}}"#;
    assert_eq!(
        provider_email("claude", claude).as_deref(),
        Some("alex@example.com")
    );
    // {"email":"a@b.c"}
    let codex = r#"{"tokens":{"id_token":"x.eyJlbWFpbCI6ImFAYi5jIn0.y"}}"#;
    assert_eq!(provider_email("codex", codex).as_deref(), Some("a@b.c"));
    assert_eq!(provider_email("codex", "{}"), None);
    assert_eq!(provider_email("acp", claude), None);
    assert_eq!(masked_email("alex@example.com"), "a•••@example.com");
    assert_eq!(masked_email("alexander@x.y"), "a••••••••@x.y");
    assert_eq!(masked_email("none"), "••••••••");
    assert_eq!(short_masked_email("alexander@x.y"), "a•••@x.y");
}

const PROVIDERS: &str = r#"[
  {"instance_id":"claude-default","label":"Claude","driver_kind":"claude","available":true,"version":"2.1","default_model":null,"binary":"C:\\npm\\claude.cmd",
   "models":[{"id":"opus","label":"Opus","context_window":200000,"supports_reasoning":true,"supports_fast_mode":true,"efforts":["low","xhigh","deep"],"default_effort":"low"},
             {"id":"haiku","label":"Haiku","context_window":100500,"supports_reasoning":false},
             {"id":"mine","label":"mine","context_window":0,"supports_reasoning":false}]},
  {"instance_id":"open","label":"OpenCode","driver_kind":"acp","available":true,"version":null,"default_model":null,"model_source":"signin",
   "models":[{"id":"azure/gpt","label":"GPT","upstream":"Azure","context_window":1,"supports_reasoning":true,"options":[{"id":"mode","choices":[{"id":"a","label":"A"}],"default":"a"}]}]}]"#;

#[test]
fn somebody_is_signed_in_when_the_models_come() {
    let all = provider_list(PROVIDERS.into()).unwrap();
    assert!(provider_signed_in(all[0].clone(), false));
    assert!(!provider_signed_in(all[1].clone(), false));
    assert!(provider_signed_in(all[1].clone(), true));
    let mut waits = all[0].clone();
    waits.auth_required = Some("credentials".into());
    assert!(!provider_signed_in(waits, false));
}

#[test]
fn the_models_of_the_page() {
    let p = settings_provider(PROVIDERS, "claude-default", list(&["mine"])).unwrap();
    assert_eq!(p.binary.as_deref(), Some(r"C:\npm\claude.cmd"));
    let details: Vec<_> = p.models.iter().map(|m| m.detail.as_str()).collect();
    assert_eq!(
        details,
        ["opus · 200k context · reasoning", "haiku · 100k context"]
    );
    let o = &p.models[0].options;
    let labels: Vec<_> = o[0].choices.iter().map(|c| c.label.as_str()).collect();
    assert_eq!(labels, ["Low", "Extra High", "Deep"]);
    assert_eq!(
        (o[0].key.as_str(), o[1].kind.as_str()),
        ("effort", "boolean")
    );
    assert!(p.models[1].options.is_empty());
    let open = settings_provider(PROVIDERS, "open", vec![]).unwrap();
    assert_eq!(open.models[0].detail, "Azure · azure/gpt");
    assert_eq!(open.models[0].options[0].label, "mode");
    assert!(settings_model_matches(&open.models[0], "AZURE"));
    assert!(!settings_model_matches(&open.models[0], "opus"));
    assert_eq!(settings_provider(PROVIDERS, "gone", vec![]), None);
}

#[test]
fn a_custom_model_is_checked_and_edited() {
    let problem = |s: &str| custom_model_problem(s, list(&["opus"]), list(&["mine"]));
    assert_eq!(problem(" \n").as_deref(), Some("Enter a model slug."));
    assert_eq!(
        problem(" opus ").as_deref(),
        Some("That model is already built in.")
    );
    assert_eq!(
        problem("mine").as_deref(),
        Some("That model is already in the list.")
    );
    assert!(problem(&"x".repeat(257)).unwrap().contains("256"));
    assert_eq!(problem("a/b"), None);
    assert_eq!(
        provider_custom_models_json(list(&[" a ", "", "b"])),
        r#"["a","b"]"#
    );

    let mut meta = ModelMeta {
        options: vec![new_model_option()],
        ..Default::default()
    };
    let refused = |m: &ModelMeta| match edited_model_meta("a/b", "", m.clone()) {
        ModelMetaEdit::Refused { reason } => reason,
        other => panic!("{other:?}"),
    };
    assert_eq!(refused(&meta), "Option 1 needs a label.");
    meta.options[0].label = "My Level!".into();
    assert_eq!(refused(&meta), "Option 1 needs at least one choice.");
    meta.options[0].choices[0].value = "high".into();
    meta.options[0].choices.push(new_model_choice());
    let ModelMetaEdit::Save { meta } = edited_model_meta("a/b", " Nice ", meta) else {
        panic!("refused")
    };
    assert_eq!(meta.name.as_deref(), Some("Nice"));
    assert_eq!(meta.options[0].key, "mylevel");
    assert_eq!(meta.options[0].choices.len(), 1);
    let same = edited_model_meta("a/b", "a/b", ModelMeta::default());
    assert_eq!(
        same,
        ModelMetaEdit::Save {
            meta: ModelMeta::default()
        }
    );
    // What was not changed is not written.
    let all = HashMap::from([
        ("a/b".to_string(), meta.clone()),
        ("x".into(), ModelMeta::default()),
    ]);
    let json = provider_model_meta_json(all);
    let v: Value = serde_json::from_str(&json).unwrap();
    assert_eq!(v.as_object().unwrap().len(), 1);
    assert_eq!(v["a/b"]["options"][0]["type"], "select");
    assert_eq!(provider_model_meta(Some(json))["a/b"], meta);
    assert!(provider_model_meta(Some(r#"{"m":{"hidden":true}}"#.into()))["m"].hidden);
    assert_eq!(
        thinking_model_option().default_choice.as_deref(),
        Some("medium")
    );
}

#[test]
fn variables_keep_their_secrets() {
    let v = provider_variables(Some(
        r#"[{"id":"1","name":"KEY","value":"********","stored":true},{"id":"2","name":"URL","value":"http://x","plain":true},{"id":"3","name":"","value":"lost"}]"#.into(),
    ));
    assert_eq!(v.len(), 3);
    assert!(!format!("{v:?}").contains("lost"));
    let names = provider_plain_names("B,", "A", true);
    assert_eq!(names, "A,B");
    assert!(provider_is_plain(&names, "A") && !provider_is_plain(&names, ""));
    assert_eq!(provider_plain_names(&names, "A", false), "B");
    let json: Value = serde_json::from_str(&provider_variables_json(v.clone(), "KEY")).unwrap();
    assert_eq!(
        json,
        json!([{"id": "1", "name": "KEY", "value": "********", "plain": true, "stored": true}, {"id": "2", "name": "URL", "value": "http://x", "plain": true}])
    );
    let with = |folder: &str| provider_with_folder(v.clone(), "KEY", folder);
    // An empty field does not remove a value that is hidden.
    assert_eq!(with("").len(), 3);
    let changed = with("~/.codex");
    assert_eq!(changed[2].value, "~/.codex");
    assert_eq!((changed[2].plain, changed[2].stored), (Some(true), None));
    assert_eq!(provider_with_folder(v, "URL", "").len(), 2);
}

#[test]
fn a_new_provider_gets_a_free_id() {
    let taken = list(&["codex_work", "codex_work2"]);
    assert_eq!(provider_id_offered("codex", taken.clone()), "codex_work3");
    assert_eq!(provider_id_offered("claude", vec![]), "claude_work");
    assert!(!provider_id_free("codex_work", taken.clone()));
    assert!(!provider_id_free("a b", vec![]) && !provider_id_free("", vec![]));
    assert!(provider_id_free("a-b_1", taken));
    let c = provider_from_command(r#" "C:\Program Files\a.exe" --acp 'x y' "" "#).unwrap();
    assert_eq!(c.binary_path.as_deref(), Some(r"C:\Program Files\a.exe"));
    assert_eq!(c.args, ["--acp", "x y", ""]);
    assert_eq!(c.label, r"C:\Program Files\a.exe");
    assert_eq!(provider_from_command("  "), None);
    assert_eq!(
        provider_registry_search(vec![c.clone()], "ACP".into()).len(),
        1
    );
    assert!(provider_registry_search(vec![c], "zed".into()).is_empty());
}

#[test]
fn an_agent_says_what_it_can() {
    let answer = |line: &str| acp_line(line, 1);
    assert_eq!(answer("not json"), AcpLine::Other);
    assert_eq!(answer(r#"{"method":"note"}"#), AcpLine::Other);
    assert_eq!(answer(r#"{"id":2,"result":{}}"#), AcpLine::Other);
    let AcpLine::Reply { line } = answer(r#"{"id":"q","method":"fs/read"}"#) else {
        panic!("no reply")
    };
    assert!(line.contains("-32601") && line.contains(r#""id":"q""#));
    let failed = |m: &str| AcpLine::Failed { message: m.into() };
    assert_eq!(answer(r#"{"id":1,"error":{"message":"No"}}"#), failed("No"));
    assert_eq!(
        answer(r#"{"id":1,"error":{}}"#),
        failed("The agent returned an error.")
    );
    let support = |s: &str| acp_support(Some(s.into()));
    let full = support(r#"{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}"#);
    assert_eq!((full.label, full.lists_sessions), (None, false));
    let lists =
        support(r#"{"protocolVersion":1,"agentCapabilities":{"sessionCapabilities":{"list":{}}}}"#);
    assert!(lists.lists_sessions && lists.label.is_none());
    assert_eq!(
        support(r#"{"protocolVersion":1}"#).label.as_deref(),
        Some("Limited support")
    );
    assert!(acp_support(None).incompatible);
}

#[test]
fn sessions_come_a_page_at_a_time() {
    let first = acp_sessions(
        r#"{"sessions":[{"sessionId":"a","title":"","cwd":"C:\\x"},{"title":"no id"}],"nextCursor":"2"}"#,
        vec![],
    );
    assert_eq!(
        (first.sessions[0].title.as_str(), first.sessions.len()),
        ("a", 1)
    );
    assert_eq!(first.sessions[0].detail, r"C:\x");
    let next = acp_sessions(
        r#"{"sessions":[{"sessionId":"a"},{"sessionId":"b","title":"B","cwd":"d","updatedAt":"t"}]}"#,
        first.sessions,
    );
    assert_eq!(next.sessions.len(), 2);
    assert_eq!(next.sessions[1].detail, "d · t");
    assert_eq!(next.cursor, None);
    assert!(acp_list_sessions("d", Some("2".into())).contains(r#""cursor":"2""#));
    let plan = acp_import_plan("thr", "ses");
    assert!(plan.body.unwrap().contains("provider_session_bound"));
}

#[test]
fn sources_say_what_they_read() {
    let body = r#"{"sources":[{"id":"h","label":"Hub","url":"https://h","has_key":true},{"id":"q","kind":"http","label":"Q","url":"u","enabled":false}]}"#;
    let s = usage_sources(200, body).unwrap();
    assert_eq!((s[0].kind.as_str(), s[0].enabled), ("cliproxy", true));
    assert_eq!(usage_sources(500, body), None);
    let read = r#"{"sources":[{"id":"h","accounts":[{"provider":"codex","email":"a@b"},{"provider":"claude","disabled":true}]},
        {"id":"q","quotaAccounts":[{"label":"Team","windows":[{"label":"Week","usedPercent":41.6},{"label":"Day","usedPercent":2}]}]}]}"#;
    let line =
        |s: &UsageSource, r: Option<&str>| usage_source_line(s.clone(), r.map(Into::into), true);
    assert_eq!(
        line(&s[0], Some(read)),
        "CLIProxyAPI hub · codex a@b · claude (off)"
    );
    assert_eq!(line(&s[0], None), "CLIProxyAPI hub · Reading");
    assert_eq!(line(&s[1], Some(read)), "HTTP quota source · Off");
    let on = UsageSource {
        enabled: true,
        ..s[1].clone()
    };
    assert_eq!(
        line(&on, Some(read)),
        "HTTP quota source · Team Week 42%, Day 2%"
    );
    let failed = r#"{"sources":[{"id":"h","error":"refused"}]}"#;
    assert_eq!(line(&s[0], Some(failed)), "CLIProxyAPI hub · refused");
    assert_eq!(
        line(&s[0], Some(r#"{"sources":[{"id":"h"}]}"#)),
        "CLIProxyAPI hub · No accounts"
    );
}

#[test]
fn a_source_needs_an_address_and_a_hub_a_key() {
    let mut s = NewUsageSource {
        kind: "cliproxy".into(),
        url: " https://user@hub.example.ts.net:8318/x ".into(),
        key: String::new(),
        secret: None,
        label: "  ".into(),
    };
    assert!(!usage_source_ready(&s));
    s.key = "k".into();
    assert!(usage_source_ready(&s));
    let plan = usage_source_add_plan(s.clone());
    assert_eq!(
        plan.path,
        "/api/usage-limit-sources/cliproxy-hub-example-ts-net"
    );
    let body: Value = serde_json::from_str(&plan.body.unwrap()).unwrap();
    assert_eq!(
        body,
        json!({"kind": "cliproxy", "url": "https://user@hub.example.ts.net:8318/x", "enabled": true, "managementKey": "k"})
    );
    s.url = "ftp://x".into();
    assert!(!usage_source_ready(&s));
    assert_eq!(usage_source_failure(200, ""), None);
    assert_eq!(
        usage_source_failure(0, "").as_deref(),
        Some("Could not reach the server")
    );
    assert_eq!(
        usage_source_failure(400, r#"{"error":"Bad address"}"#).as_deref(),
        Some("Bad address")
    );
}

#[test]
fn a_generator_is_named_after_its_service() {
    let named = |service, url, name| new_text_generator(service, url, "k", name).name;
    assert_eq!(named("openai", "https://api.openai.com/v1", " "), "OpenAI");
    assert_eq!(
        named("custom", "http://localhost:11434/v1", ""),
        "localhost"
    );
    assert_eq!(named("custom", "nothing", ""), "nothing");
    assert_eq!(named("openai", "u", " Mine "), "Mine");
    let json = text_generators_json(vec![new_text_generator("custom", "u", "", "A")]);
    assert!(json.contains(r#""baseUrl":"u""#));
    assert_eq!(text_generators(Some(json))[0].name, "A");
    assert!(text_generators(Some(r#"[{"id":"1","name":"n","baseUrl":"b"}]"#.into()))[0].enabled);
    let models = |s, b| text_generator_models(s, b);
    assert_eq!(
        models(200, r#"{"models":["a"]}"#),
        TextGeneratorModels::Listed {
            models: list(&["a"])
        }
    );
    assert_eq!(
        models(200, r#"{"error":"401"}"#),
        TextGeneratorModels::Failed {
            message: "401".into()
        }
    );
}

#[test]
fn an_account_in_a_line() {
    let a = provider_accounts(
        r#"[{"id":"a","provider":"claude","label":"A","signed_in":true,"plan":"Max","limited_until_ms":10},
            {"id":"b","provider":"codex","label":"B"},{"id":"c","provider":"replay","label":"C"}]"#
            .into(),
    )
    .unwrap();
    let line = |i: usize, now| provider_account_line(a[i].clone(), Some("3:42 PM".into()), now);
    assert_eq!(
        line(0, 5),
        "Claude · Signed in · Max · Limited until 3:42 PM"
    );
    assert_eq!(line(0, 10), "Claude · Signed in · Max");
    assert_eq!(line(1, 0), "Codex · Not signed in");
    assert_eq!(line(2, 0), "Replay");
}
