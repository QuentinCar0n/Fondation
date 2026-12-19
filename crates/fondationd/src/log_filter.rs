//! Log filter of the daemon: `RUST_LOG` when set, else info for the daemon crates: `fondationd`,
//! `fondation_remote`, and the code that moved out of it (`fondation_runtime`, the core, and
//! `fondation_ext_jumpspace`).
//!
//! `axum::rejection` is always off, whatever `RUST_LOG` says: axum logs a rejected request at
//! TRACE with the rejection text, and that text can carry values of the request body (a serde
//! error quotes the unknown variant it read).

use tracing_subscriber::EnvFilter;

/// Filter used when `RUST_LOG` is not set or does not parse.
pub const DEFAULT_DIRECTIVES: &str =
    "fondationd=info,fondation_remote=info,fondation_runtime=info,fondation_ext_jumpspace=info";
/// Directive added to every filter.
pub const REJECTION_OFF: &str = "axum::rejection=off";

/// The daemon's filter from the value of `RUST_LOG` (`None` when unset).
pub fn daemon_filter(rust_log: Option<&str>) -> EnvFilter {
    let base = rust_log
        .and_then(|v| EnvFilter::try_new(v).ok())
        .unwrap_or_else(|| EnvFilter::new(DEFAULT_DIRECTIVES));
    base.add_directive(REJECTION_OFF.parse().expect("static directive"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::sync::{Arc, Mutex};
    use tracing_subscriber::layer::SubscriberExt;

    #[derive(Clone, Default)]
    struct Sink(Arc<Mutex<Vec<u8>>>);

    impl Write for Sink {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(buf);
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    /// What the filter lets through for a rejection event and an ordinary TRACE event.
    fn logged(rust_log: Option<&str>) -> String {
        let sink = Sink::default();
        let writer = sink.clone();
        let subscriber = tracing_subscriber::registry()
            .with(daemon_filter(rust_log))
            .with(
                tracing_subscriber::fmt::layer()
                    .with_ansi(false)
                    .with_writer(move || writer.clone()),
            );
        tracing::subscriber::with_default(subscriber, || {
            tracing::trace!(target: "axum::rejection", body = "echo-me-secret", "rejecting request");
            tracing::trace!(target: "fondationd", "ordinary_trace_event");
            tracing::info!(target: "fondation_remote", "ordinary_info_event");
            tracing::info!(target: "fondation_runtime::server::local_guard", "core_info_event");
            tracing::info!(target: "fondation_ext_jumpspace::hub", "jumpspace_info_event");
        });
        String::from_utf8(sink.0.lock().unwrap().clone()).unwrap()
    }

    #[test]
    fn rejection_text_never_reaches_the_log() {
        for rust_log in [
            None,
            Some("trace"),
            Some("axum=trace,fondation_remote=info"),
            Some("axum::rejection=trace,fondation_remote=info"),
        ] {
            let out = logged(rust_log);
            assert!(!out.contains("echo-me-secret"), "{rust_log:?}: {out}");
            assert!(out.contains("ordinary_info_event"), "{rust_log:?}: {out}");
        }
        // RUST_LOG still widens everything else.
        assert!(logged(Some("trace")).contains("ordinary_trace_event"));
        assert!(!logged(None).contains("ordinary_trace_event"));
    }

    #[test]
    fn default_keeps_the_info_of_code_moved_out_of_remote() {
        let out = logged(None);
        assert!(out.contains("core_info_event"), "{out}");
        assert!(out.contains("jumpspace_info_event"), "{out}");
    }

    #[test]
    fn unparsable_rust_log_falls_back_to_the_default() {
        let out = logged(Some("=[[["));
        assert!(out.contains("ordinary_info_event"), "{out}");
        assert!(!out.contains("echo-me-secret"), "{out}");
    }
}
