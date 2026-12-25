//! The arguments of a tool call as its approval card and its row in the chat show them: whole, with
//! "hidden" in the place of a value whose name says that it is a secret. The name stays, so the person sees that a
//! secret is passed. Only the card and the row read this text: the tool gets its arguments unchanged.

use serde_json::{Map, Value, json};

/// What the card shows in the place of a secret value.
pub const HIDDEN: &str = "hidden";

/// Words that name a secret, alone or in a longer name (`api_token`, `clientSecret`).
const SECRET: [&str; 21] = [
    "token",
    "secret",
    "secrets",
    "password",
    "passwords",
    "passwd",
    "passphrase",
    "passcode",
    "authorization",
    "bearer",
    "cookie",
    "cookies",
    "credential",
    "credentials",
    "apikey",
    "accesskey",
    "secretkey",
    "privatekey",
    "accesstoken",
    "authtoken",
    "clientsecret",
];
/// A name that ends with one of these is about a secret and does not hold it (`token_limit`).
const ABOUT: [&str; 14] = [
    "count", "limit", "budget", "usage", "type", "length", "size", "name", "names", "policy",
    "url", "uri", "path", "file",
];

/// The words of a name, in lower case: `maxTokens`, `MAX_TOKENS` and `max-tokens` are the same.
fn words(name: &str) -> Vec<String> {
    let chars: Vec<char> = name.chars().collect();
    let mut out = vec![String::new()];
    for (i, c) in chars.iter().enumerate() {
        let before = i.checked_sub(1).map(|b| chars[b]);
        let after = chars.get(i + 1);
        let starts = c.is_uppercase()
            && before.is_some_and(|b| !b.is_uppercase() || after.is_some_and(|a| a.is_lowercase()));
        if starts || !c.is_alphanumeric() {
            out.push(String::new());
        }
        if c.is_alphanumeric()
            && let Some(word) = out.last_mut()
        {
            word.extend(c.to_lowercase());
        }
    }
    out.retain(|w| !w.is_empty());
    out
}

/// Words that make a "key" a secret (`api_key`), and "keys" and "tokens" too (`access_tokens`).
const KEY_OF: [&str; 10] = [
    "api",
    "access",
    "refresh",
    "auth",
    "secret",
    "private",
    "session",
    "signing",
    "encryption",
    "master",
];
/// A value under a plain "key" that is this long, without a space, is a secret.
const LONG: usize = 16;

/// True when the name alone says that its value is a secret. "keyboard" and "max_tokens" do not.
fn is_secret(name: &str) -> bool {
    let words = words(name);
    let about = words.last().is_some_and(|w| ABOUT.contains(&w.as_str()));
    let paired = words.windows(2).any(|w| {
        KEY_OF.contains(&w[0].as_str()) && ["key", "keys", "tokens"].contains(&w[1].as_str())
    });
    !about && (paired || words.iter().any(|w| SECRET.contains(&w.as_str())))
}

/// A plain "key" is a key to press as often as a secret ("Enter", "cmd+q"): its value tells.
fn is_key(name: &str) -> bool {
    words(name).last().is_some_and(|w| w == "key")
}

fn looks_secret(value: &Value) -> bool {
    match value {
        Value::String(s) => {
            s.contains("PRIVATE KEY")
                || (s.chars().count() >= LONG && !s.contains(char::is_whitespace))
        }
        Value::Array(list) => list.iter().any(looks_secret),
        Value::Object(object) => object.values().any(looks_secret),
        _ => false,
    }
}

/// True when the card and the row show "hidden" for this value.
fn hides(name: &str, value: &Value) -> bool {
    !is_unset(value) && (is_secret(name) || (is_key(name) && looks_secret(value)))
}

fn is_unset(value: &Value) -> bool {
    match value {
        Value::Null | Value::Bool(_) => true,
        Value::String(s) => s.is_empty(),
        Value::Array(a) => a.is_empty(),
        Value::Object(o) => o.is_empty(),
        Value::Number(_) => false,
    }
}

/// The label of `{ "name": "API_TOKEN", "value": "..." }`: the field that holds it, and its text.
fn label(object: &Map<String, Value>) -> Option<(&'static str, &str)> {
    object.get("value")?;
    ["name", "key"]
        .into_iter()
        .find_map(|k| Some((k, object.get(k)?.as_str()?)))
}

/// `value` with each secret in it replaced, at every depth.
pub fn masked(value: &Value) -> Value {
    match value {
        Value::Object(object) => {
            let label = label(object);
            let entry = |(name, value): (&String, &Value)| {
                let secret = match label {
                    Some((field, _)) if field == name => false,
                    Some((_, text)) if name == "value" => hides(text, value),
                    _ => hides(name, value),
                };
                let shown = if secret { json!(HIDDEN) } else { masked(value) };
                (name.clone(), shown)
            };
            Value::Object(object.iter().map(entry).collect())
        }
        Value::Array(list) => Value::Array(list.iter().map(masked).collect()),
        // Arguments written as text.
        Value::String(text) if text.trim_start().starts_with(['{', '[']) => {
            match serde_json::from_str::<Value>(text) {
                Ok(inner) if masked(&inner) != inner => json!(masked(&inner).to_string()),
                _ => value.clone(),
            }
        }
        // `["API_TOKEN=..."]`, as variables are often listed.
        Value::String(text) => match text.split_once('=') {
            Some((name, rest))
                if !rest.is_empty()
                    && !name.contains(char::is_whitespace)
                    && !name.contains(['/', '?', '&', ':'])
                    && hides(name, &json!(rest)) =>
            {
                json!(format!("{name}={HIDDEN}"))
            }
            _ => value.clone(),
        },
        _ => value.clone(),
    }
}

/// The arguments in one text. None when there are none.
pub fn text(arguments: &Value) -> Option<String> {
    (!arguments.is_null() && *arguments != json!({})).then(|| masked(arguments).to_string())
}

/// The arguments as the row of the tool shows them in the chat. Empty when there are none.
pub fn row_text(arguments: &Value) -> String {
    match masked(arguments) {
        Value::Null => String::new(),
        Value::String(text) => text,
        shown => shown.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_secret_shows_its_name_and_not_its_value() {
        for name in [
            "token",
            "secret",
            "password",
            "authorization",
            "Authorization",
            "cookie",
            "Set-Cookie",
            "credential",
            "credentials",
            "api_key",
            "apiKey",
            "APIKey",
            "API_KEY",
            "x-api-key",
            "apikey",
            "accessToken",
            "access_tokens",
            "client_secret",
            "dbPassword",
        ] {
            for value in [
                json!("example"),
                json!(1234),
                json!(["example"]),
                json!({ "a": "example" }),
            ] {
                assert_eq!(
                    masked(&json!({ name: value })),
                    json!({ name: "hidden" }),
                    "{name}"
                );
            }
        }
    }

    #[test]
    fn a_name_that_only_looks_like_one_keeps_its_value() {
        for name in [
            "keyboard",
            "keywords",
            "keys",
            "key",
            "sort_key",
            "monkey",
            "max_tokens",
            "maxTokens",
            "MAX_TOKENS",
            "token_limit",
            "tokenizer",
            "password_length",
            "secretary",
            "author",
            "cookie_policy",
            "secret_name",
            "path",
        ] {
            let args = json!({ name: "example" });
            assert_eq!(masked(&args), args, "{name}");
        }
    }

    #[test]
    fn a_plain_key_is_a_secret_when_its_value_is_long_and_without_a_space() {
        let shown = |v: &str| {
            masked(&json!({ "key": v }))["key"]
                .as_str()
                .unwrap()
                .to_string()
        };
        for v in [
            "Enter",
            "cmd+q",
            "123456789012345",
            "the first page of the album",
        ] {
            assert_eq!(shown(v), v);
        }
        assert_eq!(shown("1234567890123456"), "hidden");
        assert_eq!(shown("-----BEGIN PRIVATE KEY----- example"), "hidden");
        let two = json!({ "key": ["cmd", "q"], "openai_key": "1234567890123456" });
        assert_eq!(
            masked(&two),
            json!({ "key": ["cmd", "q"], "openai_key": "hidden" })
        );
    }

    #[test]
    fn arguments_written_as_text_are_read() {
        let text = json!(r#"{"token":"example","page":"Album"}"#);
        assert_eq!(row_text(&text), r#"{"page":"Album","token":"hidden"}"#);
        let plain = json!(r#"{ "page": "Album" }"#);
        assert_eq!(row_text(&plain), r#"{ "page": "Album" }"#);
        assert_eq!(row_text(&json!({})), "{}");
        assert_eq!(row_text(&json!(null)), "");
    }

    #[test]
    fn every_depth_is_read() {
        let args =
            json!({ "server": { "headers": [{ "Authorization": "example", "Accept": "text" }] } });
        let shown =
            json!({ "server": { "headers": [{ "Authorization": "hidden", "Accept": "text" }] } });
        assert_eq!(masked(&args), shown);
    }

    #[test]
    fn a_list_of_names_and_values_is_read() {
        assert_eq!(
            masked(&json!([
                { "name": "API_TOKEN", "value": "example" },
                { "key": "MODE", "value": "draft" },
                "API_TOKEN=example",
                "MODE=draft"
            ])),
            json!([
                { "name": "API_TOKEN", "value": "hidden" },
                { "key": "MODE", "value": "draft" },
                "API_TOKEN=hidden",
                "MODE=draft"
            ])
        );
    }

    #[test]
    fn an_empty_value_stays() {
        let args = json!({ "token": "", "password": null, "key": false });
        assert_eq!(masked(&args), args);
        assert_eq!(text(&json!({})), None);
    }

    #[test]
    fn every_card_reads_the_same_text() {
        let args = json!({ "page": "Album", "api_token": "example" });
        let shown = Some(r#"{"api_token":"hidden","page":"Album"}"#);
        let (_, claude) = crate::claude_permissions::card_text("mcp__notes__add_page", &args);
        assert_eq!(claude.as_deref(), shown);
        let meta = json!({ "tool_name": "add_page", "tool_params": args });
        let params = json!({ "serverName": "notes", "_meta": meta });
        let (_, codex) =
            crate::codex_approvals::card_text("mcpServer/elicitation/request", &params, &[]);
        assert_eq!(codex.as_deref(), shown);
        let call = json!({ "toolCall": { "title": "Add a page", "rawInput": args } });
        let fondation_protocol::TurnItemKind::ApprovalRequest { command, .. } =
            crate::acp_permissions::card_kind("apr_1", &call)
        else {
            panic!("expected an approval");
        };
        assert_eq!(command.as_deref(), shown);
    }
}
