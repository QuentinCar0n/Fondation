//! Values the settings pages keep on the machine, in `/api/kv` (table `KV-*`): the ones of the
//! machine (`settings.<name>`), the ones a project has for itself
//! (`settings.project.<id>.<name>`, absent: the project follows the machine), and those that go
//! with a task, a tracker or the diagnostics.

use super::registry::Fallback::{Absent, Bool, Json, Text};
use super::registry::{Entry, Kind, e};
use super::{SettingPlatform::*, SettingScope::*, SettingStorage::*};

/// Settings a project can have for itself.
pub(crate) const PROJECT_SETTINGS: [&str; 12] = [
    "agentBrowserAccess",
    "autoPullDefault",
    "autoSettleAfterDays",
    "autoSettleMerged",
    "branchNameInstructions",
    "branchNamePrefix",
    "branchNamingMode",
    "continueAfterRestart",
    "defaultThreadEnvMode",
    "removeAgentCredits",
    "worktreeFromRemote",
    "worktreeSubmodules",
];

const WORKSPACES: Kind = Kind::Choice(&["inherit", "local", "worktree"]);
const SUBMODULES: Kind = Kind::Choice(&["inherit", "recursive", "top-level", "none"]);
const NAMING: Kind = Kind::Choice(&["static", "semantic", "custom"]);

#[rustfmt::skip]
pub(super) const MACHINE: &[Entry] = &[
    // `settings.continueAfterRestart` is KEY-171.
    e("KV-001", "settings.agentBrowserAccess", Kind::Bool, Bool(true), DaemonKv, Machine, Both, "Agents may use the preview browser of the app"),
    e("KV-002", "settings.autoPullDefault", Kind::Bool, Bool(true), DaemonKv, Machine, Both, "Keep the default branch current when there are no local changes"),
    e("KV-003", "settings.autoSettleAfterDays", Kind::Text, Text("7"), DaemonKv, Machine, Both, "Days before an inactive thread settles, as TEXT (\"7\"): the iPhone does not read a number. \"\" turns it off"),
    e("KV-004", "settings.autoSettleMerged", Kind::Bool, Bool(true), DaemonKv, Machine, Both, "Settle a thread whose pull request is merged"),
    e("KV-005", "settings.branchNameInstructions", Kind::Text, Text(""), DaemonKv, Machine, Both, "Added to the prompt that names a branch (custom naming)"),
    e("KV-006", "settings.branchNamePrefix", Kind::Text, Text("fondation/"), DaemonKv, Machine, Both, "Prefix of generated branch names (static naming)"),
    e("KV-007", "settings.branchNamingMode", NAMING, Text("static"), DaemonKv, Machine, Both, "How the branch of a worktree is named"),
    e("KV-008", "settings.defaultThreadEnvMode", WORKSPACES, Text("inherit"), DaemonKv, Machine, Both, "Where a new thread works; inherit: fondation.json, or the current checkout"),
    e("KV-009", "settings.removeAgentCredits", Kind::Bool, Bool(false), DaemonKv, Machine, Both, "Remove agent credits from merge and squash messages"),
    e("KV-010", "settings.worktreeFromRemote", Kind::Bool, Bool(true), DaemonKv, Machine, Both, "A new worktree starts from the remote branch"),
    e("KV-011", "settings.worktreeSubmodules", SUBMODULES, Text("inherit"), DaemonKv, Machine, Both, "Submodules of a new worktree; inherit: fondation.json, or recursive"),
    e("KV-012", "settings.checkProviderUpdates", Kind::Bool, Bool(true), DaemonKv, Machine, Both, "Look for newer provider CLIs and models"),
    e("KV-013", "settings.cloneHostFolders", Kind::Bool, Bool(false), DaemonKv, Machine, Both, "Clones go to host/owner/repo folders"),
    e("KV-014", "settings.resumeAfterLimits", Kind::Bool, Bool(false), DaemonKv, Machine, Both, "Resume threads when their usage limits reset"),
    e("KV-015", "settings.snoozeUntilReset", Kind::Bool, Bool(false), DaemonKv, Machine, Both, "Snooze threads until their usage limits reset"),
    e("KV-016", "settings.offerHost.github", Kind::Bool, Bool(false), DaemonKv, Machine, Both, "Offer GitHub when adding or publishing a project"),
    e("KV-017", "settings.offerHost.*", Kind::Bool, Bool(true), DaemonKv, Machine, Both, "Offer this source control host when adding or publishing a project, by kind"),
    e("KV-018", "settings.threadGroupsEnabled", Kind::Bool, Bool(false), DaemonKv, Machine, Both, "Labs: thread groups"),
    e("KV-019", "settings.fastWorktreeCheckout", Kind::Bool, Bool(false), DaemonKv, Machine, Both, "Labs: worktrees cloned from a cached checkout; turning it off deletes the cache"),
    e("KV-020", "settings.backgroundCompaction", Kind::Bool, Bool(false), DaemonKv, Machine, Both, "Labs: the context is prepared while the agent works"),
    e("KV-021", "settings.agentFeedback", Kind::Choice(&["off", "on-request", "auto"]), Text("off"), DaemonKv, Machine, Both, "Labs: reports of the agents to the Fondation team"),

    e("KV-101", "settings.project.*.agentBrowserAccess", Kind::Bool, Absent, DaemonKv, Project, Both, ""),
    e("KV-102", "settings.project.*.autoPullDefault", Kind::Bool, Absent, DaemonKv, Project, Both, ""),
    e("KV-103", "settings.project.*.autoSettleAfterDays", Kind::Text, Absent, DaemonKv, Project, Both, "As TEXT, like the value of the machine"),
    e("KV-104", "settings.project.*.autoSettleMerged", Kind::Bool, Absent, DaemonKv, Project, Both, ""),
    e("KV-105", "settings.project.*.branchNameInstructions", Kind::Text, Absent, DaemonKv, Project, Both, ""),
    e("KV-106", "settings.project.*.branchNamePrefix", Kind::Text, Absent, DaemonKv, Project, Both, ""),
    e("KV-107", "settings.project.*.branchNamingMode", NAMING, Absent, DaemonKv, Project, Both, ""),
    e("KV-108", "settings.project.*.continueAfterRestart", Kind::Bool, Absent, DaemonKv, Project, Both, ""),
    e("KV-109", "settings.project.*.defaultThreadEnvMode", WORKSPACES, Absent, DaemonKv, Project, Both, ""),
    e("KV-110", "settings.project.*.removeAgentCredits", Kind::Bool, Absent, DaemonKv, Project, Both, ""),
    e("KV-111", "settings.project.*.worktreeFromRemote", Kind::Bool, Absent, DaemonKv, Project, Both, ""),
    e("KV-112", "settings.project.*.worktreeSubmodules", SUBMODULES, Absent, DaemonKv, Project, Both, ""),
    e("KV-113", "settings.project.*.pinned", Kind::Bool, Bool(false), DaemonKv, Project, Both, "The project comes first in the pickers"),
    e("KV-114", "settings.project.*.archived", Kind::Bool, Bool(false), DaemonKv, Project, Both, "The project is left out of the pickers"),
    e("KV-115", "project.*.folders", Kind::Json, Json("[]"), DaemonKv, Project, Both, "JSON list of the repository paths added to the project"),

    e("KV-201", "schedule.*.options", Kind::Json, Absent, DaemonKv, Machine, Both, "Options of a scheduled task; a failed read is not an absent value"),
    e("KV-202", "schedule.*.last_error", Kind::Json, Absent, DaemonKv, Machine, Both, "Why the last run of a scheduled task failed: a text, or an object with value"),
    e("KV-203", "issueTracker.*.bindings", Kind::Json, Json("{}"), DaemonKv, Machine, Both, "Teams of an issue tracker by project: {project id: [team keys]}"),
    e("KV-204", "diagnostics.crash-reports", Kind::Json, Json("[]"), DaemonKv, Machine, Both, "Startup crashes the devices sent: [{timestamp, description}]"),
    e("KV-205", "diagnostics.connection-traces", Kind::Json, Json("[]"), DaemonKv, Machine, Both, "Last 50 connection traces: {session, app_version, connect_ms, error, at}"),
];
