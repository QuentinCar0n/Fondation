//! Native engine: a Rust agent loop that calls Anthropic, xAI Grok or OpenAI directly.
//!
//! [`NativeEngine`] is the `"native"` [`TurnEngine`]. Before any vault read or request it refuses
//! an invalid bot id, a model of another vendor, a model without a price and a `secretId` that
//! is not a bot key name ([`valid_secret_id`]); then it reads the key, builds the turn's
//! [`LoopConfig`] and hands the daemon's run host a [`NativeJob`] that runs [`run_loop`] in the
//! bot's home thread. Computer calls go through the [`ToolGate`] (the same chain as a
//! `fondation-computer` MCP call, so no MCP token is needed here). The key lives only in the
//! turn's client and [`Redactor`]. Logs carry `bot_id` and `vendor`, plus the model once it is
//! known to be priced: a refused turn never echoes the user's `model` or `secretId` text.

pub mod agent_loop;
pub mod anthropic;
pub mod client_common;
pub mod cost;
pub mod gate;
pub mod items;
pub mod local_tools;
pub mod native_policy;
pub mod openai_compat;
pub mod paths;
pub mod prompt;
pub mod redact;
pub mod tools;
pub mod vendor;
#[cfg(windows)]
mod win_place;
pub mod wire;

pub use vendor::base_url;

use std::path::PathBuf;
use std::sync::Arc;

use async_trait::async_trait;
use fondation_providers::ProviderEvent;
use fondation_store::FondationStore;
use futures_util::future::BoxFuture;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

use crate::model::{Bot, BotEngine, NativeVendor};
use crate::paths::valid_bot_id;
pub use crate::secrets::SecretVault;
use crate::supervisor::{TurnContext, TurnEngine, TurnOutcome};
use agent_loop::{LoopConfig, LoopDeps, first_user_message, run_loop};
use anthropic::AnthropicClient;
use cost::{CostLedger, rates_for};
use fondation_usage::scan::{load_model_prices, native_model_price_with};
use gate::NativeTurnRef;
pub use gate::ToolGate;
use native_policy::ProtectedRoots;
use openai_compat::OpenAiCompatClient;
use prompt::system_prompt;
use redact::Redactor;
use tools::catalog_for;
pub use wire::ModelClient;

/// Start of the error of a turn whose bot has no usable API key.
pub const MISSING_KEY_ERROR: &str = "missing_api_key";
/// Error of a turn given to this engine for a bot of another engine.
pub const ENGINE_MISMATCH_ERROR: &str = "engine_mismatch";
/// Start of the error of a turn whose model has no price (the cost cap could not apply).
pub const UNPRICED_MODEL_ERROR: &str = "unpriced_model";
/// Start of the error of a turn whose model belongs to another vendor than the bot's.
pub const MODEL_VENDOR_ERROR: &str = "model_vendor_mismatch";
/// Start of the error of a turn whose `secretId` is not a bot key name.
pub const INVALID_SECRET_ID_ERROR: &str = "invalid_secret_id";
/// Error of a turn whose bot id is not a valid one (its folder would be elsewhere).
pub const INVALID_BOT_ID_ERROR: &str = "invalid_bot_id";
/// Start of the error of a turn whose daemon has no home folder (`HOME` unset): the protected
/// locations could not be placed, so no native turn runs.
pub const HOME_UNAVAILABLE_ERROR: &str = "home_unavailable";
/// Prefix of every vault entry a native bot may read as its API key.
pub const BOT_SECRET_PREFIX: &str = "BOT_";
/// Start of the error of a native turn whose `SendTurn` the daemon refused (the run host).
pub const NATIVE_TURN_NOT_SENT: &str = "native_turn_not_sent";
/// Start of the error of a native turn whose run the daemon never started (the run host).
pub const NATIVE_TURN_NOT_STARTED: &str = "native_turn_not_started";

/// Error of a native turn whose job ended without an outcome (its run task stopped on an
/// internal error): the run host closes the run.
pub const NATIVE_TURN_LOST: &str = "native_turn_lost";

/// Lead of a report for a turn that ended before its run opened in the home thread.
const NOT_STARTED_LEAD: &str = "Turn not started";
/// Lead of a report for a turn that may have stopped after its run opened (`engine panicked`,
/// `native_turn_lost`).
const STOPPED: &str = "Turn stopped";

/// Failures of a native turn that no failed run shows in the home thread:
/// `(error or error prefix, code, lead, fixed detail)`. Most end the turn before its run opens
/// (or before it starts). `engine panicked` and `native_turn_lost` may come after the run
/// opened; neither path emits `TurnFailed`, so the report is still the only trace, and it says
/// "Turn stopped". The detail is fixed text: the daemon's own text after the code (an
/// orchestrator error, a path) never reaches the report.
const NOT_STARTED: [(&str, &str, &str, &str); 11] = [
    (
        HOME_UNAVAILABLE_ERROR,
        HOME_UNAVAILABLE_ERROR,
        NOT_STARTED_LEAD,
        "The daemon has no usable home folder; restart it from the Fondation app",
    ),
    (
        MISSING_KEY_ERROR,
        MISSING_KEY_ERROR,
        NOT_STARTED_LEAD,
        "Add the vendor's API key in the bot settings",
    ),
    (
        UNPRICED_MODEL_ERROR,
        UNPRICED_MODEL_ERROR,
        NOT_STARTED_LEAD,
        "Pick a model from the list, or add its price in the usage settings",
    ),
    (
        INVALID_SECRET_ID_ERROR,
        INVALID_SECRET_ID_ERROR,
        NOT_STARTED_LEAD,
        "Store the key under the vendor's BOT_ name in the bot settings",
    ),
    (
        MODEL_VENDOR_ERROR,
        MODEL_VENDOR_ERROR,
        NOT_STARTED_LEAD,
        "Pick one of the vendor's models in the bot settings",
    ),
    (
        INVALID_BOT_ID_ERROR,
        INVALID_BOT_ID_ERROR,
        NOT_STARTED_LEAD,
        "The bot's id is not valid; create the bot again",
    ),
    (
        NATIVE_TURN_NOT_SENT,
        NATIVE_TURN_NOT_SENT,
        NOT_STARTED_LEAD,
        "The daemon refused the turn; try again",
    ),
    (
        NATIVE_TURN_NOT_STARTED,
        NATIVE_TURN_NOT_STARTED,
        NOT_STARTED_LEAD,
        "The run did not start in time; try again",
    ),
    (
        NATIVE_TURN_LOST,
        NATIVE_TURN_LOST,
        STOPPED,
        "The turn stopped on an internal error; try again, and see the daemon log if it repeats",
    ),
    (
        crate::supervisor::ENGINE_MISSING,
        "engine_not_available",
        NOT_STARTED_LEAD,
        "This daemon cannot run the bot's engine; update Fondation",
    ),
    (
        crate::supervisor::ENGINE_PANICKED,
        "engine_panicked",
        STOPPED,
        "The engine stopped on an internal error; try again, and see the daemon log if it repeats",
    ),
];

/// The supervisor's home thread report for a native turn that failed where no failed run shows
/// it (Ruling T11): `(code, "<lead>: <code>. <fixed detail>.")`, the lead being "Turn not
/// started" or, for a turn that may have opened its run, "Turn stopped" (T13 m-c). `None` for
/// any other error: a failure after the run opened is already shown by the thread's failed run.
pub fn not_started_report(error: &str) -> Option<(&'static str, String)> {
    NOT_STARTED
        .iter()
        .find(|(m, _, _, _)| {
            error == *m
                || error
                    .strip_prefix(m)
                    .is_some_and(|rest| rest.starts_with(": "))
        })
        .map(|(_, code, lead, detail)| (*code, format!("{lead}: {code}. {detail}.")))
}

/// Text of a refused `secretId` (the turn's error after [`INVALID_SECRET_ID_ERROR`], and the
/// API's 400). It never repeats the value: a key pasted into the field would leak.
pub fn invalid_secret_id_message(vendor: NativeVendor) -> String {
    format!(
        "the {} key must be stored as {} or another BOT_ name in the bot settings",
        vendor.label(),
        vendor.vault_name()
    )
}

/// A vault entry a bot may use as its API key: the vendor's fixed entry
/// ([`NativeVendor::vault_name`]) or another `BOT_` name (upper-case letters, digits and `_`).
/// The vault also holds connector secrets (GitHub, voice...): none of them may leave as a
/// vendor key. Another vendor's fixed entry is refused: an xAI bot naming
/// `BOT_ANTHROPIC_API_KEY` (a vendor changed without its `secretId`) would send the Anthropic
/// key to api.x.ai. Empty is refused too: the apps default the field to the vendor's entry, so
/// an emptied field means "no key". [`check_native_engine`] applies it at creation, at update
/// and at the start of every turn.
pub fn valid_secret_id(vendor: NativeVendor, name: &str) -> bool {
    if name == vendor.vault_name() {
        return true;
    }
    if NativeVendor::ALL.iter().any(|v| v.vault_name() == name) {
        return false;
    }
    name.strip_prefix(BOT_SECRET_PREFIX).is_some_and(|rest| {
        !rest.is_empty()
            && rest
                .bytes()
                .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_')
    })
}

/// Why a native engine's settings are refused, with the code shared by the bots API's 400
/// (`code` of the error JSON) and the turn's error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EngineRefusal {
    /// The model is another vendor's, directly or through a user price row.
    ModelVendorMismatch,
    /// Neither the catalog nor a user price row prices the model.
    UnpricedModel,
    /// `secretId` fails [`valid_secret_id`].
    InvalidSecretId,
}

impl EngineRefusal {
    pub fn code(self) -> &'static str {
        match self {
            Self::ModelVendorMismatch => MODEL_VENDOR_ERROR,
            Self::UnpricedModel => UNPRICED_MODEL_ERROR,
            Self::InvalidSecretId => INVALID_SECRET_ID_ERROR,
        }
    }

    /// Fixed text after the code. It never repeats the model or `secretId` (the user's text).
    pub fn detail(self, vendor: NativeVendor) -> String {
        match self {
            Self::ModelVendorMismatch => {
                format!("the model is not one of {}'s models", vendor.label())
            }
            Self::UnpricedModel => "the model has no price; pick one from the list or add its \
                                    price in the usage settings"
                .to_string(),
            Self::InvalidSecretId => invalid_secret_id_message(vendor),
        }
    }

    /// The turn's error: `<code>: <detail>`.
    pub fn error(self, vendor: NativeVendor) -> String {
        format!("{}: {}", self.code(), self.detail(vendor))
    }
}

/// The local checks of a native engine, in this order: the model belongs to the vendor, it has
/// a price (catalog or `prices`, the user's rows), a price row does not lead to another
/// vendor's model, and `secret_id` is a key name the vendor may use. The bots API runs it when
/// an engine is written and the engine at the start of every turn (prices can change between
/// the two). Returns the model's rates.
pub fn check_native_engine(
    vendor: NativeVendor,
    model: &str,
    secret_id: &str,
    prices: &[fondation_usage::scan::ModelPrice],
) -> Result<cost::ModelRates, EngineRefusal> {
    let other_vendor = |m: &str| NativeVendor::of_model(m).is_some_and(|v| v != vendor);
    if other_vendor(model) {
        return Err(EngineRefusal::ModelVendorMismatch);
    }
    let (Some(price), Some(rates)) = (
        native_model_price_with(model, prices),
        rates_for(model, prices),
    ) else {
        return Err(EngineRefusal::UnpricedModel);
    };
    if other_vendor(&price.resolved_model) {
        return Err(EngineRefusal::ModelVendorMismatch);
    }
    if !valid_secret_id(vendor, secret_id) {
        return Err(EngineRefusal::InvalidSecretId);
    }
    Ok(rates)
}

/// The work of one native turn, run by the host in the bot's home thread:
/// `(run_id, events, cancel)`. `events` carries the thread rows; `cancel` fires when the host
/// stops the run.
pub type NativeJob = Box<
    dyn FnOnce(
            String,
            mpsc::Sender<ProviderEvent>,
            CancellationToken,
        ) -> BoxFuture<'static, TurnOutcome>
        + Send,
>;

/// The daemon side of a native turn: opens the run in the bot's home thread (its user message
/// is `entry_text`), runs `job` with the run's id, event channel and a child of `cancel`, and
/// returns the job's outcome (`Interrupted` when `cancel` fires first).
#[async_trait]
pub trait NativeRunHost: Send + Sync {
    async fn run(
        &self,
        bot: &Bot,
        entry_text: &str,
        cancel: CancellationToken,
        job: NativeJob,
    ) -> TurnOutcome;
}

/// Aborts a task when dropped.
struct AbortOnDrop(tokio::task::JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Builds the model client of a turn: `(vendor, API key, turn cancel)`.
pub type ClientFactory =
    Arc<dyn Fn(NativeVendor, String, CancellationToken) -> Arc<dyn ModelClient> + Send + Sync>;

/// Anthropic gets [`AnthropicClient`], xAI and OpenAI [`OpenAiCompatClient`], each at
/// [`base_url`] of its vendor.
pub fn default_client_factory() -> ClientFactory {
    factory_with(base_url)
}

/// [`default_client_factory`] with every vendor at `base` (tests: a fake vendor), without
/// reading the environment. Absent from release builds, like the base URL override.
#[cfg(any(test, debug_assertions))]
pub fn default_client_factory_at(base: String) -> ClientFactory {
    factory_with(move |_| base.clone())
}

fn factory_with(url: impl Fn(NativeVendor) -> String + Send + Sync + 'static) -> ClientFactory {
    Arc::new(move |vendor, key, cancel| -> Arc<dyn ModelClient> {
        match vendor {
            NativeVendor::Anthropic => Arc::new(AnthropicClient::new(url(vendor), key, cancel)),
            NativeVendor::Xai | NativeVendor::Openai => {
                Arc::new(OpenAiCompatClient::new(vendor, url(vendor), key, cancel))
            }
        }
    })
}

pub struct NativeEngineDeps {
    pub secrets: Arc<dyn SecretVault>,
    pub host: Arc<dyn NativeRunHost>,
    pub gate: Arc<dyn ToolGate>,
    pub store: Arc<FondationStore>,
    /// `~/.fondation/bots`: a bot's folder is `bots_root/<id>`.
    pub bots_root: PathBuf,
    /// The user's home folder (protected locations, `~` in paths). Not usable (empty when
    /// `HOME` is unset, `/`, inside the data dir: [`native_policy::usable_home`]): every turn
    /// fails with [`HOME_UNAVAILABLE_ERROR`].
    pub home: PathBuf,
    pub clients: ClientFactory,
}

/// The `"native"` turn engine. Build one per daemon: its [`CostLedger`] keeps unwritten amounts
/// for every turn.
pub struct NativeEngine {
    deps: NativeEngineDeps,
    ledger: Arc<CostLedger>,
}

impl NativeEngine {
    pub fn new(deps: NativeEngineDeps) -> Self {
        let ledger = Arc::new(CostLedger::new(deps.store.clone()));
        Self { deps, ledger }
    }

    /// The engine's cost ledger (today's spend of each bot).
    pub fn ledger(&self) -> &Arc<CostLedger> {
        &self.ledger
    }

    /// The bot's API key, `None` when the vault has none (or fails, or holds a blank value).
    /// `secret_id` is already checked by [`valid_secret_id`].
    async fn api_key(&self, bot: &Bot, vendor: NativeVendor, secret_id: &str) -> Option<String> {
        let name = secret_id.to_string();
        let vault = self.deps.secrets.clone();
        let got = tokio::task::spawn_blocking(move || vault.get(&name)).await;
        match got {
            Ok(Ok(Some(v))) if !v.trim().is_empty() => Some(v.trim().to_string()),
            Ok(Ok(_)) => None,
            Ok(Err(_)) | Err(_) => {
                // The vault's message may name the secret: it stays out of the log.
                tracing::warn!(bot_id = %bot.id, vendor = vendor.slug(), "bot_native_vault_failed");
                None
            }
        }
    }
}

#[async_trait]
impl TurnEngine for NativeEngine {
    async fn run_turn(&self, ctx: TurnContext) -> TurnOutcome {
        let BotEngine::Native {
            vendor,
            model,
            secret_id,
        } = ctx.bot.engine.clone()
        else {
            return TurnOutcome::Failed {
                error: ENGINE_MISMATCH_ERROR.into(),
            };
        };
        let bot_id = ctx.bot.id.clone();
        // Every check below is local and comes before the vault read and any request.
        if !valid_bot_id(&bot_id) {
            tracing::warn!(vendor = vendor.slug(), "bot_native_invalid_bot_id");
            return TurnOutcome::Failed {
                error: INVALID_BOT_ID_ERROR.into(),
            };
        }
        // Neither the log nor the error repeats `model`: it is the user's text.
        let fail = |event: &'static str, error: String| {
            tracing::warn!(bot_id = %bot_id, vendor = vendor.slug(), "{event}");
            TurnOutcome::Failed { error }
        };
        // Without a usable home folder the protected locations (`~/.ssh`...) cannot be placed.
        if !native_policy::usable_home(&self.deps.home, self.deps.store.data_dir()) {
            return fail(
                "bot_native_home_unavailable",
                format!("{HOME_UNAVAILABLE_ERROR}: the daemon has no usable home folder"),
            );
        }
        let prices = load_model_prices(&self.deps.store);
        let rates = match check_native_engine(vendor, &model, &secret_id, &prices) {
            Ok(rates) => rates,
            Err(refusal) => {
                let event = match refusal {
                    EngineRefusal::ModelVendorMismatch => "bot_native_model_vendor_mismatch",
                    EngineRefusal::UnpricedModel => "bot_native_unpriced_model",
                    EngineRefusal::InvalidSecretId => "bot_native_invalid_secret_id",
                };
                return fail(event, refusal.error(vendor));
            }
        };
        let Some(key) = self.api_key(&ctx.bot, vendor, &secret_id).await else {
            return fail(
                "bot_native_missing_key",
                format!(
                    "{MISSING_KEY_ERROR}: add the {} API key in the bot settings",
                    vendor.label()
                ),
            );
        };
        let bot_dir = self.deps.bots_root.join(&bot_id);
        let work_dir = bot_dir.join("work");
        let cfg = LoopConfig {
            vendor,
            model: model.clone(),
            system: system_prompt(&ctx, vendor, &bot_dir, &work_dir),
            catalog: catalog_for(vendor),
            bot_dir,
            work_dir,
            home: self.deps.home.clone(),
            roots: ProtectedRoots::load(&self.deps.home, self.deps.store.data_dir()),
            origin: ctx.entry.origin,
            rates,
            // `BotLimits` holds dollars; the loop compares in cents (`limit_cents`).
            max_cost_usd_per_day: ctx.bot.limits.max_cost_usd_per_day,
        };
        // A message from another bot (P4) starts with the team preamble: it is data.
        let entry_text = match crate::team::entry_context(
            &crate::store::BotStore::new(self.deps.store.clone()),
            &ctx.entry,
        ) {
            Some(t) => t.turn_text(&first_user_message(&ctx.entry)),
            None => first_user_message(&ctx.entry),
        };
        tracing::info!(
            bot_id = %bot_id,
            vendor = vendor.slug(),
            model = %model,
            "bot_native_turn_start"
        );

        let redactor = Redactor::new([key.as_str()]);
        let clients = self.deps.clients.clone();
        let gate = self.deps.gate.clone();
        let ledger = self.ledger.clone();
        let bot = ctx.bot.clone();
        let inbox_id = ctx.entry.id.clone();
        let thread_id = ctx.bot.home_thread_id.clone();
        let first_user = entry_text.clone();
        let turn_cancel = ctx.cancel.clone();
        let job: NativeJob = Box::new(move |run_id, events, host_cancel| {
            Box::pin(async move {
                // Either the turn's token (stop, duration limit) or the host's ends the run.
                let cancel = turn_cancel.child_token();
                let watch = cancel.clone();
                // Aborted on drop: the host may drop this future before it ends.
                let _watcher = AbortOnDrop(tokio::spawn(async move {
                    tokio::select! {
                        () = host_cancel.cancelled() => watch.cancel(),
                        () = watch.cancelled() => {}
                    }
                }));
                let client = clients(vendor, key, cancel.clone());
                let turn = NativeTurnRef {
                    bot,
                    inbox_id,
                    thread_id,
                    run_id,
                    redactor,
                };
                let now_ms = || chrono::Utc::now().timestamp_millis();
                let deps = LoopDeps {
                    client: client.as_ref(),
                    gate: gate.as_ref(),
                    ledger: ledger.as_ref(),
                    events: &events,
                    now_ms: &now_ms,
                };
                run_loop(&cfg, &turn, first_user, deps, &cancel).await
            })
        });
        self.deps
            .host
            .run(&ctx.bot, &entry_text, ctx.cancel.clone(), job)
            .await
    }
}

#[cfg(test)]
mod not_started_tests {
    use super::*;

    #[test]
    fn reports_use_a_fixed_detail_per_code() {
        let cases = [
            (
                "missing_api_key: add the OpenAI API key in the bot settings",
                "missing_api_key",
                "Turn not started: missing_api_key. Add the vendor's API key in the bot settings.",
            ),
            (
                "model_vendor_mismatch: the model is not one of Anthropic's models",
                "model_vendor_mismatch",
                "Turn not started: model_vendor_mismatch. Pick one of the vendor's models in the bot settings.",
            ),
            (
                "invalid_bot_id",
                "invalid_bot_id",
                "Turn not started: invalid_bot_id. The bot's id is not valid; create the bot again.",
            ),
            (
                "engine not available",
                "engine_not_available",
                "Turn not started: engine_not_available. This daemon cannot run the bot's engine; update Fondation.",
            ),
            (
                "engine panicked",
                "engine_panicked",
                "Turn stopped: engine_panicked. The engine stopped on an internal error; try again, and see the daemon log if it repeats.",
            ),
            (
                "native_turn_lost",
                "native_turn_lost",
                "Turn stopped: native_turn_lost. The turn stopped on an internal error; try again, and see the daemon log if it repeats.",
            ),
        ];
        for (error, code, report) in cases {
            assert_eq!(
                not_started_report(error),
                Some((code, report.to_string())),
                "{error}"
            );
        }
    }

    #[test]
    fn daemon_text_never_reaches_a_report() {
        // The detail after the code is the daemon's text (an orchestrator error, a path...):
        // the report keeps the code's fixed detail only.
        let (code, report) =
            not_started_report("native_turn_not_sent: Thread busy: /Users/q/secret-project")
                .unwrap();
        assert_eq!(code, NATIVE_TURN_NOT_SENT);
        assert!(
            !report.contains("secret-project") && !report.contains("busy"),
            "{report}"
        );
        for code in NOT_STARTED.iter().map(|e| e.0) {
            let (_, report) = not_started_report(&format!("{code}: LEAK")).unwrap();
            assert!(!report.contains("LEAK"), "{report}");
        }
    }

    #[test]
    fn other_failures_get_no_report() {
        for error in [
            "refusal: unspecified",
            "missing_api_key_x: y",
            "Stopped: unexpected stop reason pause",
            "engine not available yet",
            "",
        ] {
            assert_eq!(not_started_report(error), None, "{error}");
        }
    }
}
