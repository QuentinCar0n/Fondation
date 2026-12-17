use thiserror::Error;

#[derive(Debug, Error)]
pub enum AutomationsError {
    #[error("store: {0}")]
    Store(#[from] fondation_store::StoreError),
    #[error("sqlite: {0}")]
    Sql(#[from] rusqlite::Error),
    #[error("json: {0}")]
    Json(#[from] serde_json::Error),
    #[error("{0}")]
    NotFound(String),
    #[error("{0}")]
    Invalid(String),
    #[error("{0}")]
    Conflict(String),
}

pub type AutomationsResult<T> = Result<T, AutomationsError>;
