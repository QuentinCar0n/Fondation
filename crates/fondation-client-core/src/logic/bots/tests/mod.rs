//! The cases of the Swift tests (`Bot*Tests`, `StopHotkeyTests`, `FondationBotActivityTests`),
//! then cases written from the Swift code for the rules without one.

mod day;
mod edit;
mod models;
mod page;
mod routes;

use serde_json::{Value, json};

use super::*;

fn bot_json() -> Value {
    json!({ "id": "bot_1", "name": "Scout", "avatar": "S", "persona": "p",
        "engine": { "kind": "provider", "providerInstanceId": "claude", "model": "opus" },
        "mode": "auto", "workspace": { "kind": "session" },
        "policy": { "allowedApps": ["com.apple.Safari"], "allowedFolders": ["/tmp"],
            "approvalTimeoutSecs": 1800, "autoResume": true },
        "limits": { "maxTurnSecs": 1800, "maxActionsPerTurn": 300, "maxCostUsdPerDay": 5.0 },
        "homeThreadId": "thr_1", "status": "waiting_approval", "statusReason": null,
        "createdAt": 10, "updatedAt": 20, "pending": 2, "screenHolder": "bot_1" })
}

fn bot() -> Bot {
    bot_record(bot_json().to_string()).unwrap()
}

fn with_status(status: BotStatus) -> Bot {
    Bot { status, ..bot() }
}

fn unknown(raw: &str) -> BotStatus {
    BotStatus::Unknown { raw: raw.into() }
}

fn some(s: &str) -> Option<String> {
    Some(s.into())
}

fn body(plan: &crate::logic::plan::CallPlan) -> Value {
    serde_json::from_str(plan.body.as_deref().unwrap_or("null")).unwrap()
}
