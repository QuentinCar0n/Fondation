//! The only way a pure function fails: JSON it cannot read.

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum LogicError {
    #[error("unreadable data: {detail}")]
    Json { detail: String },
}
