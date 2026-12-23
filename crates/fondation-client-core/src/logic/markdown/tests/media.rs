use super::super::media::*;

fn source(target: &str) -> Option<MarkdownMediaSource> {
    markdown_media_source(target.into()).map(|c| c.source)
}

fn host(path: &str) -> Option<MarkdownMediaSource> {
    Some(MarkdownMediaSource::Host { path: path.into() })
}

#[test]
fn web_addresses_stay_as_is() {
    for url in [
        "https://example.com/a.png",
        "HTTP://example.com/a.png",
        "data:image/png;base64,AAAA",
    ] {
        assert_eq!(
            source(url),
            Some(MarkdownMediaSource::Web { url: url.into() })
        );
    }
    let name = |t: &str| markdown_media_source(t.into()).unwrap().file_name;
    assert_eq!(name("https://example.com/x/a%20b.png?w=1"), "a b.png");
    assert_eq!(name("https://example.com"), "image");
    assert_eq!(name("/tmp/c.png"), "c.png");
}

#[test]
fn absolute_path_may_be_read_here() {
    let raw = "/Users/me/project/design/palette.png";
    let c = markdown_media_source(raw.into()).unwrap();
    assert_eq!(
        (Some(c.source), c.local_path.as_deref()),
        (host(raw), Some(raw))
    );
}

#[test]
fn file_urls_and_encoded_spaces() {
    assert_eq!(
        source("file:///tmp/My%20Shot.png"),
        host("/tmp/My Shot.png")
    );
    assert_eq!(source("file:///tmp/My Shot.png"), host("/tmp/My Shot.png"));
    assert_eq!(source("/tmp/My%20Shot.png"), host("/tmp/My Shot.png"));
    assert_eq!(source("</tmp/My Shot.png>"), host("/tmp/My Shot.png"));
}

#[test]
fn relative_and_home_paths_are_resolved_by_the_daemon() {
    let local = |t: &str| markdown_media_source(t.into()).unwrap().local_path;
    assert_eq!(source("design/neutre.png"), host("design/neutre.png"));
    assert_eq!(local("design/neutre.png"), None);
    assert_eq!(source("./out/a.jpg"), host("./out/a.jpg"));
    assert_eq!(source("~/Desktop/a.png"), host("~/Desktop/a.png"));
    assert_eq!(local("~/Desktop/a.png").as_deref(), Some("~/Desktop/a.png"));
    assert_eq!(source("C:/a.png"), host("C:/a.png"));
}

#[test]
fn other_schemes_and_empty_targets_are_refused() {
    for t in [
        "mailto:a@b.c",
        "javascript:alert(1)",
        "   ",
        "#anchor",
        "<>",
    ] {
        assert_eq!(source(t), None, "{t}");
    }
}

#[test]
fn host_addresses_carry_path_thread_width_and_version() {
    let r = markdown_media_image_request(
        "/Users/me/a+b c.png".into(),
        Some("thr 1".into()),
        Some(1270),
        Some("17-42".into()),
    );
    assert_eq!(r.path, "/api/media");
    let q: Vec<_> = r
        .query
        .iter()
        .map(|q| (q.name.as_str(), q.value.as_str()))
        .collect();
    assert_eq!(
        q,
        [
            ("path", "/Users/me/a+b c.png"),
            ("w", "1280"),
            ("v", "17-42"),
            ("thread", "thr 1")
        ]
    );
    assert_eq!(
        r.path_and_query,
        "/api/media?path=/Users/me/a%2Bb%20c.png&w=1280&v=17-42&thread=thr%201"
    );
    let meta = markdown_media_meta_request("x.png".into(), None);
    assert_eq!(meta.path_and_query, "/api/media/meta?path=x.png");
}

#[test]
fn widths_round_up_to_shared_steps() {
    let widths = [1, 1260, 840, 99_999].map(markdown_media_width);
    assert_eq!(widths, [256, 1280, 1024, 2560]);
}

#[test]
fn daemon_errors_become_readable_messages() {
    let status = |status, body: &str| {
        let body = body.to_string();
        let e = markdown_media_error(MarkdownMediaFailure::Status { status, body });
        (e.reason, e.message)
    };
    let body =
        r#"{"error":"The image is outside the project folders.","reason":"outside-workspace"}"#;
    assert_eq!(
        status(403, body),
        (
            "outside-workspace".into(),
            "The image is outside the project folders.".into()
        )
    );
    assert_eq!(status(500, r#"{"error":"x"}"#).0, "http-500");
    assert_eq!(status(404, "").0, "not-found");
    assert_eq!(
        status(403, "{}").1,
        "This connection cannot read host files."
    );
    assert_eq!(status(502, "").1, "The host could not send the image.");
    let reason = |f| markdown_media_error(f).reason;
    assert_eq!(reason(MarkdownMediaFailure::TimedOut), "timed-out");
    assert_eq!(reason(MarkdownMediaFailure::Offline), "offline");
    assert_eq!(reason(MarkdownMediaFailure::NoHost), "no-host");
}

#[test]
fn a_tile_loads_fails_and_tries_again() {
    use MarkdownImageEvent as E;
    use MarkdownImageState as S;
    let step = markdown_image_step(S::Loading, E::Appeared { cached: false });
    assert!(step.load && step.state == S::Loading);
    let step = markdown_image_step(step.state, E::Cancelled);
    assert_eq!(step.state, S::Loading);
    let error = markdown_media_error(MarkdownMediaFailure::Offline);
    let step = markdown_image_step(
        step.state,
        E::Failed {
            error: error.clone(),
        },
    );
    assert_eq!(
        step.state,
        S::Failed {
            error: error.clone()
        }
    );
    // Scrolled away and back: the error stays until Retry.
    let step = markdown_image_step(step.state, E::Appeared { cached: false });
    assert!(!step.load);
    let step = markdown_image_step(step.state, E::Retry);
    assert!(step.load && step.forget_meta);
    let step = markdown_image_step(step.state, E::Loaded);
    assert!(step.state == S::Shown && step.fade);
    let step = markdown_image_step(S::Loading, E::Appeared { cached: true });
    assert!(step.state == S::Shown && !step.load && !step.fade);
}

#[test]
fn gallery_job_keys() {
    assert_eq!(
        markdown_gallery_job_key(2, "a b.png".into()),
        "fondation-media://2/a%20b.png"
    );
}
