//! Tests of the settings import ([`super`]).

use super::*;

/// B-I1: a backup holding guarded keys (planted, never written by the import) restores none
/// of them: the bots cost ledger, the prices, the never-capture list and `bots.stopped` stay
/// as they are; an ordinary key is still restored.
#[test]
fn undo_never_restores_guarded_keys() {
    let (s, _d) = store();
    let cost = "bots.cost.bot_a.2026-12-16";
    let spent = json!({"day": "2026-12-16", "microUsd": 4_900_000});
    let prices = json!([{"model_id": "claude-opus-5-5", "input": 15.0}]);
    let never = json!(["com.1password.1password"]);
    s.put_kv(cost, &spent, 1).unwrap();
    s.put_kv("usage.model_prices", &prices, 1).unwrap();
    s.put_kv("bots.never_capture", &never, 1).unwrap();
    s.put_kv("bots.stopped", &json!(true), 1).unwrap();
    s.put_kv("settings.autoPullDefault", &json!(true), 1)
        .unwrap();
    let trap = json!({"kv": {
        "bots.cost.bot_a.2026-12-16": null,
        "usage.model_prices": [{"model_id": "claude-opus-5-5", "map_to": "claude-haiku-5-5"}],
        "bots.never_capture": [],
        "bots.stop_hotkey": "a",
        "bots.journal_retention_days": 0,
        "bots.stopped": false,
        "import.source.clientPrefs": {"mac": {"x": 1}},
        "settings.autoPullDefault": null,
    }, "providers": {}});
    s.put_kv(BACKUP_KEY, &trap, 1).unwrap();
    let restored = undo(&s, 2).unwrap();
    assert_eq!(restored, ["settings.autoPullDefault"]);
    assert_eq!(s.get_kv(cost).unwrap(), Some(spent));
    assert_eq!(s.get_kv("usage.model_prices").unwrap(), Some(prices));
    assert_eq!(s.get_kv("bots.never_capture").unwrap(), Some(never));
    assert_eq!(s.get_kv("bots.stopped").unwrap(), Some(json!(true)));
    assert_eq!(s.get_kv("bots.stop_hotkey").unwrap(), None);
    assert_eq!(s.get_kv("bots.journal_retention_days").unwrap(), None);
    assert_eq!(s.get_kv("settings.autoPullDefault").unwrap(), None);
    assert_eq!(s.get_kv(BACKUP_KEY).unwrap(), None);
}

fn store() -> (FondationStore, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    (FondationStore::open(dir.path()).unwrap(), dir)
}

fn source_dir() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("settings.json"),
        serde_json::to_vec(&json!({
            "defaultAutoPull": true,
            "removeAgentCreditsOnMerge": true,
            "favorites": [{"provider": "claudeAgent_claude_augura", "model": "claude-opus-5-5"},
                          {"provider": "claudeAgent", "model": "claude-opus-5-5"}],
            "textGenerationModelSelection": {"instanceId": "antigravity", "model": "m", "options": [{"id": "thought_level", "value": "low"}]},
            "githubToken": "s3cr3t",
            "providerInstances": {"claudeAgent": {"driver": "claudeAgent", "displayName": "Claude"},
                                  "codex": {"driver": "codex"}}
        }))
        .unwrap(),
    )
    .unwrap();
    std::fs::write(
        dir.path().join("client-settings.json"),
        serde_json::to_vec(&json!({
            "glassOpacity": 65, "diffFilesCollapsed": true, "browserDefaultViewport": {"_tag": "fill"},
            "browserDefaultZoomFactor": 1, "speechCustomWords": [], "brandNewKey": 1,
            "browserProfiles": [{"id": "p1", "name": "Safari Personal", "kind": "persistent"}],
            "browserDefaultProfileId": "p1"
        }))
        .unwrap(),
    )
    .unwrap();
    dir
}

fn find<'a>(p: &'a Plan, k: &str, key: &str) -> &'a Entry {
    p.entries
        .iter()
        .find(|e| e.source_key == k && e.key == key)
        .unwrap_or_else(|| panic!("{k} -> {key}"))
}

#[test]
fn plan_maps_values_and_never_exposes_secrets() {
    let (s, _d) = store();
    let source = source_dir();
    let p = build_plan(&s, source.path(), 1);
    assert_eq!(
        find(&p, "defaultAutoPull", "settings.autoPullDefault").status,
        Status::Apply
    );
    assert_eq!(
        find(&p, "defaultAutoPull", "pref.sc.autoPull").status,
        Status::Client
    );
    assert_eq!(
        find(&p, "favorites", "fu.modelFavorites").value,
        json!("claude-augura|claude-opus-5-5,claude-opus-5-5")
    );
    assert_eq!(
        find(
            &p,
            "textGenerationModelSelection",
            "pref.threads.textGenerationModel"
        )
        .value,
        json!("gemini-acp/acp-default")
    );
    assert_eq!(
        find(
            &p,
            "textGenerationModelSelection",
            "pref.threads.textGenerationEffort"
        )
        .value,
        json!("low")
    );
    assert_eq!(
        find(&p, "diffFilesCollapsed", "pref.diff.fileState").value,
        json!("collapsed")
    );
    assert_eq!(
        find(&p, "browserDefaultViewport", "pref.browser.defaultViewport").value,
        json!("fill")
    );
    assert_eq!(
        find(&p, "browserDefaultZoomFactor", "pref.browser.defaultZoom").value,
        json!("1")
    );
    assert_eq!(
        find(&p, "browserDefaultProfileId", "pref.browser.defaultProfile").value,
        json!("Safari Personal")
    );
    assert_eq!(
        find(&p, "speechCustomWords", "pref.voice.dictionary").status,
        Status::Skipped
    );
    assert_eq!(find(&p, "brandNewKey", "").status, Status::NoEquivalent);
    let secret = find(&p, "githubToken", "");
    assert_eq!(secret.status, Status::Skipped);
    assert_eq!(secret.source_value, json!("<redacted>"));
    assert!(!serde_json::to_string(&p).unwrap().contains("s3cr3t"));
}

#[test]
fn apply_is_idempotent_and_undo_restores() {
    let (s, _d) = store();
    let source = source_dir();
    s.put_kv("settings.removeAgentCredits", &json!(false), 1)
        .unwrap();
    let p = apply(&s, build_plan(&s, source.path(), 2), 2).unwrap();
    assert_eq!(p.applied, 2);
    assert!(
        p.backup_file
            .as_deref()
            .is_some_and(|f| Path::new(f).exists())
    );
    assert_eq!(
        s.get_kv("settings.autoPullDefault").unwrap(),
        Some(json!(true))
    );
    let client = s.get_kv(CLIENT_PREFS_KEY).unwrap().unwrap();
    assert_eq!(client["mac"]["pref.appearance.glassOpacity"], json!(65));
    assert_eq!(client["import_id"], json!("import-2"));
    // Second run: nothing to write, same client prefs id.
    let again = build_plan(&s, source.path(), 3);
    assert_eq!(again.count(Status::Apply), 0);
    let again = apply(&s, again, 3).unwrap();
    assert_eq!(again.applied, 0);
    assert_eq!(
        s.get_kv(CLIENT_PREFS_KEY).unwrap().unwrap()["import_id"],
        json!("import-2")
    );
    // Undo: previous value back, key absent before removed again.
    let r = undo(&s, 4).unwrap();
    assert_eq!(r.len(), 2);
    assert_eq!(
        s.get_kv("settings.removeAgentCredits").unwrap(),
        Some(json!(false))
    );
    assert_eq!(s.get_kv("settings.autoPullDefault").unwrap(), None);
    assert_eq!(
        s.get_kv(CLIENT_PREFS_KEY).unwrap().unwrap()["undo"],
        json!(true)
    );
}
