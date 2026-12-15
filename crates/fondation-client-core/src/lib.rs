use std::path::Path;
use std::sync::Arc;

use fondation_auth::PairingPayload;
use fondation_protocol::{
    CommandEnvelope, FramePayload, PROTOCOL_VERSION, SearchHit, ShellSnapshot, TimelinePage,
    WireFrame,
};
use futures_util::{SinkExt, StreamExt};
use parking_lot::Mutex;
use rusqlite::{Connection, OptionalExtension, params};
use thiserror::Error;
use tokio_tungstenite::tungstenite::Message;

uniffi::setup_scaffolding!();

#[derive(Debug, Error, uniffi::Error)]
pub enum ClientCoreError {
    #[error("sqlite cache error: {msg}")]
    Cache { msg: String },
    #[error("network error: {msg}")]
    Network { msg: String },
    #[error("codec error: {msg}")]
    Codec { msg: String },
    #[error("invalid pairing uri: {msg}")]
    Pairing { msg: String },
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPairingInfo {
    pub environment_id: String,
    pub endpoint: String,
    pub host_pubkey_b64: String,
    pub secret: String,
}

#[derive(uniffi::Object)]
pub struct FondationClientCore {
    cache: Mutex<Connection>,
}

#[uniffi::export]
impl FondationClientCore {
    #[uniffi::constructor]
    pub fn open(cache_db_path: String) -> Result<Arc<Self>, ClientCoreError> {
        let p = Path::new(&cache_db_path);
        if let Some(parent) = p.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| ClientCoreError::Cache { msg: e.to_string() })?;
        }
        let conn =
            Connection::open(p).map_err(|e| ClientCoreError::Cache { msg: e.to_string() })?;
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
             CREATE TABLE IF NOT EXISTS cached_shell (
                 env_id TEXT PRIMARY KEY,
                 json TEXT NOT NULL,
                 updated_at INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS saved_environments (
                 env_id TEXT PRIMARY KEY,
                 endpoint TEXT NOT NULL,
                 pubkey TEXT NOT NULL,
                 secret TEXT NOT NULL
             );",
        )
        .map_err(|e| ClientCoreError::Cache { msg: e.to_string() })?;
        Ok(Arc::new(Self {
            cache: Mutex::new(conn),
        }))
    }

    pub fn version(&self) -> String {
        env!("CARGO_PKG_VERSION").to_string()
    }

    pub fn parse_pairing_uri(&self, uri: String) -> Result<FfiPairingInfo, ClientCoreError> {
        let p = PairingPayload::parse_uri(&uri)
            .map_err(|e| ClientCoreError::Pairing { msg: e.to_string() })?;
        Ok(FfiPairingInfo {
            environment_id: p.environment_id,
            endpoint: p.endpoint,
            host_pubkey_b64: p.host_pubkey_b64,
            secret: p.secret,
        })
    }

    pub fn save_environment(&self, info: FfiPairingInfo) -> Result<(), ClientCoreError> {
        let conn = self.cache.lock();
        conn.execute(
            "INSERT INTO saved_environments(env_id, endpoint, pubkey, secret) VALUES(?1, ?2, ?3, ?4)
             ON CONFLICT(env_id) DO UPDATE SET endpoint=excluded.endpoint, pubkey=excluded.pubkey, secret=excluded.secret",
            params![info.environment_id, info.endpoint, info.host_pubkey_b64, info.secret],
        )
        .map_err(|e| ClientCoreError::Cache { msg: e.to_string() })?;
        Ok(())
    }

    pub fn list_saved_environments(&self) -> Result<Vec<FfiPairingInfo>, ClientCoreError> {
        let conn = self.cache.lock();
        let mut stmt = conn
            .prepare("SELECT env_id, endpoint, pubkey, secret FROM saved_environments ORDER BY env_id ASC")
            .map_err(|e| ClientCoreError::Cache { msg: e.to_string() })?;
        let mut out = Vec::new();
        let rows = stmt
            .query_map([], |r| {
                Ok(FfiPairingInfo {
                    environment_id: r.get(0)?,
                    endpoint: r.get(1)?,
                    host_pubkey_b64: r.get(2)?,
                    secret: r.get(3)?,
                })
            })
            .map_err(|e| ClientCoreError::Cache { msg: e.to_string() })?;
        for r in rows {
            out.push(r.map_err(|e| ClientCoreError::Cache { msg: e.to_string() })?);
        }
        Ok(out)
    }

    /// Instant synchronous cached shell read (< 1 ms) so macOS & iOS draw rows on the very first frame.
    pub fn load_cached_shell_json(
        &self,
        env_id: String,
    ) -> Result<Option<String>, ClientCoreError> {
        let conn = self.cache.lock();
        conn.query_row(
            "SELECT json FROM cached_shell WHERE env_id = ?1",
            params![env_id],
            |r| r.get::<_, String>(0),
        )
        .optional()
        .map_err(|e| ClientCoreError::Cache { msg: e.to_string() })
    }

    pub fn save_cached_shell_json(
        &self,
        env_id: String,
        json: String,
    ) -> Result<(), ClientCoreError> {
        let conn = self.cache.lock();
        conn.execute(
            "INSERT INTO cached_shell(env_id, json, updated_at) VALUES(?1, ?2, unixepoch())
             ON CONFLICT(env_id) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![env_id, json],
        )
        .map_err(|e| ClientCoreError::Cache { msg: e.to_string() })?;
        Ok(())
    }

    /// Binary WebSocket (`rmp+zstd`) roundtrip fetch of ShellSnapshot, cached automatically.
    pub fn fetch_shell_over_ws(&self, ws_url: String) -> Result<String, ClientCoreError> {
        let snap: ShellSnapshot = match self.ws_rpc(ws_url, FramePayload::GetShell)? {
            FramePayload::Shell { snapshot } => snapshot,
            FramePayload::Error { message, .. } => {
                return Err(ClientCoreError::Network { msg: message });
            }
            _ => {
                return Err(ClientCoreError::Codec {
                    msg: "unexpected frame for GetShell".into(),
                });
            }
        };
        let json = serde_json::to_string(&snap)
            .map_err(|e| ClientCoreError::Codec { msg: e.to_string() })?;
        self.save_cached_shell_json(snap.environment.environment_id, json.clone())?;
        Ok(json)
    }

    pub fn fetch_thread_page_over_ws(
        &self,
        ws_url: String,
        thread_id: String,
        limit: u32,
    ) -> Result<String, ClientCoreError> {
        let page: TimelinePage = match self.ws_rpc(
            ws_url,
            FramePayload::GetThreadPage {
                thread_id,
                before_ordinal: None,
                limit,
            },
        )? {
            FramePayload::ThreadPage { page } => page,
            FramePayload::Error { message, .. } => {
                return Err(ClientCoreError::Network { msg: message });
            }
            _ => {
                return Err(ClientCoreError::Codec {
                    msg: "unexpected frame for GetThreadPage".into(),
                });
            }
        };
        serde_json::to_string(&page).map_err(|e| ClientCoreError::Codec { msg: e.to_string() })
    }

    pub fn dispatch_json_over_ws(
        &self,
        ws_url: String,
        envelope_json: String,
    ) -> Result<String, ClientCoreError> {
        let envelope: CommandEnvelope = serde_json::from_str(&envelope_json)
            .map_err(|e| ClientCoreError::Codec { msg: e.to_string() })?;
        match self.ws_rpc(ws_url, FramePayload::Dispatch { envelope })? {
            FramePayload::Receipt { receipt } => serde_json::to_string(&receipt)
                .map_err(|e| ClientCoreError::Codec { msg: e.to_string() }),
            FramePayload::Error { message, .. } => Err(ClientCoreError::Network { msg: message }),
            _ => Err(ClientCoreError::Codec {
                msg: "unexpected frame for Dispatch".into(),
            }),
        }
    }

    pub fn search_over_ws(
        &self,
        ws_url: String,
        query: String,
        limit: u32,
    ) -> Result<String, ClientCoreError> {
        let hits: Vec<SearchHit> =
            match self.ws_rpc(ws_url, FramePayload::Search { query, limit })? {
                FramePayload::SearchResults { hits } => hits,
                FramePayload::Error { message, .. } => {
                    return Err(ClientCoreError::Network { msg: message });
                }
                _ => {
                    return Err(ClientCoreError::Codec {
                        msg: "unexpected frame for Search".into(),
                    });
                }
            };
        serde_json::to_string(&hits).map_err(|e| ClientCoreError::Codec { msg: e.to_string() })
    }
}

impl FondationClientCore {
    fn ws_rpc(
        &self,
        ws_url: String,
        payload: FramePayload,
    ) -> Result<FramePayload, ClientCoreError> {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| ClientCoreError::Network { msg: e.to_string() })?;

        rt.block_on(async move {
            let (mut ws, _) = tokio_tungstenite::connect_async(&ws_url)
                .await
                .map_err(|e| ClientCoreError::Network { msg: e.to_string() })?;

            let req = WireFrame {
                protocol_version: PROTOCOL_VERSION,
                request_id: Some(1),
                payload,
            }
            .encode()
            .map_err(|e| ClientCoreError::Codec { msg: e.to_string() })?;

            ws.send(Message::Binary(req.into()))
                .await
                .map_err(|e| ClientCoreError::Network { msg: e.to_string() })?;

            while let Some(Ok(msg)) = ws.next().await {
                if let Message::Binary(bin) = msg {
                    let frame = WireFrame::decode(&bin)
                        .map_err(|e| ClientCoreError::Codec { msg: e.to_string() })?;
                    if frame.request_id == Some(1) {
                        let _ = ws.close(None).await;
                        return Ok(frame.payload);
                    }
                }
            }
            Err(ClientCoreError::Network {
                msg: "socket closed before response".into(),
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cache_and_saved_environments_roundtrip_is_instant() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("client.sqlite");
        let core = FondationClientCore::open(db.display().to_string()).unwrap();
        core.save_cached_shell_json("env_1".into(), "{\"ok\":true}".into())
            .unwrap();
        assert_eq!(
            core.load_cached_shell_json("env_1".into())
                .unwrap()
                .as_deref(),
            Some("{\"ok\":true}")
        );
        core.save_environment(FfiPairingInfo {
            environment_id: "env_1".into(),
            endpoint: "http://192.168.1.42:7433".into(),
            host_pubkey_b64: "pk".into(),
            secret: "sec".into(),
        })
        .unwrap();
        assert_eq!(core.list_saved_environments().unwrap().len(), 1);
    }
}
