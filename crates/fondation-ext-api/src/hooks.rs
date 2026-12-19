//! Hook traits the core calls at fixed points of a command, a message, a turn and an event.
//!
//! Every list keeps its registration order: the first guard that denies wins, session MCP
//! providers merge in the order they were registered, listeners run in order.

use std::path::PathBuf;
use std::sync::Arc;

use fondation_orchestrator::OrchestratorState;
use fondation_protocol::{
    CommandEnvelope, CommandReceipt, DomainEvent, OrchestrationCommand, OutboxEffect,
};
use fondation_providers::SessionMcp;

/// What a turn hook knows about the turn about to start.
#[derive(Debug, Clone, Default)]
pub struct TurnCtx {
    pub thread_id: String,
    pub project_id: String,
    /// Origin of the link that started the turn, when a client sent one.
    pub link_origin: Option<String>,
    /// Port of the daemon's HTTP server, for MCP endpoint URLs.
    pub http_port: u16,
    pub data_dir: PathBuf,
    /// The turn runs inside the daemon (native bot turn): no MCP session at all.
    pub native: bool,
}

/// Answer of a [`CommandGuard`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GuardDecision {
    Allow,
    /// Refused, with the wire error string clients already know.
    Deny(String),
}

/// Refuses a command before the orchestrator decides it.
pub trait CommandGuard: Send + Sync {
    fn guard(&self, state: &OrchestratorState, cmd: &OrchestrationCommand) -> GuardDecision;

    /// Whether the guard also runs on commands an extension's own runtime dispatches (for
    /// example the bots runtime creating a bot's project). `false` reserves something to that
    /// runtime.
    fn applies_to_internal(&self) -> bool {
        true
    }
}

/// Answer of a [`MessageInterceptor`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Intercept {
    Pass,
    /// The extension handled the message: the core starts no turn for it.
    Handled,
}

/// Sees a user message, or a whole command, before the core decides it.
pub trait MessageInterceptor: Send + Sync {
    /// A user message about to start a turn.
    fn intercept(&self, _thread_id: &str, _text: &str) -> Intercept {
        Intercept::Pass
    }

    /// A whole command, before the dispatch lock. `Some(Ok(receipt))`: the extension handled
    /// it (for example a message into a bot's inbox) and the core decides nothing;
    /// `Some(Err(reason))`: refused with the wire string clients know; `None`: the core goes
    /// on. `internal` is true for commands an extension's own runtime dispatches.
    fn intercept_command(
        &self,
        _envelope: &CommandEnvelope,
        _internal: bool,
    ) -> Option<Result<CommandReceipt, String>> {
        None
    }
}

/// What a [`TurnDecorator`] gives one turn.
#[derive(Debug, Clone, Default)]
pub struct TurnDecoration {
    /// Primary Fondation MCP endpoint of the turn. `None` means no primary server (for example
    /// a bot webhook turn).
    pub mcp_endpoint_url: Option<String>,
    /// Servers and notes the decorator adds.
    pub session: SessionMcp,
    /// The turn gets `session` alone: no provider runs (Ruling I10, bot webhook turns).
    pub exclusive: bool,
    /// Id of the provider after which `session` is inserted. `None` appends it after every
    /// provider. Keeps the server order agents saw before the hooks existed.
    pub after_provider: Option<String>,
}

/// Shapes a whole turn: primary endpoint, extra servers, or an exclusive session.
pub trait TurnDecorator: Send + Sync {
    fn decorate(&self, ctx: &TurnCtx) -> Option<TurnDecoration>;
}

/// Adds MCP servers and notes to every non-native turn.
pub trait SessionMcpProvider: Send + Sync {
    fn id(&self) -> &str;
    fn session_mcp(&self, ctx: &TurnCtx) -> SessionMcp;
}

/// Refuses client writes to some kv keys (keys an extension owns).
pub trait KvGuard: Send + Sync {
    fn refuses_client_write(&self, key: &str) -> bool;
}

/// Id prefixes an extension reserves (projects and cards the core must not pick or show as
/// ordinary ones).
pub trait Namespaces: Send + Sync {
    fn reserved_project_prefixes(&self) -> &[&'static str] {
        &[]
    }
    fn reserved_card_prefixes(&self) -> &[&'static str] {
        &[]
    }
}

/// Runs after an event or an effect is committed. Never inside the store transaction: a
/// listener failure never rolls back an event.
pub trait EventListener: Send + Sync {
    fn on_event(&self, _seq: u64, _ev: &DomainEvent) {}
    fn on_effect(&self, _eff: &OutboxEffect) {}
}

/// Every hook registered by the assembly, in registration order.
#[derive(Default)]
pub struct Hooks {
    guards: Vec<Arc<dyn CommandGuard>>,
    interceptors: Vec<Arc<dyn MessageInterceptor>>,
    decorators: Vec<Arc<dyn TurnDecorator>>,
    providers: Vec<Arc<dyn SessionMcpProvider>>,
    kv_guards: Vec<Arc<dyn KvGuard>>,
    namespaces: Vec<Arc<dyn Namespaces>>,
    listeners: Vec<Arc<dyn EventListener>>,
}

impl Hooks {
    pub fn add_guard(&mut self, g: Arc<dyn CommandGuard>) {
        self.guards.push(g);
    }
    pub fn add_interceptor(&mut self, i: Arc<dyn MessageInterceptor>) {
        self.interceptors.push(i);
    }
    pub fn add_decorator(&mut self, d: Arc<dyn TurnDecorator>) {
        self.decorators.push(d);
    }
    pub fn add_provider(&mut self, p: Arc<dyn SessionMcpProvider>) {
        self.providers.push(p);
    }
    pub fn add_kv_guard(&mut self, k: Arc<dyn KvGuard>) {
        self.kv_guards.push(k);
    }
    pub fn add_namespaces(&mut self, n: Arc<dyn Namespaces>) {
        self.namespaces.push(n);
    }
    pub fn add_listener(&mut self, l: Arc<dyn EventListener>) {
        self.listeners.push(l);
    }

    /// The first guard that denies wins, in registration order.
    pub fn guard(&self, s: &OrchestratorState, c: &OrchestrationCommand) -> GuardDecision {
        self.guard_as(s, c, false)
    }

    /// [`Hooks::guard`] for a command from a client (`internal == false`) or from an extension's
    /// own runtime (`internal == true`, guards that do not apply to it are skipped).
    pub fn guard_as(
        &self,
        s: &OrchestratorState,
        c: &OrchestrationCommand,
        internal: bool,
    ) -> GuardDecision {
        for g in &self.guards {
            if internal && !g.applies_to_internal() {
                continue;
            }
            if let GuardDecision::Deny(why) = g.guard(s, c) {
                return GuardDecision::Deny(why);
            }
        }
        GuardDecision::Allow
    }

    /// Primary endpoint and session of one turn.
    ///
    /// A native turn gets nothing. The first decorator that answers gives the endpoint; an
    /// exclusive decoration is the whole session. Otherwise providers merge in registration
    /// order and the decoration's servers and notes join after `after_provider` (or at the
    /// end). Without a decoration the endpoint is the plain `/mcp`.
    pub fn session_mcp(&self, ctx: &TurnCtx) -> (Option<String>, SessionMcp) {
        if ctx.native {
            return (None, SessionMcp::default());
        }
        let decoration = self.decorators.iter().find_map(|d| d.decorate(ctx));
        let endpoint = match &decoration {
            Some(d) => d.mcp_endpoint_url.clone(),
            None => Some(format!("http://127.0.0.1:{}/mcp", ctx.http_port)),
        };
        if let Some(d) = &decoration
            && d.exclusive
        {
            return (endpoint, d.session.clone());
        }
        let mut out = SessionMcp::default();
        let mut placed = false;
        let place = |out: &mut SessionMcp| {
            if let Some(d) = &decoration {
                out.servers.extend(d.session.servers.iter().cloned());
                out.notes.extend(d.session.notes.iter().cloned());
            }
        };
        let after = decoration.as_ref().and_then(|d| d.after_provider.clone());
        for p in &self.providers {
            let s = p.session_mcp(ctx);
            out.servers.extend(s.servers);
            out.notes.extend(s.notes);
            if !placed && after.as_deref() == Some(p.id()) {
                place(&mut out);
                placed = true;
            }
        }
        if !placed {
            place(&mut out);
        }
        (endpoint, out)
    }

    /// Some extension owns `key`: clients may not write it.
    pub fn kv_refused(&self, key: &str) -> bool {
        self.kv_guards.iter().any(|k| k.refuses_client_write(key))
    }

    /// The first interceptor that handles the message wins.
    pub fn intercept(&self, thread_id: &str, text: &str) -> Intercept {
        for i in &self.interceptors {
            if i.intercept(thread_id, text) == Intercept::Handled {
                return Intercept::Handled;
            }
        }
        Intercept::Pass
    }

    /// The interceptors, in registration order, for a caller that runs them without holding
    /// the hooks lock (an interceptor may dispatch a command itself).
    pub fn interceptors(&self) -> Vec<Arc<dyn MessageInterceptor>> {
        self.interceptors.clone()
    }

    /// The first interceptor that answers a command wins (see
    /// [`MessageInterceptor::intercept_command`]).
    pub fn intercept_command(
        &self,
        envelope: &CommandEnvelope,
        internal: bool,
    ) -> Option<Result<CommandReceipt, String>> {
        self.interceptors
            .iter()
            .find_map(|i| i.intercept_command(envelope, internal))
    }

    /// `id` starts with a project prefix an extension reserved.
    pub fn is_reserved_project(&self, id: &str) -> bool {
        self.namespaces.iter().any(|n| {
            n.reserved_project_prefixes()
                .iter()
                .any(|p| id.starts_with(p))
        })
    }

    /// `id` starts with a card prefix an extension reserved.
    pub fn is_reserved_card(&self, id: &str) -> bool {
        self.namespaces
            .iter()
            .any(|n| n.reserved_card_prefixes().iter().any(|p| id.starts_with(p)))
    }

    /// Calls every listener with a committed event, in registration order.
    pub fn on_event(&self, seq: u64, ev: &DomainEvent) {
        for l in &self.listeners {
            l.on_event(seq, ev);
        }
    }

    /// Calls every listener with a committed effect, in registration order.
    pub fn on_effect(&self, eff: &OutboxEffect) {
        for l in &self.listeners {
            l.on_effect(eff);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_providers::SessionMcpServer;

    struct G(GuardDecision);
    impl CommandGuard for G {
        fn guard(&self, _: &OrchestratorState, _: &OrchestrationCommand) -> GuardDecision {
            self.0.clone()
        }
    }

    struct P(&'static str);
    impl SessionMcpProvider for P {
        fn id(&self) -> &str {
            self.0
        }
        fn session_mcp(&self, _: &TurnCtx) -> SessionMcp {
            SessionMcp {
                servers: vec![server(self.0)],
                notes: vec![],
            }
        }
    }

    struct D(TurnDecoration);
    impl TurnDecorator for D {
        fn decorate(&self, _: &TurnCtx) -> Option<TurnDecoration> {
            Some(self.0.clone())
        }
    }

    fn server(name: &str) -> SessionMcpServer {
        SessionMcpServer {
            name: name.into(),
            ..Default::default()
        }
    }

    fn names(s: &SessionMcp) -> Vec<String> {
        s.servers.iter().map(|s| s.name.clone()).collect()
    }

    // Any command works: the fake guards ignore it.
    fn any_command() -> OrchestrationCommand {
        OrchestrationCommand::DeleteThread {
            thread_id: "t".into(),
        }
    }

    #[test]
    fn first_deny_wins_in_registration_order() {
        let mut h = Hooks::default();
        h.add_guard(Arc::new(G(GuardDecision::Allow)));
        h.add_guard(Arc::new(G(GuardDecision::Deny("a".into()))));
        h.add_guard(Arc::new(G(GuardDecision::Deny("b".into()))));
        let st = OrchestratorState::default();
        assert_eq!(
            h.guard(&st, &any_command()),
            GuardDecision::Deny("a".into())
        );
    }

    #[test]
    fn exclusive_decoration_drops_other_providers() {
        let mut h = Hooks::default();
        h.add_provider(Arc::new(P("p1")));
        h.add_provider(Arc::new(P("p2")));
        h.add_decorator(Arc::new(D(TurnDecoration {
            mcp_endpoint_url: None,
            session: SessionMcp {
                servers: vec![server("bot")],
                notes: vec![],
            },
            exclusive: true,
            after_provider: None,
        })));
        let (url, s) = h.session_mcp(&TurnCtx::default());
        assert_eq!(url, None);
        assert_eq!(names(&s), vec!["bot"]);
    }

    #[test]
    fn providers_merge_in_registration_order() {
        let mut h = Hooks::default();
        h.add_provider(Arc::new(P("p1")));
        h.add_provider(Arc::new(P("p2")));
        let ctx = TurnCtx {
            http_port: 7,
            ..Default::default()
        };
        let (url, s) = h.session_mcp(&ctx);
        assert_eq!(url.as_deref(), Some("http://127.0.0.1:7/mcp"));
        assert_eq!(names(&s), vec!["p1", "p2"]);
    }

    #[test]
    fn decoration_joins_after_its_provider() {
        let mut h = Hooks::default();
        h.add_provider(Arc::new(P("browser")));
        h.add_provider(Arc::new(P("devices")));
        h.add_provider(Arc::new(P("connectors")));
        h.add_decorator(Arc::new(D(TurnDecoration {
            mcp_endpoint_url: Some("x".into()),
            session: SessionMcp {
                servers: vec![server("bot")],
                notes: vec![],
            },
            exclusive: false,
            after_provider: Some("devices".into()),
        })));
        let (_, s) = h.session_mcp(&TurnCtx::default());
        assert_eq!(names(&s), vec!["browser", "devices", "bot", "connectors"]);
    }

    #[test]
    fn native_turn_gets_nothing() {
        let mut h = Hooks::default();
        h.add_provider(Arc::new(P("p1")));
        let ctx = TurnCtx {
            native: true,
            ..Default::default()
        };
        let (url, s) = h.session_mcp(&ctx);
        assert!(url.is_none());
        assert!(s.is_empty());
    }
}
