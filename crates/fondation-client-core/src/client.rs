use std::sync::{Arc, Mutex};

use crate::error::ClientError;
use crate::platform::{ClientObserver, LogLevel, Logger, Platform, SecureStore};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectionState {
    Offline,
    Connecting,
    Online,
    Revoked,
    Incompatible,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ClientEvent {
    ConnectionStateChanged { state: ConnectionState },
    ShellChanged,
    TimelineDelta { thread_id: String },
    ApprovalRequested { thread_id: String, request_id: String },
    NoticePosted { message: String },
}

#[derive(uniffi::Object)]
pub struct FondationClient {
    #[allow(dead_code)]
    runtime: tokio::runtime::Runtime,
    #[allow(dead_code)]
    data_dir: String,
    #[allow(dead_code)]
    platform: Platform,
    state: Mutex<ConnectionState>,
}

#[uniffi::export]
impl FondationClient {
    #[uniffi::constructor]
    pub fn new(
        data_dir: String,
        secure_store: Arc<dyn SecureStore>,
        observer: Arc<dyn ClientObserver>,
        logger: Arc<dyn Logger>,
    ) -> Result<Arc<Self>, ClientError> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .thread_name("fondation-client")
            .build()
            .map_err(|e| ClientError::Network {
                detail: format!("runtime: {e}"),
            })?;
        logger.log(LogLevel::Info, "client created".to_string());
        Ok(Arc::new(Self {
            runtime,
            data_dir,
            platform: Platform {
                secure_store,
                observer,
                logger,
            },
            state: Mutex::new(ConnectionState::Offline),
        }))
    }

    pub fn connection_state(&self) -> ConnectionState {
        *self.state.lock().unwrap_or_else(|p| p.into_inner())
    }
}
