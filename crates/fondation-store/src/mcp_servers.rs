//! The MCP servers of the settings, one row each. Names are compared exactly, case included.

use fondation_protocol::McpServerConfig;
use rusqlite::{OptionalExtension, params};

use crate::{FondationStore, StoreError, decode_json_row};

/// What [`FondationStore::rename_mcp_server`] did. Only `Done` changed something.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum McpRename {
    Done,
    /// No server has the old name.
    Unknown,
    /// Another server has the new name.
    Taken,
}

impl FondationStore {
    pub fn list_mcp_servers(&self) -> Result<Vec<McpServerConfig>, StoreError> {
        let conn = self.readers.get()?;
        let mut stmt = conn.prepare("SELECT json FROM mcp_servers ORDER BY name ASC")?;
        let mut out = Vec::new();
        for r in stmt.query_map([], |r| r.get::<_, String>(0))? {
            out.extend(decode_json_row("mcp_servers", &r?));
        }
        Ok(out)
    }

    pub fn upsert_mcp_server(&self, cfg: &McpServerConfig, now_ms: i64) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO mcp_servers(name, json, updated_at) VALUES(?1, ?2, ?3)
             ON CONFLICT(name) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![cfg.name, serde_json::to_string(cfg)?, now_ms],
        )?;
        Ok(())
    }

    pub fn delete_mcp_server(&self, name: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute("DELETE FROM mcp_servers WHERE name = ?1", params![name])?;
        Ok(())
    }

    /// `cfg`, under its own name, takes the place of the server `from`, in one statement.
    pub fn rename_mcp_server(
        &self,
        from: &str,
        cfg: &McpServerConfig,
        now_ms: i64,
    ) -> Result<McpRename, StoreError> {
        let conn = self.conn.lock();
        let taken = conn
            .query_row(
                "SELECT 1 FROM mcp_servers WHERE name = ?1",
                params![cfg.name],
                |_| Ok(()),
            )
            .optional()?;
        if taken.is_some() {
            return Ok(McpRename::Taken);
        }
        let changed = conn.execute(
            "UPDATE mcp_servers SET name = ?1, json = ?2, updated_at = ?3 WHERE name = ?4",
            params![cfg.name, serde_json::to_string(cfg)?, now_ms, from],
        )?;
        Ok(if changed == 0 {
            McpRename::Unknown
        } else {
            McpRename::Done
        })
    }
}
