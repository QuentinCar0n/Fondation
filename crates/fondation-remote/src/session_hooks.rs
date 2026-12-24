//! The Fondation MCP servers of a turn, as hooks (plan task 1.7c): the core asks
//! `Hooks::session_mcp` and never names a feature.
//!
//! Registered once per runtime, in the order agents always saw the servers: browser, devices,
//! (the bot's servers), device connectors, OnePass, secrets, memory, widgets, health, mail, then the
//! rules of what an agent shows in the chat (a note, no server) and the coordinator. The bots
//! decorator gives a bot home thread its own primary endpoint and its servers after the
//! devices; a webhook turn of a bot gets the bot's servers alone, with no primary endpoint
//! (Ruling I10).

use std::sync::{Arc, Weak};

use fondation_ext_api::{Hooks, SessionMcpProvider, TurnCtx, TurnDecoration, TurnDecorator};
use fondation_providers::SessionMcp;

use crate::{
    FondationRuntime, agent_browser, agent_devices, apple_mail, bots_glue, coordinator_mcp,
    device_connectors, health, memory_backup, secret_mcp, widgets,
};

/// Which server a [`Provider`] adds.
#[derive(Clone, Copy)]
enum Kind {
    Browser,
    Devices,
    DeviceConnectors,
    OnePass,
    Secrets,
    Memory,
    Widgets,
    Health,
    Mail,
    Visuals,
    Agents,
}

struct Provider {
    kind: Kind,
    rt: Weak<FondationRuntime>,
}

impl SessionMcpProvider for Provider {
    fn id(&self) -> &str {
        match self.kind {
            Kind::Browser => "browser",
            Kind::Devices => "devices",
            Kind::DeviceConnectors => "device-connectors",
            Kind::OnePass => "onepass",
            Kind::Secrets => "secrets",
            Kind::Memory => "memory",
            Kind::Widgets => "widgets",
            Kind::Health => "health",
            Kind::Mail => "apple-mail",
            Kind::Visuals => "visuals",
            Kind::Agents => "agents",
        }
    }

    fn session_mcp(&self, ctx: &TurnCtx) -> SessionMcp {
        let Some(rt) = self.rt.upgrade() else {
            return SessionMcp::default();
        };
        let thread_id = ctx.thread_id.as_str();
        match self.kind {
            Kind::Browser => agent_browser::session_for(&rt, thread_id),
            Kind::Devices => agent_devices::session_for(&rt, thread_id),
            Kind::DeviceConnectors => SessionMcp {
                servers: device_connectors::session_server(ctx.http_port, thread_id)
                    .into_iter()
                    .collect(),
                notes: Vec::new(),
            },
            // Passwords > OnePass on: its own stdio relay, same command as
            // `onepass-mcp install`; OnePass pairs and approves the agent.
            Kind::OnePass => match device_connectors::onepass_session_server() {
                Some(server) => SessionMcp {
                    servers: vec![server],
                    notes: vec![device_connectors::password_sources::ONEPASS_NOTE.into()],
                },
                None => SessionMcp::default(),
            },
            // `request_secret`: every chat, bot, automation and scheduled task (#2).
            Kind::Secrets => secret_mcp::session_for(ctx),
            // Conversation backup as memory, and the project's MEMORY.md when "Use memory in
            // new threads" is on.
            Kind::Memory => memory_backup::session_for(&rt, thread_id),
            Kind::Widgets => widgets::mcp::session_for(ctx.http_port, thread_id),
            // Only while Health is on and a category is allowed.
            Kind::Health => health::mcp::session_for(
                &health::shared(rt.store.data_dir()),
                ctx.http_port,
                thread_id,
            ),
            // Only while the Apple Mail connector is on.
            Kind::Mail => apple_mail::session_for(&rt, ctx.http_port, thread_id),
            // #32: the same short design rules for every provider. The native bots engine, which
            // has no session, puts them in its system prompt.
            Kind::Visuals => SessionMcp {
                servers: Vec::new(),
                notes: vec![fondation_mcp::visual_tools::DESIGN_RULES.into()],
            },
            // A coordinator chat (#12): `fondation-agents` and the coordinator note.
            Kind::Agents => coordinator_mcp::session_for(&rt, ctx),
        }
    }
}

/// Bot home threads: `fondation-computer`, the bot's notes and its own primary endpoint.
struct BotsDecorator {
    rt: Weak<FondationRuntime>,
}

impl TurnDecorator for BotsDecorator {
    fn decorate(&self, ctx: &TurnCtx) -> Option<TurnDecoration> {
        let rt = self.rt.upgrade()?;
        let bot = bots_glue::session_for_turn(&rt, &ctx.thread_id);
        if !bot.webhook && !bot.bot_home && bot.session.is_empty() {
            return None;
        }
        Some(TurnDecoration {
            mcp_endpoint_url: bot.primary_mcp_url(ctx.http_port, &ctx.thread_id),
            session: bot.session,
            exclusive: bot.webhook,
            after_provider: Some("devices".into()),
        })
    }
}

/// Registers the decorator and the providers, in order.
pub(crate) fn install(rt: &Arc<FondationRuntime>, hooks: &mut Hooks) {
    let weak = Arc::downgrade(rt);
    hooks.add_decorator(Arc::new(BotsDecorator { rt: weak.clone() }));
    for kind in [
        Kind::Browser,
        Kind::Devices,
        Kind::DeviceConnectors,
        Kind::OnePass,
        Kind::Secrets,
        Kind::Memory,
        Kind::Widgets,
        Kind::Health,
        Kind::Mail,
        Kind::Visuals,
        Kind::Agents,
    ] {
        hooks.add_provider(Arc::new(Provider {
            kind,
            rt: weak.clone(),
        }));
    }
}
