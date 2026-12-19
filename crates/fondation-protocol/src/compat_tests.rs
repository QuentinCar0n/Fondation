//! Compatibility with peers of another version: unknown tags and protocol negotiation.

use super::*;

/// A value whose tag this build does not know, sent as JSON and as named msgpack.
fn decode_both<T: serde::de::DeserializeOwned>(v: serde_json::Value) -> (T, T) {
    let from_json = serde_json::from_value::<T>(v.clone()).unwrap();
    let from_rmp = rmp_serde::from_slice::<T>(&rmp_serde::to_vec_named(&v).unwrap()).unwrap();
    (from_json, from_rmp)
}

#[test]
fn unknown_tags_decode_to_the_fallback_variant() {
    let future = |tag: &str, key: &str| serde_json::json!({ key: tag, "thread_id": "thr_1", "extra": [1, 2] });

    let (a, b) = decode_both::<TurnItemKind>(future("hologram", "type"));
    assert_eq!((a, b), (TurnItemKind::Unknown, TurnItemKind::Unknown));
    let (a, b) = decode_both::<DomainEvent>(future("thread.teleported", "type"));
    assert_eq!((a, b), (DomainEvent::Unknown, DomainEvent::Unknown));
    let (a, b) = decode_both::<OutboxEffect>(future("launch_rocket", "type"));
    assert_eq!((a, b), (OutboxEffect::Unknown, OutboxEffect::Unknown));
    let (a, b) = decode_both::<FramePayload>(future("get_hologram", "frame"));
    assert_eq!((a, b), (FramePayload::Unknown, FramePayload::Unknown));
    let (a, b) = decode_both::<OrchestrationCommand>(future("teleport_thread", "type"));
    assert_eq!(
        (a, b),
        (
            OrchestrationCommand::Unsupported,
            OrchestrationCommand::Unsupported
        )
    );
}

#[test]
fn unknown_item_kind_keeps_the_rest_of_the_item() {
    let item = serde_json::json!({
        "id": "itm_1", "thread_id": "thr_1", "run_id": "run_1", "ordinal": 3,
        "created_at_ms": 1, "updated_at_ms": 2,
        "kind": { "type": "hologram", "frames": 24 },
    });
    let (a, b) = decode_both::<TurnItem>(item);
    assert_eq!(a, b);
    assert_eq!(a.id, "itm_1");
    assert_eq!(a.kind, TurnItemKind::Unknown);
}

#[test]
fn whole_frame_with_an_unknown_payload_still_decodes() {
    let frame = serde_json::json!({
        "protocol_version": PROTOCOL_VERSION + 1,
        "request_id": 9,
        "payload": { "frame": "get_hologram", "depth": 3 },
    });
    let bytes = rmp_serde::to_vec_named(&frame).unwrap();
    let mut wire = vec![0x00];
    wire.extend_from_slice(&bytes);
    let decoded = WireFrame::decode(&wire).unwrap();
    assert_eq!(decoded.request_id, Some(9));
    assert_eq!(decoded.payload, FramePayload::Unknown);
}

#[test]
fn protocol_negotiation_bounds() {
    assert_eq!(negotiate_protocol(PROTOCOL_VERSION), Ok(PROTOCOL_VERSION));
    assert_eq!(
        negotiate_protocol(MIN_PROTOCOL_VERSION),
        Ok(MIN_PROTOCOL_VERSION)
    );
    let (code, msg) = negotiate_protocol(PROTOCOL_VERSION + 1).unwrap_err();
    assert_eq!(code, "protocol_too_new");
    assert!(msg.contains("Update Fondation on the Mac"));
    if MIN_PROTOCOL_VERSION > 0 {
        let (code, msg) = negotiate_protocol(MIN_PROTOCOL_VERSION - 1).unwrap_err();
        assert_eq!(code, "protocol_too_old");
        assert!(msg.contains("Update the app"));
    }
}

#[test]
fn environment_extensions_are_additive() {
    let mut old = serde_json::json!({
        "environment_id": "env_1", "name": "Mac", "hostname": "mac", "os": "macos",
        "arch": "aarch64", "always_on": true, "protocol_version": 1, "daemon_version": "0.1",
        "idle_rss_kb": 1, "routes": [], "capabilities": ["triage"]
    });
    // A daemon from before the field: no extension, the flat capabilities unchanged.
    let (a, b) = decode_both::<EnvironmentDescriptor>(old.clone());
    assert!(a.extensions.is_empty() && b.extensions.is_empty());
    assert_eq!(a.capabilities, vec!["triage".to_string()]);
    // A daemon that announces one: `{ id, version }`.
    old["extensions"] = serde_json::json!([{ "id": "simulators", "version": "1.2.0" }]);
    let (a, _) = decode_both::<EnvironmentDescriptor>(old);
    assert_eq!(
        a.extensions,
        vec![ExtensionDescriptor {
            id: "simulators".into(),
            version: "1.2.0".into(),
            enabled: true,
            builtin: false,
        }]
    );
}

#[test]
fn extension_enabled_defaults_true_for_old_peers() {
    let old = serde_json::json!({ "id": "dev.fondation.echo", "version": "0.1.0" });
    let (a, b) = decode_both::<ExtensionDescriptor>(old);
    assert!(a.enabled && b.enabled);
    assert!(!a.builtin && !b.builtin);
    let new = serde_json::json!({
        "id": "dev.fondation.jumpspace", "version": "1.0.0", "enabled": false, "builtin": true,
    });
    let (a, _) = decode_both::<ExtensionDescriptor>(new.clone());
    assert!(!a.enabled && a.builtin);
    assert_eq!(serde_json::to_value(&a).unwrap(), new);
}

#[test]
fn continue_with_account_round_trips() {
    let v = serde_json::json!({
        "type": "continue_with_account", "thread_id": "thr_1", "run_id": "run_2",
        "provider_instance_id": "acc_b", "keep_session": true, "note": "Continued with B",
    });
    let (a, b) = decode_both::<OrchestrationCommand>(v.clone());
    assert_eq!(a, b);
    assert_eq!(serde_json::to_value(&a).unwrap(), v);
    assert!(matches!(
        a,
        OrchestrationCommand::ContinueWithAccount {
            keep_session: true,
            ..
        }
    ));
}
