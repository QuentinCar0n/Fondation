//! The only way a pure function fails: JSON it cannot read.

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum LogicError {
    #[error("unreadable data: {detail}")]
    Json { detail: String },
}

impl LogicError {
    pub(crate) fn json(e: serde_json::Error) -> Self {
        // The text of serde names fields and places, never the values.
        Self::Json {
            detail: e.to_string(),
        }
    }
}
