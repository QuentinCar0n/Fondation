//! Central memory shared by every agent, every provider and the user (#15).
//!
//! One SQLite file (`<data dir>/memory.sqlite`) holds one row per memory: a short
//! self-contained fact, preference, event or procedure, with a scope (`user`, `project:<id>`,
//! `agent:<id>`, `thread:<id>`), a normalized subject used to supersede older facts, validity
//! dates and a review status. An FTS5 table and a `sqlite-vec` table index it; [`recall`] fuses
//! both (reciprocal rank fusion), and [`inject`] turns the result into the block a provider
//! receives at the start of a turn, within a token budget.
//!
//! - **Supersede.** A new active memory on the subject of a live one in the same scope, or one
//!   that names the memory it replaces, closes the old one (`valid_to`, `superseded_by`).
//!   Likeness alone never closes nor drops anything: "run the tests with A" and "with B" are as
//!   close as two independent facts. Nothing the system does deletes a memory; the user's
//!   delete is a hard delete (row, FTS and vector).
//! - **Review.** Automatic memories are written `pending` and reach agents only once approved.
//! - **User wins.** An agent write that would supersede a memory the user wrote becomes pending.
//! - **Upkeep.** [`maintain`] merges duplicates and hides episodic memories unused for 90 days.
//!
//! Embeddings ([`embed`]) come from a local multilingual model downloaded on first use; until it
//! is ready, recall is keyword only and never waits for it.

mod credentials;
pub mod embed;
pub mod guard;
mod health;
pub mod inject;
pub mod maintain;
pub mod recall;
mod schema;
pub mod store;
pub mod text;

#[cfg(test)]
mod closed_tests;
#[cfg(test)]
mod correction_tests;
#[cfg(test)]
mod guard_tests;
#[cfg(test)]
mod health_tests;
#[cfg(test)]
mod reach_tests;
#[cfg(test)]
mod review_tests;
#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};

pub use recall::{RecallHit, RecallQuery};
pub use store::{ListFilter, MemoryStore};

/// Dimensions of the embedding model (multilingual-e5-small).
pub const EMBEDDING_DIMS: usize = 384;
/// Longest memory text, in characters.
pub const MAX_TEXT_CHARS: usize = 1000;
/// Default injection budget of a turn, in tokens (owner decision 4).
pub const DEFAULT_INJECTION_TOKENS: usize = 1500;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    /// A fact or a preference.
    Semantic,
    /// Something that happened.
    Episodic,
    /// How to do something.
    Procedural,
}

impl Kind {
    pub fn as_str(self) -> &'static str {
        match self {
            Kind::Semantic => "semantic",
            Kind::Episodic => "episodic",
            Kind::Procedural => "procedural",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "semantic" | "fact" | "preference" => Some(Kind::Semantic),
            "episodic" | "event" => Some(Kind::Episodic),
            "procedural" | "procedure" | "how-to" => Some(Kind::Procedural),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Status {
    /// Reaches agents.
    Active,
    /// Waits for the user's approval (automatic memories, agent writes over a user memory).
    Pending,
    /// Declined in the Pending tab; kept so the same fact is not proposed again.
    Rejected,
}

impl Status {
    pub fn as_str(self) -> &'static str {
        match self {
            Status::Active => "active",
            Status::Pending => "pending",
            Status::Rejected => "rejected",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "active" => Some(Status::Active),
            "pending" => Some(Status::Pending),
            "rejected" => Some(Status::Rejected),
            _ => None,
        }
    }
}

/// Where a memory applies. Stored as text: `user`, `project:<id>`, `agent:<id>`, `thread:<id>`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Scope {
    User,
    Project(String),
    Agent(String),
    Thread(String),
}

impl Scope {
    pub fn parse(s: &str) -> Option<Self> {
        let s = s.trim();
        if s == "user" {
            return Some(Scope::User);
        }
        let (k, v) = s.split_once(':')?;
        let v = v.trim();
        if v.is_empty() {
            return None;
        }
        match k {
            "project" => Some(Scope::Project(v.into())),
            "agent" => Some(Scope::Agent(v.into())),
            "thread" => Some(Scope::Thread(v.into())),
            _ => None,
        }
    }

    pub fn key(&self) -> String {
        match self {
            Scope::User => "user".into(),
            Scope::Project(v) => format!("project:{v}"),
            Scope::Agent(v) => format!("agent:{v}"),
            Scope::Thread(v) => format!("thread:{v}"),
        }
    }

    /// Order of precedence when two scopes tie: thread, project, agent, user.
    pub fn rank(&self) -> u8 {
        match self {
            Scope::Thread(_) => 0,
            Scope::Project(_) => 1,
            Scope::Agent(_) => 2,
            Scope::User => 3,
        }
    }
}

/// One memory, as stored and as the HTTP API returns it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Memory {
    pub id: String,
    pub scope: String,
    pub kind: Kind,
    pub text: String,
    /// Normalized key used to supersede ("test command"); empty when none.
    pub subject: String,
    /// Thread id, provider instance, agent, `user`, or `import:<origin>`.
    pub source: String,
    pub status: Status,
    pub valid_from: i64,
    pub valid_to: Option<i64>,
    pub superseded_by: Option<String>,
    /// The memory this one was written to replace, when the writer named it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replaces: Option<String>,
    /// When the nightly pass hid it (episodic, unused for 90 days): still valid and in the
    /// history, no longer recalled nor listed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hidden_at: Option<i64>,
    pub pinned: bool,
    pub confidence: f32,
    pub sensitivity: String,
    pub created_at: i64,
    pub updated_at: i64,
    pub last_used_at: Option<i64>,
    pub use_count: u32,
}

impl Memory {
    /// Still valid (not superseded nor forgotten).
    pub fn is_live(&self) -> bool {
        self.valid_to.is_none()
    }

    pub fn written_by_user(&self) -> bool {
        self.source == "user"
    }
}

/// A memory to write.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NewMemory {
    pub scope: String,
    pub kind: Kind,
    pub text: String,
    #[serde(default)]
    pub subject: String,
    pub source: String,
    #[serde(default = "default_status")]
    pub status: Status,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default = "default_confidence")]
    pub confidence: f32,
    /// Idempotency key of an import (hash of source path and text).
    #[serde(default)]
    pub import_key: Option<String>,
    /// The file the import read.
    #[serde(default)]
    pub import_path: Option<String>,
    /// Id of the memory this one corrects, whatever its subject or scope.
    #[serde(default)]
    pub replaces: Option<String>,
}

fn default_status() -> Status {
    Status::Active
}

fn default_confidence() -> f32 {
    0.8
}

impl NewMemory {
    pub fn new(scope: impl Into<String>, kind: Kind, text: impl Into<String>) -> Self {
        Self {
            scope: scope.into(),
            kind,
            text: text.into(),
            subject: String::new(),
            source: "user".into(),
            status: Status::Active,
            pinned: false,
            confidence: 1.0,
            import_key: None,
            import_path: None,
            replaces: None,
        }
    }

    pub fn subject(mut self, s: impl Into<String>) -> Self {
        self.subject = s.into();
        self
    }

    pub fn source(mut self, s: impl Into<String>) -> Self {
        self.source = s.into();
        self
    }

    pub fn status(mut self, s: Status) -> Self {
        self.status = s;
        self
    }

    pub fn confidence(mut self, c: f32) -> Self {
        self.confidence = c;
        self
    }

    pub fn pinned(mut self, p: bool) -> Self {
        self.pinned = p;
        self
    }

    pub fn replaces(mut self, id: impl Into<String>) -> Self {
        self.replaces = Some(id.into()).filter(|s: &String| !s.is_empty());
        self
    }
}

/// A change made by the user on the Memory page.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MemoryPatch {
    pub text: Option<String>,
    pub scope: Option<String>,
    pub kind: Option<Kind>,
    pub subject: Option<String>,
    pub pinned: Option<bool>,
}

#[derive(Debug)]
pub enum MemoryError {
    Sql(String),
    Invalid(String),
    NotFound,
}

impl std::fmt::Display for MemoryError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            MemoryError::Sql(e) => write!(f, "memory store: {e}"),
            MemoryError::Invalid(e) => f.write_str(e),
            MemoryError::NotFound => f.write_str("No memory with this id."),
        }
    }
}

impl std::error::Error for MemoryError {}

impl From<rusqlite::Error> for MemoryError {
    fn from(e: rusqlite::Error) -> Self {
        MemoryError::Sql(e.to_string())
    }
}

pub type Result<T> = std::result::Result<T, MemoryError>;
