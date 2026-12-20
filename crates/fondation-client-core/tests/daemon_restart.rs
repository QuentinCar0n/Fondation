//! The test daemon really cuts open connections on `stop()` and takes new ones after `restart()`.

mod support;

use std::time::Duration;

use futures_util::StreamExt;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

async fn connect(
    url: &str,
    token: &str,
) -> tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>> {
    let mut req = url.into_client_request().unwrap();
    req.headers_mut()
        .insert("Authorization", format!("Bearer {token}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    // First frame is the shell: the stream is really served.
    let first = tokio::time::timeout(Duration::from_secs(5), ws.next())
        .await
        .unwrap();
    assert!(first.unwrap().unwrap().is_text());
    ws
}

#[tokio::test(flavor = "multi_thread")]
async fn stop_cuts_open_websocket_and_restart_accepts_again() {
    let mut d = support::TestDaemon::start().await;
    let url = format!("ws://{}/ws-json", d.addr);
    let mut ws = connect(&url, &d.api_token).await;

    d.stop().await;
    let end = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            match ws.next().await {
                None
                | Some(Err(_))
                | Some(Ok(tokio_tungstenite::tungstenite::Message::Close(_))) => {
                    return;
                }
                Some(Ok(_)) => {}
            }
        }
    })
    .await;
    assert!(end.is_ok(), "socket still open 2 s after stop()");

    d.restart().await;
    let _ws2 = connect(&url, &d.api_token).await;
}
