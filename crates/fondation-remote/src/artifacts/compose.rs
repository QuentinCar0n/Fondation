//! Dresses the page an agent wrote: a security policy, the app's tokens and the blocks it uses.
//!
//! The page is untrusted. The apps load it from a string, in an opaque origin, so it has no
//! access to the daemon, its token or files. The policy below also closes the network: no
//! request, no frame, no form, and no resource either unless the page names `https://` ones
//! (allowed before artifacts, so still allowed, for resources only).

const TOKENS: &str = include_str!("web/tokens.css");
const BASE: &str = include_str!("web/base.css");
const BLOCKS_CSS: &str = include_str!("web/blocks.css");
const RUNTIME: &str = include_str!("web/runtime.js");
const BLOCKS_JS: &str = include_str!("web/blocks.js");

pub(crate) const DESIGN_FONDATION: &str = "fondation";
pub(crate) const DESIGN_OWN: &str = "own";

/// The Content-Security-Policy of a page. `remote`: the page names `https://` resources.
pub(crate) fn policy(remote: bool) -> String {
    let https = if remote { " https:" } else { "" };
    format!(
        "default-src 'none'; script-src 'unsafe-inline'{https}; style-src 'unsafe-inline'{https}; \
         img-src data: blob:{https}; font-src data:{https}; media-src data: blob:{https}; \
         connect-src 'none'; frame-src 'none'; worker-src 'none'; object-src 'none'; \
         form-action 'none'; base-uri 'none'"
    )
}

/// The page as the apps load it.
pub(crate) fn compose(html: &str, design: &str) -> String {
    let remote = !super::remote_refs(&html.to_ascii_lowercase()).is_empty();
    let mut out = format!(
        "<!doctype html><meta charset=\"utf-8\">\
         <meta name=\"viewport\" content=\"width=device-width,initial-scale=1,viewport-fit=cover\">\
         <meta http-equiv=\"Content-Security-Policy\" content=\"{}\">",
        policy(remote)
    );
    if design != DESIGN_OWN {
        // The blocks only travel in the pages that use one.
        let blocks = html.contains("fd-");
        out.push_str("<style>");
        out.push_str(TOKENS);
        out.push_str(BASE);
        if blocks {
            out.push_str(BLOCKS_CSS);
        }
        out.push_str("</style><script>");
        out.push_str(RUNTIME);
        if blocks {
            out.push_str(BLOCKS_JS);
        }
        out.push_str("</script>");
    }
    out.push_str(html);
    out
}

/// What the card holds while there is no version: apps older than artifacts show this page.
pub(crate) fn placeholder(state: &str) -> String {
    let text = if state == fondation_protocol::artifact_state::FAILED {
        "This page could not be made."
    } else {
        "This page is being made."
    };
    compose(&format!("<p>{text}</p>"), DESIGN_FONDATION)
}
