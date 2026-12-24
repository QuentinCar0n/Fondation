//! The commands that install, update and sign in the program of a provider (`ProviderRecipes` of
//! `SettingsProviders.swift`), as PowerShell takes them: the desktop app that runs them is the one
//! of Windows.

use std::collections::BTreeSet;

/// The program and its arguments, quoted when it is a path with spaces.
fn run(program: &str, args: &str) -> String {
    let plain = |c: char| c.is_alphanumeric() || "-_.:\\/~".contains(c);
    if program.chars().all(plain) {
        format!("{program} {args}")
    } else {
        format!("& '{}' {args}", program.replace('\'', "''"))
    }
}

/// The last part of a path, whatever its separators.
fn file_name(path: &str) -> &str {
    path.rsplit(['/', '\\']).next().unwrap_or(path)
}

/// What can be run for an instance.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProviderCommands {
    /// None: "No installer known for this driver."
    pub install: Option<String>,
    pub update: Option<String>,
    pub sign_out: Option<String>,
    /// The choices of "Sign-in method", the first one by default.
    pub sign_in_methods: Vec<SignInMethod>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SignInMethod {
    pub id: String,
    pub label: String,
}

fn install(driver: &str, binary: &str) -> Option<&'static str> {
    Some(match (driver, binary) {
        ("claude", _) => "npm install -g @anthropic-ai/claude-code",
        ("codex", _) => "npm install -g @openai/codex",
        ("acp", "opencode") => "npm install -g opencode-ai",
        ("acp", "gemini") => "npm install -g @google/gemini-cli",
        _ => return None,
    })
}

fn update(driver: &str, binary: &str) -> Option<String> {
    Some(match driver {
        "claude" if binary.is_empty() => "claude update".into(),
        "claude" => run(binary, "update"),
        "codex" => "npm install -g @openai/codex@latest".into(),
        _ => install(driver, binary)?.replace("install -g ", "install -g --force "),
    })
}

/// `binary`: the one the user gave, empty for the usual one.
#[uniffi::export]
pub fn provider_commands(driver: &str, binary: &str) -> ProviderCommands {
    let program = if binary.is_empty() { driver } else { binary };
    let methods: &[(&str, &str)] = if file_name(binary).starts_with("gemini") {
        &[
            ("oauth-personal", "Google account"),
            ("oauth-business", "Gemini Enterprise"),
            ("gemini-api-key", "Gemini API key"),
            ("agent-platform", "Agent Platform (Vertex AI)"),
        ]
    } else {
        &[
            ("default", "Provider default"),
            ("subscription", "Subscription"),
            ("apiKey", "API key"),
        ]
    };
    ProviderCommands {
        install: install(driver, binary).map(Into::into),
        update: update(driver, binary),
        sign_out: match driver {
            "claude" => Some(run(program, "auth logout")),
            "codex" => Some(run(program, "logout")),
            _ => None,
        },
        sign_in_methods: methods
            .iter()
            .map(|(id, label)| SignInMethod {
                id: (*id).into(),
                label: (*label).into(),
            })
            .collect(),
    }
}

/// None: this driver does not sign in from a terminal.
#[uniffi::export]
pub fn provider_sign_in(driver: &str, binary: &str, method: &str) -> Option<String> {
    let program = if binary.is_empty() { driver } else { binary };
    let key = method == "apiKey";
    let args = match driver {
        "claude" if key => "setup-token",
        "claude" => "auth login",
        "codex" if key => "login --with-api-key",
        "codex" => "login",
        _ => return None,
    };
    Some(run(program, args))
}

/// Commands one after the other, each only when the one before it worked. The PowerShell of
/// Windows has no `&&`.
#[uniffi::export]
pub fn provider_command_chain(commands: Vec<String>) -> String {
    let mut all = commands.into_iter().rev();
    let last = all.next().unwrap_or_default();
    all.fold(last, |rest, c| format!("{c}; if ($?) {{ {rest} }}"))
}

/// An instance that is installed, for "Update all".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct InstalledProvider {
    pub driver: String,
    pub binary: String,
}

/// The update of every program, each one once.
#[uniffi::export]
pub fn provider_update_all(installed: Vec<InstalledProvider>) -> String {
    let updates: BTreeSet<String> = installed
        .iter()
        .filter_map(|p| update(&p.driver, &p.binary))
        .collect();
    if updates.is_empty() {
        "echo 'No updatable provider CLI found.'".into()
    } else {
        provider_command_chain(updates.into_iter().collect())
    }
}
