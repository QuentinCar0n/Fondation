//! Real headless Chromium against local pages. Skipped (with a note) when no browser is installed,
//! unless `FONDATION_REQUIRE_BROWSER=1`.

#[path = "support/found_browser.rs"]
mod found_browser;

use std::time::Duration;

use fondation_browser::Browser;
use fondation_browser::page::Notice;
use found_browser::found_browser;
use serde_json::json;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// Serves `tests/fixtures` on a free loopback port (OS-assigned, above 20000 on macOS and Linux).
async fn serve_fixtures() -> u16 {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    tokio::spawn(async move {
        loop {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let root = root.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 8192];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let path = req
                    .split_whitespace()
                    .nth(1)
                    .unwrap_or("/")
                    .trim_start_matches('/')
                    .to_string();
                let file = root.join(if path.is_empty() { "login.html" } else { &path });
                let (status, body) = match std::fs::read(&file) {
                    Ok(b) if !path.contains("..") => ("200 OK", b),
                    _ => ("404 Not Found", b"not found".to_vec()),
                };
                let head = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = sock.write_all(head.as_bytes()).await;
                let _ = sock.write_all(&body).await;
            });
        }
    });
    port
}

macro_rules! browser_or_skip {
    () => {
        match found_browser() {
            Some(exe) => Browser::launch(&exe).await.expect("launch"),
            None => return,
        }
    };
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn login_with_fake_captcha_password_and_intervention_detection() {
    let browser = browser_or_skip!();
    let port = serve_fixtures().await;
    let page = browser.new_page("", 900, 700).await.unwrap();
    let mut notices = page.subscribe();
    page.navigate(
        &format!("http://127.0.0.1:{port}/login.html"),
        "load",
        Duration::from_secs(10),
    )
    .await
    .unwrap();
    assert_eq!(
        page.state.lock().url,
        format!("http://127.0.0.1:{port}/login.html")
    );

    // EXTRA Fondation: the page scan reports captcha + password.
    let mut reasons = vec![];
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while tokio::time::Instant::now() < deadline {
        if let Ok(Ok(Notice::Intervention(i))) =
            tokio::time::timeout(Duration::from_millis(500), notices.recv()).await
        {
            reasons = i.reasons;
            if !reasons.is_empty() {
                break;
            }
        }
    }
    assert!(reasons.contains(&"captcha".to_string()), "{reasons:?}");
    assert!(reasons.contains(&"password".to_string()), "{reasons:?}");

    // Snapshot refs drive the form.
    let snap = page.snapshot().await.unwrap();
    let tree = snap["accessibilityTree"].to_string();
    assert!(tree.contains("textbox"), "{tree}");
    assert!(snap["screenshot"]["data"].as_str().unwrap().len() > 100);
    page.act(
        "type",
        &json!({ "selector": "#user", "text": "ada@example.com" }),
        None,
    )
    .await
    .unwrap();
    // At a point, and with the ref as the tools write it.
    let at = page
        .evaluate(
            "(() => { const r = document.getElementById('user').getBoundingClientRect(); return { x: r.left + 9, y: r.top + 9 }; })()",
            false,
        )
        .await
        .unwrap();
    page.evaluate("document.getElementById('pass').focus()", false)
        .await
        .unwrap();
    page.act(
        "type",
        &json!({ "x": at["x"], "y": at["y"], "text": ".org", "clear": true }),
        None,
    )
    .await
    .unwrap();
    let id = page
        .evaluate(
            "document.getElementById('user').getAttribute('data-fondation-ref')",
            false,
        )
        .await
        .unwrap();
    page.act(
        "type",
        &json!({ "locator": format!("aria-ref={}", id.as_str().unwrap()), "text": "ada@example.com", "clear": true }),
        None,
    )
    .await
    .unwrap();
    assert_eq!(
        page.evaluate(
            "[document.getElementById('user').value, document.getElementById('pass').value]",
            false
        )
        .await
        .unwrap(),
        json!(["ada@example.com", ""])
    );
    // A secretRef value is typed but never echoed.
    let r = page
        .act(
            "type",
            &json!({ "selector": "#pass" }),
            Some("s3cret-value"),
        )
        .await
        .unwrap();
    assert_eq!(r, json!({ "typed": true, "secret": true }));
    // Submit before the captcha: the page refuses.
    page.act("click", &json!({ "selector": "#submit" }), None)
        .await
        .unwrap();
    page.wait_for(
        &json!({ "text": "Please solve the captcha." }),
        Duration::from_secs(5),
    )
    .await
    .unwrap();
    // A person solves it (here, a click at the widget), then the agent continues.
    page.act("click", &json!({ "locator": "text=I'm not a robot" }), None)
        .await
        .unwrap();
    page.act("click", &json!({ "selector": "#submit" }), None)
        .await
        .unwrap();
    page.wait_for(&json!({ "selector": "#ok" }), Duration::from_secs(5))
        .await
        .unwrap();
    assert_eq!(
        page.evaluate("document.title", false).await.unwrap(),
        json!("Signed in")
    );
    // A stale ref after the page changed gives the stale ref message.
    let err = page
        .act("click", &json!({ "locator": "e1" }), None)
        .await
        .unwrap_err();
    assert!(err.starts_with("This element ref is stale."), "{err}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn dialogs_select_upload_download_scroll_resize_and_frames() {
    let browser = browser_or_skip!();
    let port = serve_fixtures().await;
    let page = browser
        .new_page(&format!("http://127.0.0.1:{port}/tools.html"), 800, 600)
        .await
        .unwrap();
    let mut notices = page.subscribe();

    // confirm(): the click blocks on the dialog; answer it.
    page.act("click", &json!({ "selector": "#confirm" }), None)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while page.state.lock().dialog.is_none() && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let d = page.state.lock().dialog.clone().expect("dialog");
    assert_eq!(
        (d.kind.as_str(), d.message.as_str()),
        ("confirm", "Proceed?")
    );
    assert!(
        page.evaluate("1", false)
            .await
            .unwrap_err()
            .contains("preview_dialog")
    );
    page.dialog(true, None, None, None).await.unwrap();
    page.wait_for(&json!({ "text": "yes" }), Duration::from_secs(5))
        .await
        .unwrap();

    // prompt() with text.
    page.act("click", &json!({ "selector": "#prompt" }), None)
        .await
        .unwrap();
    while page.state.lock().dialog.is_none() {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    page.dialog(true, Some("Grace"), None, None).await.unwrap();
    page.wait_for(&json!({ "text": "Grace" }), Duration::from_secs(5))
        .await
        .unwrap();

    // select by value.
    let sel = page
        .act(
            "select",
            &json!({ "selector": "#color", "values": ["b"] }),
            None,
        )
        .await
        .unwrap();
    assert_eq!(sel["selected"], json!(["b"]));

    // Native select pressed: becomes a selectMenu notice, answered by index.
    page.act("click", &json!({ "selector": "#color" }), None)
        .await
        .unwrap();
    let menu = loop {
        if let Ok(Ok(Notice::SelectMenu(Some(m)))) =
            tokio::time::timeout(Duration::from_secs(5), notices.recv()).await
        {
            break m;
        }
    };
    assert_eq!(menu.options.len(), 3);
    page.answer_select(&menu.id, 1).await.unwrap();
    assert_eq!(
        page.evaluate("document.getElementById('color').value", false)
            .await
            .unwrap(),
        json!("g")
    );

    // File chooser: the click opens a picker, upload answers it.
    let tmp = tempfile::tempdir().unwrap();
    let f = tmp.path().join("a.txt");
    std::fs::write(&f, b"hi").unwrap();
    page.act("click", &json!({ "selector": "#file" }), None)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while page.state.lock().file_chooser.is_none() && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(page.state.lock().file_chooser.is_some());
    page.upload(&[f.display().to_string()], None).await.unwrap();
    page.wait_for(&json!({ "text": "1:a.txt" }), Duration::from_secs(5))
        .await
        .unwrap();

    // Download.
    page.act("click", &json!({ "selector": "#dl" }), None)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(8);
    while page.state.lock().downloads.is_empty() && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let dl = page
        .state
        .lock()
        .downloads
        .first()
        .cloned()
        .expect("download");
    assert_eq!(dl.file_name, "hello.txt");
    assert_eq!(std::fs::read(&dl.path).unwrap(), b"hello");

    // Scroll, key press, evaluate, resize, appearance.
    page.act("scroll", &json!({ "deltaY": 2000 }), None)
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let y = page.evaluate("window.scrollY", false).await.unwrap();
    assert!(y.as_f64().unwrap() > 500.0, "{y}");
    page.act("type", &json!({ "selector": "#code", "text": "12" }), None)
        .await
        .unwrap();
    page.act("press", &json!({ "key": "3" }), None)
        .await
        .unwrap();
    assert_eq!(
        page.evaluate("document.getElementById('code').value", false)
            .await
            .unwrap(),
        json!("123")
    );
    page.resize(500, 400).await.unwrap();
    assert_eq!(
        page.evaluate("innerWidth", false).await.unwrap(),
        json!(500)
    );
    page.set_color_scheme("dark").await.unwrap();
    assert_eq!(
        page.evaluate("matchMedia('(prefers-color-scheme: dark)').matches", false)
            .await
            .unwrap(),
        json!(true)
    );

    // Screencast: a viewer gets JPEG frames.
    page.attach_viewer(640, 640).await;
    let frame = loop {
        if let Ok(Ok(Notice::Frame(f))) =
            tokio::time::timeout(Duration::from_secs(5), notices.recv()).await
        {
            break f;
        }
    };
    assert_eq!(&frame.jpeg[..2], &[0xFF, 0xD8]);
    // Viewer input reaches the page: a press on the Confirm button opens its dialog.
    page.evaluate("window.scrollTo(0, 0)", false).await.unwrap();
    let (bx, by) = {
        let r = page.evaluate("(() => { const r = document.getElementById('confirm').getBoundingClientRect(); return [r.left + r.width/2, r.top + r.height/2]; })()", false).await.unwrap();
        (r[0].as_f64().unwrap(), r[1].as_f64().unwrap())
    };
    page.mouse("mousePressed", bx, by, "left", 1, 1, 0)
        .await
        .unwrap();
    page.mouse("mouseReleased", bx, by, "left", 0, 1, 0)
        .await
        .unwrap();
    assert!(page.state.lock().dialog.is_some());
    page.dialog(false, None, None, None).await.unwrap();
    page.wait_for(&json!({ "text": "no" }), Duration::from_secs(5))
        .await
        .unwrap();
    // A Retina pane: the viewport follows the pane and frames come at device pixels.
    let png_width = |p: &[u8]| u32::from_be_bytes([p[16], p[17], p[18], p[19]]);
    assert_eq!(png_width(&page.screenshot_png().await.unwrap()), 500);
    page.fit_viewer(420, 300, 2.0).await.unwrap();
    assert_eq!(png_width(&page.screenshot_png().await.unwrap()), 840);
    assert_eq!(
        page.evaluate("innerWidth", false).await.unwrap(),
        json!(420)
    );
    assert_eq!(
        page.evaluate("devicePixelRatio", false).await.unwrap(),
        json!(2)
    );
    let deadline = std::time::Instant::now() + Duration::from_secs(8);
    let retina = loop {
        assert!(std::time::Instant::now() < deadline, "no 2x frame");
        if let Ok(Ok(Notice::Frame(f))) =
            tokio::time::timeout(Duration::from_secs(5), notices.recv()).await
            && f.css_width == 420
            && jpeg_size(&f.jpeg) == Some((840, 600))
        {
            break f;
        }
    };
    assert_eq!(jpeg_size(&retina.jpeg), Some((840, 600)));
    page.detach_viewer().await;

    // Recording to WebM when ffmpeg exists.
    if fondation_browser::find_ffmpeg().is_some() {
        page.recording_start().await.unwrap();
        page.act("scroll", &json!({ "deltaY": -800 }), None)
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(600)).await;
        let out = tempfile::tempdir().unwrap();
        let art = page.recording_stop(out.path()).await.unwrap();
        assert_eq!(art["mimeType"], "video/webm");
        assert!(art["sizeBytes"].as_u64().unwrap() > 0);
    }
    page.close().await.unwrap();
}

/// Pixel size from a JPEG's SOF marker.
fn jpeg_size(b: &[u8]) -> Option<(u32, u32)> {
    let mut i = 2;
    while i + 9 < b.len() {
        if b[i] != 0xFF {
            return None;
        }
        let m = b[i + 1];
        let len = u16::from_be_bytes([b[i + 2], b[i + 3]]) as usize;
        if (0xC0..=0xCF).contains(&m) && m != 0xC4 && m != 0xC8 && m != 0xCC {
            let h = u16::from_be_bytes([b[i + 5], b[i + 6]]) as u32;
            let w = u16::from_be_bytes([b[i + 7], b[i + 8]]) as u32;
            return Some((w, h));
        }
        i += 2 + len;
    }
    None
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_saved_login_is_typed_into_the_sign_in_form_only() {
    let browser = browser_or_skip!();
    let port = serve_fixtures().await;
    let page = browser.new_page("", 900, 700).await.unwrap();
    let open = |name: &str| format!("http://127.0.0.1:{port}/{name}");
    let wait = Duration::from_secs(10);
    page.navigate(&open("signin.html"), "load", wait)
        .await
        .unwrap();
    let form = page.login_form().await.unwrap().expect("a sign-in form");
    assert!(form.username);
    assert_eq!(form.origin, format!("http://127.0.0.1:{port}"));
    page.fill_login(&form, Some("quill@example.test"), "fake-pass-9")
        .await
        .unwrap();
    let filled = page
        .evaluate(
            "[document.forms[0].search.value, document.forms[0].user.value, document.forms[0].pass.value]",
            false,
        )
        .await
        .unwrap();
    assert_eq!(filled, json!(["", "quill@example.test", "fake-pass-9"]));

    // Another origin than the one the form was found on: nothing is typed.
    let mut moved = form.clone();
    moved.origin = "http://127.0.0.1:1".into();
    assert!(page.fill_login(&moved, None, "other").await.is_err());

    // In a frame of the same origin, in a web component, and next to a form for a new account.
    for name in [
        "signin-frame.html",
        "signin-component.html",
        "signin-or-signup.html",
    ] {
        page.navigate(&open(name), "load", wait).await.unwrap();
        let mut form = None;
        for _ in 0..40 {
            form = page.login_form().await.unwrap();
            if form.is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let form = form.unwrap_or_else(|| panic!("a sign-in form in {name}"));
        page.fill_login(&form, Some("quill@example.test"), "fake-pass-9")
            .await
            .unwrap();
        let read = "(() => { const d = document.querySelector('iframe[src]')?.contentDocument || document.querySelector('sign-in')?.shadowRoot || document; const f = d.querySelector('#in') || d.querySelector('form'); return [f.user.value, f.pass.value, document.querySelector('#new')?.pass.value || '']; })()";
        assert_eq!(
            page.evaluate(read, false).await.unwrap(),
            json!(["quill@example.test", "fake-pass-9", ""]),
            "{name}"
        );
    }

    page.navigate(&open("signup.html"), "load", wait)
        .await
        .unwrap();
    assert_eq!(page.login_form().await.unwrap(), None);
    assert!(page.fill_login(&form, None, "fake-pass-9").await.is_err());
    browser.kill();
}

/// The page opens a dialog while it looks at a viewer's touch: that touch ends, so the viewer's
/// answer to the dialog is read next.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_dialog_ends_the_input_that_waits_for_the_page() {
    let browser = browser_or_skip!();
    let port = serve_fixtures().await;
    let page = browser
        .new_page(&format!("http://127.0.0.1:{port}/tools.html"), 800, 600)
        .await
        .unwrap();
    // Busy for half a second, then a dialog: what is asked meanwhile waits for both.
    let late = "setTimeout(() => { const t = Date.now(); while (Date.now() - t < 500); confirm('Late?') }, 0)";
    let menu = "(() => { const s = document.getElementById('color'); s.onchange = () => confirm('Late?'); window.__fondation = { answerSelect: () => s.onchange() }; })()";
    for input in ["probe", "wheel", "text", "select"] {
        page.evaluate(if input == "select" { menu } else { late }, false)
            .await
            .unwrap();
        let began = std::time::Instant::now();
        match input {
            "probe" => assert!(!page.probe(5.0, 5.0).await.unwrap_or(false)),
            "wheel" => drop(page.wheel(5.0, 5.0, 0.0, 10.0, 0).await),
            "text" => drop(page.insert_text("a").await),
            _ => drop(page.answer_select("menu", 1).await),
        }
        let took = began.elapsed();
        eprintln!("{input}: {took:?}");
        assert!(
            page.state.lock().dialog.is_some(),
            "{input}: the dialog is open"
        );
        assert!(took < Duration::from_secs(3), "{input} held it {took:?}");
        page.dialog(false, None, None, None).await.unwrap();
    }
}
