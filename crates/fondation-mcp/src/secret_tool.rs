//! `request_secret`: one name, text and schema for the session server of the agents
//! (`fondation-secrets`), for the native bots engine and for `/mcp`.

use serde_json::{Value, json};

pub const NAME: &str = "request_secret";

pub const DESC: &str = "Get a secret you need (label, reason, url, item, fields, delivery secretRef|file, timeoutMs). Fondation looks in the user's password managers first and asks the user to approve the use; only a secret nobody saved is typed in a private card. Give url for a site's login, and item (title) when you know the saved item. Waits for the answer; returns a one-use secretRef, a file, or files, never the value. Other statuses say what to do in note: declined, timed_out, source_unavailable, use_manager, site_mismatch.";

/// The rule every agent gets with the tool.
pub const NOTE: &str = "When you need a password, an API key, a token or another secret, call `request_secret` (fondation-secrets) if you have it. It looks in the user's password managers and asks the user to approve the use. Never ask for a secret in a message or in a question, and never print, log or commit one.";

/// The same rule for a native bot: its values always come as files.
pub const NATIVE_NOTE: &str = "When you need a password, an API key, a token or another secret, call request_secret. It looks in the user's password managers and asks the user to approve the use, and gives the path of a file: read it only inside the shell command that needs it. Never ask for a secret in a message, and never print or save one.";

/// The longest a request can wait.
pub const MAX_WAIT_MS: u64 = 600_000;

pub fn input_schema() -> Value {
    let text = |d: &str| json!({ "type": "string", "description": d });
    json!({
        "type": "object",
        "properties": {
            "label": text("What the secret is, as the user would name it: \"Stripe API key\"."),
            "reason": text("Why you need it, in a few words. The user reads it on the card."),
            "url": text("The https address of the sign-in page, for a login of a site."),
            "item": text("Title or id of the saved item, when you know it."),
            "fields": {
                "type": "array",
                "minItems": 1,
                "maxItems": 8,
                "description": "Several values asked together (a user name and a password). Leave out for one value.",
                "items": {
                    "type": "object",
                    "properties": {
                        "name": text("Letters, digits and _: the key of the value in the answer."),
                        "label": text("What the user reads."),
                        "placeholder": text("An example, never a real value."),
                        "secret": { "type": "boolean", "description": "false for a value that can be shown, such as an email." }
                    },
                    "required": ["name", "label"]
                }
            },
            "delivery": {
                "type": "string",
                "enum": ["secretRef", "file"],
                "description": "secretRef (default): a one-use reference for preview_act of fondation-browser. file: the path of a private file, for a command."
            },
            "timeoutMs": {
                "type": "integer",
                "minimum": 1_000,
                "maximum": MAX_WAIT_MS,
                "description": "How long to wait for the user. Default: 10 minutes."
            }
        },
        "required": ["label", "reason"]
    })
}

/// `(name, description, input schema)` for the native bots engine, which has no MCP session and no
/// browser tools: no `delivery`.
pub fn native_spec() -> (&'static str, &'static str, Value) {
    let mut schema = input_schema();
    if let Some(p) = schema["properties"].as_object_mut() {
        p.remove("delivery");
    }
    schema["additionalProperties"] = json!(false);
    let desc = "Get a secret you need. Fondation looks in the user's password managers first and asks the user to approve the use; only a secret nobody saved is typed in a private card. Waits for the answer; returns the path of a private file, never the value.";
    (NAME, desc, schema)
}
