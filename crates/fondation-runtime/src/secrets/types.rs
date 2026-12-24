//! What a secret request, a saved item and a password source look like to the broker.

use std::collections::BTreeMap;
use std::time::Duration;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};

use super::site::Site;

/// A secret value. Never printed: `Debug` is redacted and it does not serialize.
#[derive(Clone, PartialEq, Eq)]
pub struct SecretValue(String);

impl SecretValue {
    pub fn new(value: String) -> Self {
        Self(value)
    }

    /// The value, for the code that hands it to a page, a file or a process.
    pub fn expose(&self) -> &str {
        &self.0
    }

    pub fn into_inner(self) -> String {
        self.0
    }
}

impl std::fmt::Debug for SecretValue {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("<secret>")
    }
}

/// What a requested value is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FieldKind {
    Username,
    Password,
    /// An API key or a token.
    Token,
    /// A code valid for a moment: no source is asked for it.
    OneTimeCode,
    /// Anything else; only the field's name says what it is.
    Named,
}

impl FieldKind {
    /// Reads the kind from a field name or a card label.
    pub fn of(text: &str) -> Self {
        let t = text.trim().to_lowercase().replace(['_', '-'], " ");
        let has = |words: &[&str]| words.iter().any(|w| t.contains(w));
        if t == "code"
            || t.split(' ')
                .any(|w| matches!(w, "otp" | "totp" | "2fa" | "mfa"))
            || has(&[
                "one time",
                "verification code",
                "security code",
                "authentication code",
                "sign in code",
                "login code",
            ])
        {
            Self::OneTimeCode
        } else if has(&["password", "passphrase", "mot de passe"]) || t == "pwd" {
            Self::Password
        } else if has(&[
            "token",
            "api key",
            "apikey",
            "access key",
            "private key",
            "credential",
        ]) || t.split(' ').any(|w| w == "secret")
        {
            Self::Token
        } else if has(&["username", "user name", "email", "e mail", "identifiant"])
            || matches!(t.as_str(), "user" | "login")
        {
            Self::Username
        } else {
            Self::Named
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WantedField {
    pub name: String,
    pub label: String,
    pub kind: FieldKind,
    /// False for a value the card shows as it is typed (a note, an email).
    pub secret: bool,
}

impl WantedField {
    pub fn new(name: &str, label: &str, secret: bool) -> Self {
        let kind = match (FieldKind::of(label), FieldKind::of(name)) {
            (_, FieldKind::OneTimeCode) => FieldKind::OneTimeCode,
            (FieldKind::Named, by_name) => by_name,
            (by_label, _) => by_label,
        };
        Self {
            name: name.into(),
            label: label.into(),
            kind,
            secret,
        }
    }

    /// The words that say what the value is: the label, and the field name when it says more.
    fn said(&self) -> (&str, Option<&str>) {
        let (label, name) = (self.label.as_str(), self.name.as_str());
        match self.kind {
            FieldKind::Token if FieldKind::of(label) != FieldKind::Token => (name, None),
            FieldKind::Named
                if FieldKind::of(name) == FieldKind::Named
                    && super::matching::normal(name) != super::matching::normal(label) =>
            {
                (label, Some(name))
            }
            _ => (label, None),
        }
    }

    /// The value on a card.
    pub(super) fn title(&self) -> String {
        match (self.kind, self.said()) {
            (FieldKind::Username, _) => "username".into(),
            (FieldKind::Password, _) => "password".into(),
            (FieldKind::OneTimeCode, _) => "one-time code".into(),
            (_, (label, None)) => label.into(),
            (_, (label, Some(name))) => format!("{label} ({name})"),
        }
    }

    /// The names an item may keep the value under, best first. A name of the requester that
    /// [`Self::title`] does not show is not one of them.
    pub fn names(&self) -> Vec<&str> {
        let (label, name) = self.said();
        match self.kind {
            FieldKind::Username => vec!["username"],
            FieldKind::Password => vec!["password"],
            FieldKind::Token => vec![label, "credential", "token", "api key"],
            FieldKind::Named => std::iter::once(label).chain(name).collect(),
            FieldKind::OneTimeCode => vec![],
        }
    }

    /// What an approval covers: the value the card named.
    pub(super) fn grant_key(&self) -> String {
        let said = || super::matching::normal(&self.title());
        match self.kind {
            FieldKind::Username => "username".into(),
            FieldKind::Password => "password".into(),
            FieldKind::Token => format!("token:{}", said()),
            FieldKind::OneTimeCode => "one_time_code".into(),
            FieldKind::Named => format!("named:{}", said()),
        }
    }
}

/// Who asks. `key` is what an "always" approval is bound to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Requester {
    /// `project:<id>`, `bot:<id>`, `automation:<id>`, `schedule:<id>`, `thread:<id>`,
    /// `extension:<id>` or `unknown:<chat>`.
    pub key: String,
    pub title: String,
}

const UNKNOWN: &str = "unknown:";

impl Requester {
    /// A chat that works for a bot, an automation or a task that cannot be named now. It never
    /// passes for its project, and its answers are not remembered.
    pub fn unknown(thread_id: &str) -> Self {
        Self {
            key: format!("{UNKNOWN}{thread_id}"),
            title: "an agent in this chat".into(),
        }
    }
}

/// Where the value goes. The daemon enforces a page. It only writes a file for a process: which
/// command reads that file is the requester's choice, and the daemon never sees it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Destination {
    Page(Site),
    /// A page of the driven browser nobody named: allowed one use at a time.
    AnyPage,
    Process,
}

impl Destination {
    pub(super) fn key(&self) -> String {
        match self {
            Self::Page(s) => format!("page:{}", s.key()),
            Self::AnyPage => "page".into(),
            Self::Process => "process".into(),
        }
    }

    /// End of "Fondation would like to use X for ...".
    pub(super) fn title(&self) -> String {
        match self {
            Self::Page(s) => s.host.clone(),
            Self::AnyPage => "a page in the browser".into(),
            Self::Process => "a command the agent runs".into(),
        }
    }

    /// Whether the daemon enforces this destination.
    fn bound(&self) -> bool {
        matches!(self, Self::Page(_))
    }
}

/// One secret request, whoever makes it.
#[derive(Debug, Clone)]
pub struct Ask {
    pub requester: Requester,
    /// What "for this session" covers: the chat, or the extension.
    pub session: String,
    /// The turn that asks. A refusal holds until it ends.
    pub run: Option<String>,
    /// Names the item may be saved under (the card's label, a variable name).
    pub names: Vec<String>,
    /// Why, in the requester's words.
    pub reason: String,
    pub site: Option<Site>,
    /// Title or id of the item, when the requester names one.
    pub item: Option<String>,
    pub fields: Vec<WantedField>,
    pub destination: Destination,
    pub timeout: Duration,
}

impl Ask {
    /// An answer is remembered only for a destination the daemon enforces and a requester it
    /// knows. Anything else is allowed one use at a time.
    pub(super) fn remembered(&self) -> bool {
        self.destination.bound() && !self.requester.key.starts_with(UNKNOWN)
    }
}

/// What an item can hold, from its metadata.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ItemKind {
    Login,
    Password,
    Token,
    /// One value under one name (the Fondation vault).
    Single,
    Other,
}

/// A saved item, metadata only.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SavedItem {
    pub id: String,
    pub title: String,
    pub vault: Option<String>,
    /// Account name, only shown to tell apart two items with the same title.
    pub account: Option<String>,
    /// Web addresses exactly as the source gives them.
    pub sites: Vec<String>,
    pub kind: ItemKind,
}

impl SavedItem {
    /// The addresses that name a site.
    pub fn parsed_sites(&self) -> Vec<Site> {
        self.sites.iter().filter_map(|s| Site::parse(s)).collect()
    }
}

/// Why a source gave no answer. `status` is one of the source statuses of the settings page
/// (`locked`, `approve`, `not_installed`, `cli_missing`, `integration_off`, `error`). The
/// message never holds a value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SourceFailure {
    pub status: String,
    pub message: String,
}

impl SourceFailure {
    pub fn new(status: &str, message: impl Into<String>) -> Self {
        Self {
            status: status.into(),
            message: message.into(),
        }
    }

    pub(super) fn locked(&self) -> bool {
        self.status == "locked"
    }

    /// The source is not on this computer, so it cannot hold the item.
    pub fn absent(&self) -> bool {
        matches!(self.status.as_str(), "not_installed" | "cli_missing")
    }
}

/// How a source lets a secret out.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Release {
    /// Fondation asks the user, then reads the value.
    Fondation,
    /// The source asks the user itself and never hands Fondation the value: the agent uses the
    /// source's own MCP server.
    Manager { server: String },
}

/// A password manager, as the broker sees it. Implementations never log an item or a value.
#[async_trait]
pub trait SecretSource: Send + Sync {
    fn id(&self) -> &str;
    fn title(&self) -> &str;
    /// The user turned the source on for agents.
    fn enabled(&self) -> bool;
    fn release(&self) -> Release {
        Release::Fondation
    }
    /// The user agreed to unlock the source: whatever has to happen before [`Self::items`] is
    /// asked again. Nothing when listing shows the prompt of the manager by itself.
    async fn unlock(&self) {}
    /// Every item the source lets Fondation see, without any value.
    async fn items(&self) -> Result<Vec<SavedItem>, SourceFailure>;
    /// Values by wanted field name, after the user approved. A field the item lacks is left out.
    async fn read(
        &self,
        item: &SavedItem,
        fields: &[WantedField],
        ask: &Ask,
    ) -> Result<BTreeMap<String, SecretValue>, SourceFailure>;
}

/// How a request ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// No source has the item: the only case, with [`Outcome::TypeIt`], that shows an entry field.
    NotFound,
    /// The user looked at the proposed items and chose to type the value.
    TypeIt,
    Approved {
        source: String,
        item: String,
        /// The sites saved with the item.
        sites: Vec<Site>,
        /// By requested field name. A field the item does not have is absent.
        values: BTreeMap<String, SecretValue>,
    },
    /// The item is in a manager that approves and delivers by itself.
    InManager {
        source: String,
        server: String,
        item: String,
    },
    /// Several items could be the one and nobody can be asked here.
    ChooseItem {
        candidates: Vec<String>,
    },
    /// An item exists, but the page is not HTTPS: a saved secret is never typed there.
    NotSecure,
    /// The item the requester named belongs to another site.
    OtherSite {
        item: String,
    },
    Refused,
    TimedOut,
    /// A source that is on cannot answer, so nobody knows whether the item exists.
    Unavailable {
        source: String,
        status: String,
        message: String,
    },
}
