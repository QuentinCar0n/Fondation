use fondation_store::StoreError;

#[derive(Debug, thiserror::Error)]
pub enum BotsError {
    #[error("store: {0}")]
    Store(#[from] StoreError),
    #[error("sqlite: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("json: {0}")]
    Json(#[from] serde_json::Error),
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
    #[error("not found: {0}")]
    NotFound(String),
    #[error("invalid: {0}")]
    Invalid(String),
    #[error("helper: {0}")]
    Helper(String),
}

pub type BotsResult<T> = Result<T, BotsError>;
