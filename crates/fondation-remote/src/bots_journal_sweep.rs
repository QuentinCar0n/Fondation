//! Periodic sweep of the bots' `journal/` files, stopped with the runtime.

use fondation_bots::BotsRuntime;
use tokio_util::sync::CancellationToken;

use crate::now_ms;

/// How often `journal/` files are swept (as often as the supervisor purges journal rows).
const JOURNAL_SWEEP_EVERY: std::time::Duration = std::time::Duration::from_secs(6 * 3600);

/// Sweeps the files of every bot's `journal/` older than the retention (I8: a capture whose row
/// is gone, a card preview left by a crash), now and then every [`JOURNAL_SWEEP_EVERY`].
pub(crate) fn spawn(bots: BotsRuntime, shutdown: CancellationToken) {
    tokio::spawn(async move {
        loop {
            let (paths, store) = (bots.paths.clone(), bots.store.clone());
            let _ = tokio::task::spawn_blocking(move || {
                fondation_bots::journal::purge_journal_files(
                    &paths,
                    store.journal_retention_days(),
                    now_ms(),
                )
            })
            .await;
            if tokio::time::timeout(JOURNAL_SWEEP_EVERY, shutdown.cancelled())
                .await
                .is_ok()
            {
                break;
            }
        }
    });
}
