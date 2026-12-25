//! The browser an end-to-end test runs with. The output names it, or says that the test was
//! skipped. With `FONDATION_REQUIRE_BROWSER=1` a host without a browser fails the test.

use fondation_browser::{BrowserExecutable, find_browser};

pub fn found_browser() -> Option<BrowserExecutable> {
    let found = find_browser();
    match &found {
        Some(b) => eprintln!("browser: {} ({})", b.path.display(), b.kind),
        None if std::env::var("FONDATION_REQUIRE_BROWSER").as_deref() == Ok("1") => {
            panic!("FONDATION_REQUIRE_BROWSER is set and no Chromium is on this host")
        }
        None => eprintln!("no Chromium on this host; skipping"),
    }
    found
}
