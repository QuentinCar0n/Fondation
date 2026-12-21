//! One-way copy of MCP servers from the main config into an account config.
//!
//! Claude keeps user MCP servers in `.claude.json` next to the signed-in identity, so that file
//! is never linked: only its `mcpServers` key is copied. Codex keeps them as `[mcp_servers.*]`
//! tables of `config.toml`; without "Settings and hooks" shared, only those tables are copied.
//! The workspace has no TOML parser: tables are split on their header lines.

use std::io;
use std::path::Path;

use serde_json::{Map, Value};

/// The account `.claude.json` with its `mcpServers` replaced by the main file's; other keys kept.
/// A missing account file gives `{"mcpServers": ...}`; a main file without the key removes it.
pub fn claude_mcp(main_json: Option<&str>, account_json: Option<&str>) -> Result<String, String> {
    let parse = |raw: Option<&str>, what: &str| -> Result<Map<String, Value>, String> {
        match raw.map(str::trim).filter(|r| !r.is_empty()) {
            None => Ok(Map::new()),
            Some(r) => match serde_json::from_str::<Value>(r) {
                Ok(Value::Object(m)) => Ok(m),
                Ok(_) => Err(format!("{what} is not a JSON object")),
                Err(e) => Err(format!("{what} is not valid JSON: {e}")),
            },
        }
    };
    let main = parse(main_json, "the main config")?;
    let mut account = parse(account_json, "the account config")?;
    match main.get("mcpServers") {
        Some(servers) => {
            account.insert("mcpServers".into(), servers.clone());
        }
        None => {
            account.remove("mcpServers");
        }
    }
    serde_json::to_string_pretty(&Value::Object(account))
        .map(|s| s + "\n")
        .map_err(|e| e.to_string())
}

/// A TOML table header naming `mcp_servers` or one of its sub-tables.
fn is_mcp_header(line: &str) -> bool {
    let t = line.trim_start();
    let Some(rest) = t.strip_prefix('[') else {
        return false;
    };
    let rest = rest.trim_start_matches('[').trim_start();
    let Some(after) = rest.strip_prefix("mcp_servers") else {
        return false;
    };
    let after = after.trim_start();
    after.starts_with('.') || after.starts_with(']')
}

fn is_header(line: &str) -> bool {
    line.trim_start().starts_with('[')
}

/// Splits a TOML text into (lines outside `mcp_servers` tables, lines of those tables).
fn split_mcp(toml: &str) -> (Vec<&str>, Vec<&str>) {
    let mut other = Vec::new();
    let mut mcp = Vec::new();
    let mut in_mcp = false;
    for line in toml.lines() {
        if is_header(line) {
            in_mcp = is_mcp_header(line);
        }
        if in_mcp {
            mcp.push(line);
        } else {
            other.push(line);
        }
    }
    (other, mcp)
}

/// An inline `mcp_servers = ...` at the top level of a TOML text.
fn has_inline_mcp(toml: &str) -> bool {
    for line in toml.lines() {
        if is_header(line) {
            return false;
        }
        let t = line.trim_start();
        if let Some(rest) = t.strip_prefix("mcp_servers")
            && rest.trim_start().starts_with('=')
        {
            return true;
        }
    }
    false
}

/// The account `config.toml` with every `[mcp_servers.*]` table replaced by the main file's,
/// in main order. Other lines kept. An inline `mcp_servers = {...}` in main is refused.
pub fn codex_mcp(main_toml: Option<&str>, account_toml: Option<&str>) -> Result<String, String> {
    let main = main_toml.unwrap_or("");
    if has_inline_mcp(main) {
        return Err(
            "the main config.toml declares mcp_servers inline; use [mcp_servers.<name>] tables"
                .into(),
        );
    }
    let (_, main_mcp) = split_mcp(main);
    let (mut out, _) = split_mcp(account_toml.unwrap_or(""));
    while out.last().is_some_and(|l| l.trim().is_empty()) {
        out.pop();
    }
    let mut text = out.join("\n");
    if !main_mcp.is_empty() {
        if !text.is_empty() {
            text.push_str("\n\n");
        }
        text.push_str(&main_mcp.join("\n"));
    }
    if !text.is_empty() {
        text.push('\n');
    }
    Ok(text)
}

/// Writes `content` when it differs from the file. A new file gets mode 0600.
pub fn write_if_changed(path: &Path, content: &str) -> io::Result<bool> {
    if std::fs::read_to_string(path).is_ok_and(|old| old == content) {
        return Ok(false);
    }
    #[cfg(windows)]
    {
        fondation_platform::secret_file::write_private(path, content.as_bytes())?;
        Ok(true)
    }
    #[cfg(unix)]
    write_if_changed_unix(path, content)
}

#[cfg(unix)]
fn write_if_changed_unix(path: &Path, content: &str) -> io::Result<bool> {
    let exists = std::fs::symlink_metadata(path).is_ok();
    let tmp = path.with_extension("fondation-tmp");
    std::fs::write(&tmp, content)?;
    use std::os::unix::fs::PermissionsExt;
    let mode = if exists {
        std::fs::metadata(path)
            .map(|m| m.permissions().mode() & 0o777)
            .unwrap_or(0o600)
    } else {
        0o600
    };
    std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(mode))?;
    std::fs::rename(&tmp, path)?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn claude_copy_replaces_only_mcp_servers() {
        let out = claude_mcp(
            Some(r#"{"mcpServers":{"a":{"command":"x"}},"oauthAccount":{"e":"main"}}"#),
            Some(r#"{"oauthAccount":{"e":"acct"},"mcpServers":{"old":{}}}"#),
        )
        .unwrap();
        let v: Value = serde_json::from_str(&out).unwrap();
        assert_eq!(v["mcpServers"], json!({"a":{"command":"x"}}));
        assert_eq!(v["oauthAccount"]["e"], "acct");
    }

    #[test]
    fn claude_copy_without_files() {
        let out = claude_mcp(Some(r#"{"mcpServers":{"a":{}}}"#), None).unwrap();
        let v: Value = serde_json::from_str(&out).unwrap();
        assert_eq!(v, json!({"mcpServers":{"a":{}}}));
        let out = claude_mcp(None, Some(r#"{"mcpServers":{"a":{}},"k":1}"#)).unwrap();
        let v: Value = serde_json::from_str(&out).unwrap();
        assert_eq!(v, json!({"k":1}));
        assert!(claude_mcp(Some("[1]"), None).is_err());
    }

    #[test]
    fn codex_copy_moves_mcp_tables_and_keeps_the_rest() {
        let main =
            "model = \"m\"\n[mcp_servers.a]\ncommand = \"x\"\n[mcp_servers.a.env]\nK = \"v\"\n";
        let acct =
            "model = \"other\"\n[mcp_servers.old]\ncommand = \"y\"\n[profiles.p]\nmodel = \"z\"\n";
        let out = codex_mcp(Some(main), Some(acct)).unwrap();
        assert!(out.contains("model = \"other\"") && out.contains("[profiles.p]"));
        assert!(out.contains("[mcp_servers.a.env]") && !out.contains("mcp_servers.old"));
        assert!(!out.contains("model = \"m\""));
        assert!(out.contains("K = \"v\""));
        // Running it again changes nothing.
        assert_eq!(codex_mcp(Some(main), Some(&out)).unwrap(), out);
    }

    #[test]
    fn codex_inline_mcp_table_is_refused() {
        assert!(codex_mcp(Some("mcp_servers = { a = {} }"), None).is_err());
        assert!(codex_mcp(Some("[x]\nmcp_servers = 1\n"), None).is_ok());
    }

    #[cfg(unix)]
    #[test]
    fn write_if_changed_reports_changes_and_uses_0600() {
        let dir = std::env::temp_dir().join(format!("fu-mcp-{}", uuid::Uuid::now_v7().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("c.json");
        assert!(write_if_changed(&p, "a").unwrap());
        assert!(!write_if_changed(&p, "a").unwrap());
        assert!(write_if_changed(&p, "b").unwrap());
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(&p).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let _ = std::fs::remove_dir_all(dir);
    }
}
