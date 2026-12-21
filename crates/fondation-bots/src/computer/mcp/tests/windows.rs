//! Windows: the server keeps the team and proactive tools only (`platform.rs`).

use super::*;

/// Windows: the server lists the team and proactive tools, not the computer ones nor Mail.
#[cfg(windows)]
#[tokio::test]
async fn windows_tools_list_has_team_tools_only() {
    let (_d, t) = rig();
    let (s, v) = post(
        &t,
        THREAD,
        Some(&bearer()),
        json!({"jsonrpc":"2.0","id":1,"method":"tools/list"}),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let names: Vec<&str> = v["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|t| t["name"].as_str())
        .collect();
    assert!(
        names.contains(&"bot_list") && names.contains(&"bot_send"),
        "{names:?}"
    );
    for p in crate::proactive::tools::TOOL_NAMES {
        assert!(names.contains(&p), "{p}");
    }
    for s in computer_tool_specs() {
        assert!(!names.contains(&s.name), "{}", s.name);
    }
    for l in crate::local_data::TOOL_NAMES {
        assert!(!names.contains(&l), "{l}");
    }
}

/// Windows: a computer tool call answers the unsupported error, without the helper.
#[cfg(windows)]
#[tokio::test]
async fn windows_computer_call_is_unsupported() {
    let (_d, t) = rig();
    for (id, name) in [(7, "screenshot"), (8, "mail_list")] {
        let (s, v) = post(&t, THREAD, Some(&bearer()), call(id, name, json!({}))).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["id"], id);
        assert!(v.get("result").is_none(), "{v}");
        assert_eq!(
            v["error"]["data"]["error"], "unsupported_on_platform",
            "{v}"
        );
        assert_eq!(v["error"]["data"]["feature"], "computer_use", "{v}");
    }
    assert_eq!(t.helper.call_count(), 0);
}
