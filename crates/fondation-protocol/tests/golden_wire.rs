//! Golden wire fixtures: what this protocol version sends, checked byte for byte, and read again
//! in the shapes a peer of another version sends (older: fields missing; newer: fields added).
//!
//! The same files are read by the Swift apps (`FondationKit` `WireCompatibilityTests`), so a
//! change that breaks an iPhone or a Mac of the previous release fails here and there.
//!
//! A deliberate change of the current shape: rerun with `FONDATION_GOLDEN_UPDATE=1` to rewrite the
//! `*.v2.json` files, and say in the commit what an older peer does with the new shape. The
//! `*.v1.json` files and `commands.app.json` are frozen: they are what older daemons and the
//! apps send, never rewritten from this build.

use std::path::{Path, PathBuf};

use fondation_protocol::{
    CommandEnvelope, FramePayload, OrchestrationCommand, ShellSnapshot, TurnItem, WireFrame,
};
use serde::{Serialize, de::DeserializeOwned};
use serde_json::Value;

fn fixture_path(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/wire")
        .join(name)
}

fn load(name: &str) -> Value {
    let text = std::fs::read_to_string(fixture_path(name)).unwrap();
    serde_json::from_str(&text).unwrap_or_else(|e| panic!("{name}: {e}"))
}

/// Decodes `v` from JSON and from named msgpack (the `/ws` codec), both must agree.
fn decode<T: DeserializeOwned + PartialEq + std::fmt::Debug>(what: &str, v: &Value) -> T {
    let a: T = serde_json::from_value(v.clone()).unwrap_or_else(|e| panic!("{what} (json): {e}"));
    let b: T = rmp_serde::from_slice(&rmp_serde::to_vec_named(v).unwrap())
        .unwrap_or_else(|e| panic!("{what} (msgpack): {e}"));
    assert_eq!(a, b, "{what}: json and msgpack disagree");
    a
}

/// The current shape: decoding then encoding again gives the fixture back, key for key.
fn golden<T: DeserializeOwned + Serialize + PartialEq + std::fmt::Debug>(name: &str) -> Vec<T> {
    let fixture = load(name);
    let items: Vec<Value> = match &fixture {
        Value::Array(a) => a.clone(),
        other => vec![other.clone()],
    };
    let decoded: Vec<T> = items
        .iter()
        .enumerate()
        .map(|(i, v)| decode(&format!("{name}[{i}]"), v))
        .collect();
    let encoded: Vec<Value> = decoded
        .iter()
        .map(|t| serde_json::to_value(t).unwrap())
        .collect();
    let encoded = if fixture.is_array() {
        Value::Array(encoded)
    } else {
        encoded.into_iter().next().unwrap()
    };
    if std::env::var_os("FONDATION_GOLDEN_UPDATE").is_some() {
        let text = serde_json::to_string_pretty(&encoded).unwrap() + "\n";
        std::fs::write(fixture_path(name), text).unwrap();
    } else {
        assert_eq!(
            encoded, fixture,
            "{name}: the wire shape changed. Older apps and daemons read the fixture's shape; see the header of this file."
        );
    }
    decoded
}

/// What a newer peer adds: an unknown key in every object. Objects under `decision` are
/// externally tagged enums (one key) and keep their shape.
fn with_future_fields(v: &Value) -> Value {
    match v {
        Value::Object(map) => {
            let mut out = serde_json::Map::new();
            for (k, val) in map {
                let child = if k == "decision" {
                    val.clone()
                } else {
                    with_future_fields(val)
                };
                out.insert(k.clone(), child);
            }
            out.insert(
                "zz_added_by_a_newer_peer".into(),
                serde_json::json!({ "nested": [1, "two", null] }),
            );
            Value::Object(out)
        }
        Value::Array(a) => Value::Array(a.iter().map(with_future_fields).collect()),
        other => other.clone(),
    }
}

/// What an older peer leaves out: every key whose value is null.
fn without_nulls(v: &Value) -> Value {
    match v {
        Value::Object(map) => Value::Object(
            map.iter()
                .filter(|(_, v)| !v.is_null())
                .map(|(k, v)| (k.clone(), without_nulls(v)))
                .collect(),
        ),
        Value::Array(a) => Value::Array(a.iter().map(without_nulls).collect()),
        other => other.clone(),
    }
}

fn each_shape<T: DeserializeOwned + PartialEq + std::fmt::Debug>(name: &str) {
    let fixture = load(name);
    let current: T = decode(name, &fixture);
    let newer: T = decode(
        &format!("{name} + newer fields"),
        &with_future_fields(&fixture),
    );
    assert_eq!(current, newer, "{name}: an unknown field changed the value");
    let older: T = decode(&format!("{name} - null fields"), &without_nulls(&fixture));
    assert_eq!(
        current, older,
        "{name}: a missing optional field changed the value"
    );
}

#[test]
fn shell_snapshot_is_golden_and_reads_older_and_newer_shapes() {
    let shell: Vec<ShellSnapshot> = golden("shell.v2.json");
    assert_eq!(shell[0].active_threads.len(), 2);
    assert_eq!(shell[0].environment.min_protocol_version, 1);
    each_shape::<ShellSnapshot>("shell.v2.json");
}

#[test]
fn shell_of_a_protocol_1_daemon_still_decodes() {
    let shell: ShellSnapshot = decode("shell.v1.json", &load("shell.v1.json"));
    let env = &shell.environment;
    assert_eq!(env.protocol_version, 1);
    // Fields added since protocol 1 take their defaults.
    assert_eq!(env.min_protocol_version, 1);
    assert!(env.capabilities.is_empty() && env.extensions.is_empty());
    assert_eq!(env.quic_port, None);
    let t = &shell.active_threads[0];
    assert!(!t.pinned && !t.is_side_chat && t.queued_turns == 0);
    assert_eq!(t.pending_request_kind, None);
    assert!(!shell.projects[0].auto_pull);
}

#[test]
fn turn_items_are_golden_and_read_older_and_newer_shapes() {
    let items: Vec<TurnItem> = golden("turn_items.v2.json");
    assert_eq!(items.len(), 8);
    each_shape::<Vec<TurnItem>>("turn_items.v2.json");
}

#[test]
fn frames_are_golden_and_survive_the_binary_codec() {
    let frames: Vec<WireFrame> = golden("frames.v2.json");
    for f in &frames {
        assert_ne!(f.payload, FramePayload::Unknown, "{f:?}");
        let back = WireFrame::decode(&f.encode().unwrap()).unwrap();
        assert_eq!(&back, f);
    }
    each_shape::<Vec<WireFrame>>("frames.v2.json");
}

/// The commands the apps send (`FondationAPI.swift`, as built there with `NSNull` for nil):
/// each must reach a known command, never `Unsupported`, so an app of the previous release can
/// still work a newer Mac.
#[test]
fn commands_as_the_apps_send_them_are_understood() {
    let all = load("commands.app.json");
    for (i, v) in all.as_array().unwrap().iter().enumerate() {
        let env: CommandEnvelope = decode(&format!("commands.app.json[{i}]"), v);
        assert_ne!(
            env.command,
            OrchestrationCommand::Unsupported,
            "commands.app.json[{i}]"
        );
        let newer: CommandEnvelope = decode(
            &format!("commands.app.json[{i}] + newer fields"),
            &with_future_fields(v),
        );
        assert_eq!(env, newer);
    }
}
