//! Tests of `native_loop.rs` kept in their own file (file size): key redaction across every
//! tool, and Windows, where computer use is refused.

use super::*;

/// Windows: a computer or Mail call answers the MCP server's `unsupported_on_platform` and
/// never reaches the gate; local tools still run.
#[cfg(windows)]
#[tokio::test]
async fn windows_computer_call_is_unsupported() {
    let r = rig(BotMode::Auto);
    let client = FakeClient::new(vec![
        tool_reply(vec![
            custom("t1", "shell", json!({"command": "echo ok"})),
            custom("t2", "mail_list", json!({})),
            member("t3", "screenshot", json!({})),
        ]),
        end_reply("Done."),
    ]);
    r.run(&client, &CancellationToken::new()).await;
    let results = tool_results(&client.requests.lock()[1]);
    assert!(results[0].text.contains("ok"), "{}", results[0].text);
    for o in &results[1..] {
        assert!(o.is_error);
        assert!(o.text.starts_with("unsupported_on_platform"), "{}", o.text);
    }
    assert!(r.gate.computer_calls.lock().is_empty());
}

#[tokio::test]
async fn key_never_reaches_tool_result_or_items() {
    let mut r = rig(BotMode::Auto);
    std::fs::write(r.cfg.work_dir.join("leak.txt"), format!("key={KEY}\n")).unwrap();
    r.gate
        .outcomes
        .lock()
        .push_back(helper_ok(json!({ "value": KEY }), None));
    let client = FakeClient::new(vec![
        tool_reply(vec![
            text(&format!("I found {KEY}")),
            custom("t1", "read_file", json!({"path": "work/leak.txt"})),
            custom(
                "t2",
                "shell",
                json!({"command": format!("echo {KEY}; cat leak.txt")}),
            ),
            custom("t3", "ax_tree", json!({"app": KEY})),
            custom(
                "t4",
                "write_file",
                json!({"path": format!("work/{KEY}.txt"), "content": "x"}),
            ),
        ]),
        end_reply(&format!("Report with {KEY}")),
    ]);
    let out = r.run(&client, &CancellationToken::new()).await;
    // The outcome.
    match &out {
        TurnOutcome::Done { report } => {
            assert!(!report.contains(KEY));
            assert!(report.contains("[redacted]"));
        }
        other => panic!("{other:?}"),
    }
    // Tool results sent back to the model.
    let results = tool_results(&client.requests.lock()[1]);
    assert_eq!(results.len(), 4);
    for o in &results {
        assert!(!o.text.contains(KEY), "{}", o.text);
    }
    assert!(
        results[0].text.contains("[redacted]"),
        "{}",
        results[0].text
    );
    assert!(
        results[1].text.contains("[redacted]"),
        "{}",
        results[1].text
    );
    // Windows: the computer call is refused (no computer use), and its row too has no key.
    assert_eq!(
        results[2].text.contains("[redacted]"),
        COMPUTER_USE_SUPPORTED,
        "{}",
        results[2].text
    );
    // Thread rows and command output.
    let events = r.events();
    assert!(!events.is_empty());
    for e in &events {
        let s = match e {
            ProviderEvent::ItemUpserted(item) => serde_json::to_string(item).unwrap(),
            ProviderEvent::CommandOutput { data, .. } => String::from_utf8_lossy(data).into(),
            _ => continue,
        };
        assert!(!s.contains(KEY), "{s}");
    }
    // Journal entries.
    let j = r.gate.journal.lock();
    // Windows: the refused computer call has its row and ends the batch (write_file not run).
    assert_eq!(j.len(), 3);
    for entry in j.iter() {
        assert!(!entry.target.to_string().contains(KEY), "{}", entry.target);
        assert!(!entry.tool.contains(KEY), "{}", entry.tool);
    }
}
