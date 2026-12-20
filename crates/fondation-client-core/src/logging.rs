//! Bridge from `tracing` events to the platform `Logger`.
//!
//! A process-wide subscriber is installed once; it forwards events to every live
//! `Logger` registered by a client. Only events whose target starts with `fondation`
//! are forwarded, so dependency internals (HTTP headers, tokens) never reach the app.
//! Callers must never put tokens or message content in event fields.

use std::cell::Cell;
use std::fmt::Write as _;
use std::sync::{Arc, OnceLock, RwLock, Weak};

use tracing::field::{Field, Visit};
use tracing::{Event, Level, Subscriber};
use tracing_subscriber::Layer;
use tracing_subscriber::layer::{Context, SubscriberExt};
use tracing_subscriber::util::SubscriberInitExt;

use crate::platform::{LogLevel, Logger};

fn loggers() -> &'static RwLock<Vec<Weak<dyn Logger>>> {
    static L: OnceLock<RwLock<Vec<Weak<dyn Logger>>>> = OnceLock::new();
    L.get_or_init(|| RwLock::new(Vec::new()))
}

/// Registers a logger and installs the global subscriber on first use.
pub(crate) fn register(logger: &Arc<dyn Logger>) {
    {
        let mut v = loggers().write().unwrap_or_else(|p| p.into_inner());
        v.retain(|w| w.strong_count() > 0);
        v.push(Arc::downgrade(logger));
    }
    static INIT: OnceLock<()> = OnceLock::new();
    INIT.get_or_init(|| {
        // Fails only if the host app already set a global subscriber: then it keeps it.
        let _ = tracing_subscriber::registry().with(LoggerLayer).try_init();
    });
}

thread_local! {
    static IN_LOG: Cell<bool> = const { Cell::new(false) };
}

struct LoggerLayer;

#[derive(Default)]
struct Formatter {
    message: String,
    fields: String,
}

impl Visit for Formatter {
    fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
        if field.name() == "message" {
            let _ = write!(self.message, "{value:?}");
        } else {
            let _ = write!(self.fields, " {}={:?}", field.name(), value);
        }
    }
}

fn map_level(l: &Level) -> LogLevel {
    match *l {
        Level::ERROR => LogLevel::Error,
        Level::WARN => LogLevel::Warn,
        Level::INFO => LogLevel::Info,
        _ => LogLevel::Debug,
    }
}

impl<S: Subscriber> Layer<S> for LoggerLayer {
    fn on_event(&self, event: &Event<'_>, _ctx: Context<'_, S>) {
        let meta = event.metadata();
        if !meta.target().starts_with("fondation") {
            return;
        }
        // A Logger that itself emits tracing events must not recurse.
        if IN_LOG.with(|f| f.replace(true)) {
            return;
        }
        let mut f = Formatter::default();
        event.record(&mut f);
        let line = format!("{}{}", f.message, f.fields);
        let level = map_level(meta.level());
        let targets: Vec<Arc<dyn Logger>> = loggers()
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .iter()
            .filter_map(Weak::upgrade)
            .collect();
        for l in targets {
            // A panicking foreign logger must not take the runtime down.
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                l.log(level, line.clone())
            }));
        }
        IN_LOG.with(|f| f.set(false));
    }
}
