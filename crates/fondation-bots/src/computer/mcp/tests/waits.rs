//! An approval card that waits for minutes, over HTTP.

use super::*;

#[tokio::test(start_paused = true)]
async fn a_card_answered_after_minutes_reaches_the_client() {
    let (_dir, t) = rig();
    let (_turn, gate) = running_turn(&t).await;
    inspect_reply(&t, json!({"frontmostApp": NOTES}));
    t.helper.push_reply("click", Ok(capture_reply()));
    let req = Request::post(format!("/mcp/computer/{THREAD}"))
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ACCEPT, "application/json, text/event-stream")
        .header(header::AUTHORIZATION, bearer())
        .body(Body::from(
            call(1, "click", json!({"x": 1, "y": 2})).to_string(),
        ))
        .unwrap();
    let app = mcp_routes().with_state(t.rt.clone());
    let response = tokio::time::timeout(Duration::from_secs(60), app.oneshot(req)).await;
    let response = response.expect("the answer starts within 60 s").unwrap();
    let read = axum::body::to_bytes(response.into_body(), usize::MAX);
    let (body, ()) = tokio::join!(read, async {
        let card = wait_card(&t, 1).await;
        tokio::time::sleep(Duration::from_secs(20 * 60)).await;
        assert!(t.host.answer_card(&card.request_id, true, None));
    });
    let body = String::from_utf8(body.unwrap().to_vec()).unwrap();
    let last = body.lines().rfind(|l| l.starts_with("data: ")).unwrap();
    let v: Value = serde_json::from_str(&last[6..]).unwrap();
    assert_eq!(v["result"]["isError"], false, "{v}");
    assert_eq!(t.helper.calls_for("click").len(), 1);
    gate.notify_one();
}
