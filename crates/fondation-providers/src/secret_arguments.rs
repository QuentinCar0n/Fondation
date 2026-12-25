//! The arguments of a tool call as an approval card shows them: whole, with "hidden" in the place
//! of a value whose name says that it is a secret. The name stays, so the person sees that a
//! secret is passed. Only the card reads this text: the tool gets its arguments unchanged.

use serde_json::{Map, Value, json};

/// What the card shows in the place of a secret value.
pub const HIDDEN: &str = "hidden";

/// Words that name a secret, alone or in a longer name (`api_token`, `clientSecret`).
const SECRET: [&str; 22] = [
    "token",
    "key",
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

/// True when a value with this name is a secret. "keyboard" and "max_tokens" are not.
fn is_secret(name: &str) -> bool {
    let words = words(name);
    let about = words.last().is_some_and(|w| ABOUT.contains(&w.as_str()));
    // `api_keys` and `access_tokens` hold secrets, `keys` and `max_tokens` do not.
    let several = words.windows(2).any(|w| {
        ["keys", "tokens"].contains(&w[1].as_str())
            && [
                "api", "access", "refresh", "auth", "secret", "private", "session",
            ]
            .contains(&w[0].as_str())
    });
    !about && (several || words.iter().any(|w| SECRET.contains(&w.as_str())))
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
                    Some((_, text)) if name == "value" => is_secret(text),
                    _ => is_secret(name),
                };
                let shown = if secret && !is_unset(value) {
                    json!(HIDDEN)
                } else {
                    masked(value)
                };
                (name.clone(), shown)
            };
            Value::Object(object.iter().map(entry).collect())
        }
        Value::Array(list) => Value::Array(list.iter().map(masked).collect()),
        // `["API_TOKEN=..."]`, as variables are often listed.
        Value::String(text) => match text.split_once('=') {
            Some((name, rest))
                if !rest.is_empty()
                    && !name.contains(char::is_whitespace)
                    && !name.contains(['/', '?', '&', ':'])
                    && is_secret(name) =>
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_secret_shows_its_name_and_not_its_value() {
        for name in [
            "token",
            "key",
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
