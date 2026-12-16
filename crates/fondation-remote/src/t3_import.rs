//! Import of the user's T3 Code settings (`~/.t3/userdata`) into Fondation.
//!
//! The plan maps every key of T3's `settings.json`, `client-settings.json` and
//! `desktop-settings.json` to its Fondation equivalent:
//! - `kv`: a daemon KV key (`/api/kv/{key}`), shared by the Mac and iOS apps;
//! - `mac_pref` / `ios_pref`: a client preference (Mac `UserDefaults`, iOS `@AppStorage`). The daemon
//!   publishes them under [`CLIENT_PREFS_KEY`] and each app applies them once, with its own backup;
//! - `provider` / `project`: reconciled with the instances and projects already imported (never
//!   duplicated);
//! - `none`: no Fondation equivalent, or UI state (window bounds, dismissed prompts).
//!
//! Applying is idempotent (equal values are not written) and keeps the value each key had before
//! the first import under [`BACKUP_KEY`], plus a full snapshot file in `<data_dir>/backups/`.
//! [`undo`] restores those values. Secrets are never read: keys whose name contains token, secret,
//! key or password are reported with a redacted value and never imported.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use fondation_protocol::ProviderInstanceConfig;
use fondation_store::FondationStore;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::provider_accounts;

/// Values each key had before the first import (until an undo).
pub const BACKUP_KEY: &str = "import.t3.backup";
/// Summary of the last import (id, time, counts).
pub const LAST_KEY: &str = "import.t3.last";
/// Client preferences to apply by the Mac and iOS apps: `{import_id, undo, mac: {...}, ios: {...}}`.
pub const CLIENT_PREFS_KEY: &str = "import.t3.clientPrefs";
/// `UserDefaults` domain of the Mac app.
pub const MAC_DOMAIN: &str = "com.ultra.fondation.mac";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Target {
    Kv,
    MacPref,
    IosPref,
    Provider,
    Project,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    /// Daemon value that differs and is (or will be) written.
    Apply,
    /// Already equal.
    Unchanged,
    /// Client preference, applied by the app (or `--mac-defaults`).
    Client,
    /// Owned by another feature area: value recorded, plain value applied when possible.
    Delegated,
    /// Kept as is on purpose (empty list that would erase Fondation data, secret, unknown id).
    Skipped,
    /// UI state or internal flag with no meaning outside T3.
    UiState,
    /// No Fondation equivalent.
    NoEquivalent,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Entry {
    /// `settings.json`, `client-settings.json`, `desktop-settings.json`, `statev2.sqlite`.
    pub source: String,
    pub t3_key: String,
    pub t3_value: Value,
    pub target: Target,
    pub key: String,
    #[serde(default)]
    pub value: Value,
    #[serde(default)]
    pub current: Option<Value>,
    pub status: Status,
    #[serde(default)]
    pub note: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Plan {
    pub t3_dir: String,
    pub import_id: String,
    pub dry_run: bool,
    pub entries: Vec<Entry>,
    /// Daemon writes done (0 in a dry run).
    pub applied: usize,
    #[serde(default)]
    pub backup_file: Option<String>,
}

impl Plan {
    pub fn count(&self, s: Status) -> usize {
        self.entries.iter().filter(|e| e.status == s).count()
    }
}

#[derive(Clone, Copy)]
enum Src {
    Server,
    Client,
    Desktop,
}

impl Src {
    fn file(self) -> &'static str {
        match self {
            Src::Server => "settings.json",
            Src::Client => "client-settings.json",
            Src::Desktop => "desktop-settings.json",
        }
    }
}

#[derive(Clone, Copy)]
enum Xf {
    Same,
    /// Bool to one of two strings (true, false).
    BoolStr(&'static str, &'static str),
    /// `{ "_tag": "fill" }` to `"fill"`.
    Tag,
    /// Number to its string (`1` to `"1"`).
    NumStr,
    /// `{instanceId, model}` to `"instance/model"` (Fondation ids).
    ModelSlash,
    /// `{options: [{id: thought_level|reasoningEffort, value}]}` to the effort.
    ModelEffort,
    /// `[{provider, model}]` to the Mac composer favorites (`instance|model`, bare for Claude).
    Favorites,
    /// `readAloud.provider` to `"off"` | `"system"`.
    ReadAloud,
    /// `browserProfiles` to their names.
    ProfileNames,
    /// `browserDefaultProfileId` to the profile name.
    ProfileName,
    /// Applied only when the list is not empty (an empty T3 list would erase Fondation data).
    NonEmpty,
}

struct Rule {
    src: Src,
    path: &'static str,
    target: Target,
    key: &'static str,
    xf: Xf,
    /// Delegated to another feature area (models, voice): value recorded, plain value applied.
    delegated: bool,
    note: &'static str,
}

const fn r(src: Src, path: &'static str, target: Target, key: &'static str, xf: Xf) -> Rule {
    Rule {
        src,
        path,
        target,
        key,
        xf,
        delegated: false,
        note: "",
    }
}

const fn d(
    src: Src,
    path: &'static str,
    target: Target,
    key: &'static str,
    xf: Xf,
    note: &'static str,
) -> Rule {
    Rule {
        src,
        path,
        target,
        key,
        xf,
        delegated: true,
        note,
    }
}

const fn n(src: Src, path: &'static str, note: &'static str) -> Rule {
    Rule {
        src,
        path,
        target: Target::None,
        key: "",
        xf: Xf::Same,
        delegated: false,
        note,
    }
}

const fn ui(src: Src, path: &'static str, note: &'static str) -> Rule {
    Rule {
        src,
        path,
        target: Target::None,
        key: "ui",
        xf: Xf::Same,
        delegated: false,
        note,
    }
}

use Src::{Client as C, Desktop as D, Server as S};
use Target::{IosPref as Ios, Kv, MacPref as Mac};

/// Every T3 key the import knows. A T3 key absent from this table is reported as `no_equivalent`.
fn rules() -> Vec<Rule> {
    vec![
        // ── settings.json (server) ──
        d(
            S,
            "favorites",
            Mac,
            "fu.modelFavorites",
            Xf::Favorites,
            "Models: favorites of the composer model picker.",
        ),
        d(
            S,
            "favorites",
            Ios,
            "fondation.mobile.favoriteModels",
            Xf::Favorites,
            "Models: favorites of the iOS model picker.",
        ),
        r(
            S,
            "storageCleanup.worktreeOnMerge",
            Mac,
            "pref.wt.deleteMerged",
            Xf::Same,
        ),
        r(
            S,
            "defaultAutoPull",
            Kv,
            "settings.autoPullDefault",
            Xf::Same,
        ),
        r(S, "defaultAutoPull", Mac, "pref.sc.autoPull", Xf::Same),
        d(
            S,
            "fallbackModelSelection",
            Mac,
            "pref.threads.fallbackModel",
            Xf::ModelSlash,
            "Models: fallback model.",
        ),
        ui(
            S,
            "projectSettingsFolded",
            "Folded state of the project settings list.",
        ),
        ui(
            S,
            "providerDisplayNamesMigrated",
            "T3 internal migration flag.",
        ),
        r(
            S,
            "enableAgentDeviceAccess",
            Kv,
            "devices.agent_access",
            Xf::Same,
        ),
        r(
            S,
            "enableAgentDeviceAccess",
            Mac,
            "pref.devices.agentAccess",
            Xf::Same,
        ),
        r(S, "enableDeviceSupport", Mac, "pref.devices.hub", Xf::Same),
        r(
            S,
            "deviceOnboardingCompleted",
            Mac,
            "pref.devices.setupDone",
            Xf::Same,
        ),
        ui(
            S,
            "githubStarPromptDismissed",
            "Dismissed GitHub star prompt.",
        ),
        r(
            S,
            "idleCompaction",
            Mac,
            "pref.providers.compactIdle",
            Xf::Same,
        ),
        r(
            S,
            "snoozeLimitedThreads",
            Kv,
            "settings.snoozeUntilReset",
            Xf::Same,
        ),
        r(
            S,
            "snoozeLimitedThreads",
            Mac,
            "pref.threads.snoozeUntilLimits",
            Xf::Same,
        ),
        r(
            S,
            "autoResumeLimitedThreads",
            Kv,
            "settings.resumeAfterLimits",
            Xf::Same,
        ),
        r(
            S,
            "autoResumeLimitedThreads",
            Mac,
            "pref.threads.resumeAfterLimits",
            Xf::Same,
        ),
        r(
            S,
            "linkedEnvironmentsEnabled",
            Mac,
            "pref.labs.linkedEnvironments",
            Xf::Same,
        ),
        r(
            S,
            "promptSuggestionsEnabled",
            Mac,
            "pref.labs.suggestNextPrompt",
            Xf::Same,
        ),
        d(
            S,
            "textGenerationModelSelection",
            Mac,
            "pref.threads.textGenerationModel",
            Xf::ModelSlash,
            "Models: text generation model.",
        ),
        r(
            S,
            "textGenerationModelSelection",
            Mac,
            "pref.threads.textGenerationEffort",
            Xf::ModelEffort,
        ),
        r(
            S,
            "removeAgentCreditsOnMerge",
            Kv,
            "settings.removeAgentCredits",
            Xf::Same,
        ),
        r(
            S,
            "removeAgentCreditsOnMerge",
            Mac,
            "pref.sc.removeAgentCredits",
            Xf::Same,
        ),
        r(
            S,
            "newWorktreesStartFromOrigin",
            Kv,
            "settings.worktreeFromRemote",
            Xf::Same,
        ),
        r(
            S,
            "newWorktreesStartFromOrigin",
            Mac,
            "pref.wt.startFromRemote",
            Xf::Same,
        ),
        r(
            S,
            "worktreeSubmodules",
            Kv,
            "settings.worktreeSubmodules",
            Xf::Same,
        ),
        r(
            S,
            "branchNamingMode",
            Kv,
            "settings.branchNamingMode",
            Xf::Same,
        ),
        r(S, "branchNamingMode", Mac, "pref.wt.branchNaming", Xf::Same),
        r(
            S,
            "branchNamePrefix",
            Kv,
            "settings.branchNamePrefix",
            Xf::Same,
        ),
        r(S, "branchNamePrefix", Mac, "pref.wt.branchPrefix", Xf::Same),
        r(
            S,
            "branchNameInstructions",
            Kv,
            "settings.branchNameInstructions",
            Xf::Same,
        ),
        r(
            S,
            "branchNameInstructions",
            Mac,
            "pref.wt.branchInstructions",
            Xf::Same,
        ),
        r(
            S,
            "enableAgentBrowserAccess",
            Kv,
            "settings.agentBrowserAccess",
            Xf::Same,
        ),
        r(
            S,
            "enableAgentBrowserAccess",
            Mac,
            "pref.browser.agentAccess",
            Xf::Same,
        ),
        r(
            S,
            "enableProviderUpdateChecks",
            Kv,
            "settings.checkProviderUpdates",
            Xf::Same,
        ),
        r(
            S,
            "enableProviderUpdateChecks",
            Mac,
            "pref.maint.providerUpdateChecks",
            Xf::Same,
        ),
        r(
            S,
            "continueThreadsAfterServerUpdate",
            Kv,
            "settings.continueAfterRestart",
            Xf::Same,
        ),
        r(
            S,
            "continueThreadsAfterServerUpdate",
            Mac,
            "pref.maint.continueAfterRestart",
            Xf::Same,
        ),
        r(
            S,
            "ghqCloneLayout",
            Kv,
            "settings.cloneHostFolders",
            Xf::Same,
        ),
        r(
            S,
            "ghqCloneLayout",
            Mac,
            "pref.threads.cloneIntoHostFolders",
            Xf::Same,
        ),
        r(
            S,
            "addProjectBaseDirectory",
            Mac,
            "pref.threads.addProjectBaseDir",
            Xf::Same,
        ),
        r(
            S,
            "fastWorktreeCheckout",
            Kv,
            "settings.fastWorktreeCheckout",
            Xf::Same,
        ),
        r(
            S,
            "fastWorktreeCheckout",
            Mac,
            "pref.labs.fastWorktreeCheckout",
            Xf::Same,
        ),
        r(S, "workflowsEnabled", Mac, "pref.labs.workflows", Xf::Same),
        r(
            S,
            "guestSharingEnabled",
            Mac,
            "pref.labs.guestLinks",
            Xf::Same,
        ),
        r(
            S,
            "mcpGatewayEnabled",
            Mac,
            "pref.labs.mcpGateway",
            Xf::Same,
        ),
        r(
            S,
            "threadTitleInstructions",
            Mac,
            "pref.threads.titleInstructions",
            Xf::Same,
        ),
        r(
            S,
            "reviewGuidesEnabled",
            Mac,
            "pref.sc.reviewGuides",
            Xf::Same,
        ),
        r(
            S,
            "reviewGuideInstructions",
            Mac,
            "pref.sc.reviewInstructions",
            Xf::Same,
        ),
        r(
            S,
            "followChangeRequestTemplates",
            Mac,
            "pref.sc.followPRTemplates",
            Xf::Same,
        ),
        r(
            S,
            "responseStreamingMode",
            Mac,
            "pref.threads.responseStreaming",
            Xf::Same,
        ),
        // Reconciled instance by instance (provider rows), no row of its own.
        Rule {
            src: S,
            path: "providerInstances",
            target: Target::None,
            key: "rows",
            xf: Xf::Same,
            delegated: false,
            note: "",
        },
        // ── client-settings.json ──
        r(
            C,
            "notificationMode",
            Mac,
            "pref.threadNotifications",
            Xf::Same,
        ),
        r(
            C,
            "inAppNotificationsEnabled",
            Mac,
            "pref.inAppNotifications",
            Xf::Same,
        ),
        r(C, "diffColorScheme", Mac, "pref.diff.colors", Xf::Same),
        r(C, "chatWidth", Mac, "pref.appearance.chatWidth", Xf::Same),
        r(
            C,
            "htmlPreviewWidth",
            Mac,
            "pref.appearance.htmlPreviewWidth",
            Xf::Same,
        ),
        r(
            C,
            "effortDisplay",
            Mac,
            "pref.appearance.effortDisplay",
            Xf::Same,
        ),
        r(
            C,
            "loadBalancingEnabled",
            Mac,
            "pref.env.loadBalancing",
            Xf::Same,
        ),
        n(
            C,
            "loadBalancingWeights",
            "Per-environment weights; T3 has none set.",
        ),
        r(
            C,
            "appearanceContrast",
            Mac,
            "pref.appearance.contrast",
            Xf::Same,
        ),
        r(
            C,
            "panelAnimationDurationMs",
            Mac,
            "pref.appearance.panelAnimationMs",
            Xf::Same,
        ),
        r(
            C,
            "browserDefaultViewport",
            Mac,
            "pref.browser.defaultViewport",
            Xf::Tag,
        ),
        r(
            C,
            "browserDefaultZoomFactor",
            Mac,
            "pref.browser.defaultZoom",
            Xf::NumStr,
        ),
        r(
            C,
            "browserDefaultAppearance",
            Mac,
            "pref.browser.defaultAppearance",
            Xf::Same,
        ),
        r(
            C,
            "browserRecordingFrameRate",
            Mac,
            "pref.browser.recordingFps",
            Xf::NumStr,
        ),
        r(
            C,
            "browserRecordingShowKeyPresses",
            Mac,
            "pref.browser.recordKeys",
            Xf::Same,
        ),
        r(
            C,
            "browserRecordingShowMousePresses",
            Mac,
            "pref.browser.recordMouse",
            Xf::Same,
        ),
        r(
            C,
            "browserLinkTarget",
            Mac,
            "pref.browser.openLinksIn",
            Xf::Same,
        ),
        r(
            C,
            "browserSearchEngine",
            Mac,
            "pref.browser.searchEngine",
            Xf::Same,
        ),
        n(
            C,
            "browserCustomSearchUrl",
            "Custom search URL: Fondation offers fixed engines only (T3 value is empty).",
        ),
        r(
            C,
            "browserAutoShowFloatingPreview",
            Mac,
            "pref.browser.autoShowPreview",
            Xf::Same,
        ),
        r(
            C,
            "browserProfiles",
            Mac,
            "pref.browser.profiles",
            Xf::ProfileNames,
        ),
        r(
            C,
            "browserDefaultProfileId",
            Mac,
            "pref.browser.defaultProfile",
            Xf::ProfileName,
        ),
        r(C, "confirmQuit", Mac, "pref.general.confirmQuit", Xf::Same),
        r(
            C,
            "confirmThreadArchive",
            Mac,
            "pref.confirmArchive",
            Xf::Same,
        ),
        r(
            C,
            "confirmTerminalClose",
            Mac,
            "pref.confirmTerminalClose",
            Xf::Same,
        ),
        r(
            C,
            "confirmThreadDelete",
            Mac,
            "pref.confirmDelete",
            Xf::Same,
        ),
        r(C, "confirmThreadUnpin", Mac, "pref.confirmUnpin", Xf::Same),
        r(
            C,
            "diffFilesCollapsed",
            Mac,
            "pref.diff.fileState",
            Xf::BoolStr("collapsed", "expanded"),
        ),
        r(
            C,
            "diffIgnoreWhitespace",
            Mac,
            "pref.diff.hideWhitespace",
            Xf::Same,
        ),
        r(C, "diffLayout", Mac, "pref.diff.layout", Xf::Same),
        r(
            C,
            "environmentIdentificationMode",
            Mac,
            "pref.appearance.envIdentification",
            Xf::Same,
        ),
        r(
            C,
            "glassOpacity",
            Mac,
            "pref.appearance.glassOpacity",
            Xf::Same,
        ),
        r(
            C,
            "fontSizeInterface",
            Mac,
            "pref.appearance.uiFontSize",
            Xf::Same,
        ),
        r(
            C,
            "fontSizePrompt",
            Mac,
            "pref.appearance.promptFontSize",
            Xf::Same,
        ),
        r(
            C,
            "fontSizeCode",
            Mac,
            "pref.appearance.codeFontSize",
            Xf::Same,
        ),
        r(
            C,
            "fontSizeTerminal",
            Mac,
            "pref.appearance.terminalFontSize",
            Xf::Same,
        ),
        r(
            C,
            "fontFamilyCode",
            Mac,
            "pref.appearance.monoFontFamily",
            Xf::Same,
        ),
        r(
            C,
            "fontFamilyComposer",
            Mac,
            "pref.appearance.promptFontFamily",
            Xf::Same,
        ),
        r(
            C,
            "fontFamilySans",
            Mac,
            "pref.appearance.uiFontFamily",
            Xf::Same,
        ),
        r(
            C,
            "fontFamilyTerminal",
            Mac,
            "pref.appearance.terminalFontFamily",
            Xf::Same,
        ),
        r(
            C,
            "fontSmoothing",
            Mac,
            "pref.appearance.fontSmoothing",
            Xf::Same,
        ),
        ui(C, "onboardingCompletedAt", "Onboarding completion date."),
        ui(
            C,
            "githubStarPromptDismissed",
            "Dismissed GitHub star prompt.",
        ),
        r(
            C,
            "persistComposerContextStrip",
            Mac,
            "pref.appearance.composerContext",
            Xf::Same,
        ),
        n(
            C,
            "favorites",
            "Client copy of the favorites; the server list (settings.json) is imported.",
        ),
        d(
            C,
            "providerModelPreferences",
            Target::None,
            "",
            Xf::Same,
            "Models: per-provider model preferences (T3 has none).",
        ),
        n(
            C,
            "pullRequestMergeMethodOverrides",
            "Per-repository merge methods; T3 has none set.",
        ),
        r(
            C,
            "pullRequestLinksOpenInApp",
            Mac,
            "pref.pr.openInApp",
            Xf::Same,
        ),
        r(
            C,
            "composerRichTextEnabled",
            Mac,
            "pref.chat.richTextComposer",
            Xf::Same,
        ),
        r(C, "sendShortcut", Mac, "pref.chat.sendShortcut", Xf::Same),
        r(
            C,
            "followUpBehavior",
            Mac,
            "pref.chat.followUpBehavior",
            Xf::Same,
        ),
        r(
            C,
            "sideThreadOpenTarget",
            Mac,
            "pref.chat.openSubagentsIn",
            Xf::Same,
        ),
        r(
            C,
            "proactivePanelsEnabled",
            Mac,
            "pref.pr.openPanelsProactively",
            Xf::Same,
        ),
        r(
            C,
            "showSkillsInSlashMenu",
            Mac,
            "pref.chat.showSkillsInSlashMenu",
            Xf::Same,
        ),
        r(
            C,
            "boringSidebarEnabled",
            Mac,
            "pref.labs.boringSidebar",
            Xf::Same,
        ),
        r(
            C,
            "boringSidebarEnabled",
            Ios,
            "fondation.mobile.boringSidebar",
            Xf::Same,
        ),
        n(
            C,
            "boringSidebarMultilineRows",
            "Multi-line rows of the boring sidebar (T3 value off, Fondation rows are single-line).",
        ),
        r(
            C,
            "toolCallVisibility",
            Mac,
            "pref.chat.toolCalls",
            Xf::Same,
        ),
        r(
            C,
            "screenReaderAnnouncements",
            Mac,
            "pref.chat.srAnnouncements",
            Xf::Same,
        ),
        r(
            C,
            "screenReaderWindowTitle",
            Mac,
            "pref.chat.srWindowTitle",
            Xf::Same,
        ),
        n(
            C,
            "threadDetailsUsageEnabled",
            "Usage row of the thread details (off in T3, off by default in Fondation).",
        ),
        n(
            C,
            "threadDetailsItems",
            "Thread details rows; T3 uses its defaults.",
        ),
        n(
            C,
            "threadDetailsOrder",
            "Thread details order; T3 uses its defaults.",
        ),
        n(
            C,
            "sidebarRowLayout",
            "Sidebar row layout; T3 uses its defaults.",
        ),
        r(
            C,
            "sidebarWorkingShelfEnabled",
            Mac,
            "pref.workingSection",
            Xf::Same,
        ),
        n(
            C,
            "sidebarProjectGroupingMode",
            "Grouping by repository is Fondation's only mode.",
        ),
        n(
            C,
            "sidebarProjectGroupingOverrides",
            "Per-project grouping; T3 has none set.",
        ),
        r(
            C,
            "sidebarProjectSortOrder",
            Mac,
            "pref.projectOrder",
            Xf::Same,
        ),
        n(
            C,
            "sidebarThreadSortOrder",
            "Threads are sorted by last update in Fondation (T3 value: updated_at).",
        ),
        r(C, "timestampFormat", Mac, "pref.timeFormat", Xf::Same),
        d(
            C,
            "voiceMicrophone",
            Target::None,
            "",
            Xf::Same,
            "Voice: empty means the system default microphone.",
        ),
        d(
            C,
            "voiceMicrophones",
            Target::None,
            "",
            Xf::Same,
            "Voice: devices seen by T3 (Chromium ids, not portable).",
        ),
        d(
            C,
            "voiceShortcutMode",
            Mac,
            "pref.voice.dictationMode",
            Xf::Same,
            "Voice: dictation shortcut mode.",
        ),
        d(
            C,
            "readAloud.provider",
            Mac,
            "pref.voice.readAloud",
            Xf::ReadAloud,
            "Voice: read aloud.",
        ),
        d(
            C,
            "readAloud.speed",
            Mac,
            "pref.readAloud.speed",
            Xf::Same,
            "Voice: read aloud speed.",
        ),
        d(
            C,
            "readAloud.skipCodeBlocks",
            Mac,
            "pref.readAloud.skipCode",
            Xf::Same,
            "Voice: skip code blocks.",
        ),
        d(
            C,
            "readAloud.voice",
            Target::None,
            "",
            Xf::Same,
            "Voice: T3 voice id (empty).",
        ),
        d(
            C,
            "readAloud.model",
            Target::None,
            "",
            Xf::Same,
            "Voice: T3 cloud model (empty).",
        ),
        d(
            C,
            "readAloud.environmentId",
            Target::None,
            "",
            Xf::Same,
            "Voice: environment of the read-aloud provider.",
        ),
        d(
            C,
            "readAloud.language",
            Target::None,
            "",
            Xf::Same,
            "Voice: read aloud language.",
        ),
        d(
            C,
            "readAloud.backgroundPlayback",
            Target::None,
            "",
            Xf::Same,
            "Voice: background playback.",
        ),
        d(
            C,
            "speechLanguage",
            Mac,
            "pref.voice.language",
            Xf::Same,
            "Voice: dictation language.",
        ),
        d(
            C,
            "speechTranslateToEnglish",
            Target::None,
            "",
            Xf::Same,
            "Voice: translate to English.",
        ),
        d(
            C,
            "speechCustomWords",
            Mac,
            "pref.voice.dictionary",
            Xf::NonEmpty,
            "Voice: custom words.",
        ),
        d(
            C,
            "speechSilenceFiltering",
            Mac,
            "pref.voice.silenceFiltering",
            Xf::Same,
            "Voice: silence filtering.",
        ),
        d(
            C,
            "speechStreaming",
            Mac,
            "pref.voice.streaming",
            Xf::Same,
            "Voice: streaming transcription.",
        ),
        d(
            C,
            "speechRemoveFillerWords",
            Mac,
            "pref.voice.removeFillers",
            Xf::Same,
            "Voice: remove filler words.",
        ),
        d(
            C,
            "speechPostProcessingPrompt",
            Target::None,
            "",
            Xf::Same,
            "Voice: post-processing prompt (T3 default).",
        ),
        d(
            C,
            "speechCorrectionWord",
            Mac,
            "pref.voice.correctionCue",
            Xf::Same,
            "Voice: correction cue word.",
        ),
        r(C, "language", Mac, "pref.language", Xf::Same),
        r(
            C,
            "snapShotEnabled",
            Mac,
            "pref.snapshots.enabled",
            Xf::Same,
        ),
        n(
            C,
            "snapShotIncludeAccessibility",
            "SnapShot sub-option (T3 default).",
        ),
        n(
            C,
            "snapShotShortcut",
            "SnapShot shortcut (T3 default: both Shift keys).",
        ),
        n(C, "snapShotPlaySound", "SnapShot sound (T3 default)."),
        n(C, "snapShotSound", "SnapShot sound (T3 default)."),
        n(C, "snapShotFlash", "SnapShot flash (T3 default)."),
        n(C, "snapShotAnimations", "SnapShot animations (T3 default)."),
        r(C, "wordWrap", Mac, "pref.appearance.wordWrap", Xf::Same),
        r(
            C,
            "mathRenderingEnabled",
            Mac,
            "pref.appearance.renderMath",
            Xf::Same,
        ),
        // ── desktop-settings.json ──
        ui(
            D,
            "mainWindowBounds",
            "Window position of the T3 desktop app.",
        ),
        n(
            D,
            "serverExposureMode",
            "Network exposure of the T3 server: Fondation's Remote access settings (connection area).",
        ),
    ]
}

fn is_secret_key(k: &str) -> bool {
    let l = k.to_ascii_lowercase();
    [
        "token",
        "secret",
        "password",
        "credential",
        "apikey",
        "api_key",
    ]
    .iter()
    .any(|s| l.contains(s))
        || l == "key"
        || l.ends_with("_key")
}

fn lookup<'a>(doc: &'a Value, path: &str) -> Option<&'a Value> {
    path.split('.').try_fold(doc, |v, k| v.get(k))
}

/// T3 provider instance id to the Fondation instance id.
pub fn map_instance(t3: &str) -> String {
    match t3 {
        "codex" => "codex-default".into(),
        "antigravity" => "gemini-acp".into(),
        "opencode" => "opencode-acp".into(),
        s if s.starts_with("claudeAgent") => provider_accounts::instance_id_for_t3(s),
        other => other.into(),
    }
}

fn model_of(v: &Value) -> Option<(String, String)> {
    let inst = v
        .get("instanceId")
        .or_else(|| v.get("provider"))
        .and_then(Value::as_str)?;
    let model = v.get("model").and_then(Value::as_str)?;
    let id = map_instance(inst);
    // OpenCode publie sa liste par ACP (`azure/gpt-6-sol`, même id que T3) : on garde le modèle.
    // Les autres instances ACP (Gemini) ne publient que `acp-default` : un id T3 comme
    // `gemini-4-neon` (modèle Antigravity) n'existe pas côté Fondation.
    let model = if id.ends_with("-acp") && id != "opencode-acp" {
        "acp-default".to_string()
    } else {
        model.to_string()
    };
    Some((id, model))
}

fn transform(xf: Xf, v: &Value, doc: &Value) -> Option<Value> {
    Some(match xf {
        Xf::Same => v.clone(),
        Xf::BoolStr(t, f) => json!(if v.as_bool()? { t } else { f }),
        Xf::Tag => v.get("_tag").cloned()?,
        Xf::NumStr => {
            let n = v.as_f64()?;
            json!(if n.fract() == 0.0 {
                format!("{}", n as i64)
            } else {
                format!("{n}")
            })
        }
        Xf::ModelSlash => {
            let (i, m) = model_of(v)?;
            json!(format!("{i}/{m}"))
        }
        Xf::ModelEffort => {
            let opts = v.get("options")?.as_array()?;
            let e = opts.iter().find(|o| {
                matches!(
                    o.get("id").and_then(Value::as_str),
                    Some("thought_level" | "reasoningEffort" | "effort")
                )
            })?;
            e.get("value").cloned()?
        }
        Xf::Favorites => {
            let list: Vec<String> = v
                .as_array()?
                .iter()
                .filter_map(model_of)
                .map(|(i, m)| {
                    if i == "claude-default" {
                        m
                    } else {
                        format!("{i}|{m}")
                    }
                })
                .collect();
            json!(list.join(","))
        }
        Xf::ReadAloud => json!(if v.as_str()? == "off" {
            "off"
        } else {
            "system"
        }),
        Xf::ProfileNames => {
            let names: Vec<&str> = v
                .as_array()?
                .iter()
                .filter_map(|p| p.get("name")?.as_str())
                .collect();
            if names.is_empty() {
                return None;
            }
            json!(serde_json::to_string(&names).ok()?)
        }
        Xf::ProfileName => {
            let id = v.as_str()?;
            let profiles = doc.get("browserProfiles")?.as_array()?;
            profiles
                .iter()
                .find(|p| p.get("id").and_then(Value::as_str) == Some(id))?
                .get("name")?
                .clone()
        }
        Xf::NonEmpty => {
            let a = v.as_array()?;
            if a.is_empty() {
                return None;
            }
            json!(serde_json::to_string(a).ok()?)
        }
    })
}

fn read_json(path: &Path) -> Value {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or(Value::Null)
}

/// `~/.t3/userdata`.
pub fn default_t3_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_default()
        .join(".t3/userdata")
}

fn redacted(key: &str, v: &Value) -> Value {
    if is_secret_key(key) && !v.is_object() && !v.is_array() {
        json!("<redacted>")
    } else {
        v.clone()
    }
}

/// Builds the plan. `current` of `kv` entries is read from the store; client preferences are
/// compared by the app that applies them.
pub fn build_plan(store: &FondationStore, t3_dir: &Path, now_ms: i64) -> Plan {
    let docs = [
        (Src::Server, read_json(&t3_dir.join("settings.json"))),
        (Src::Client, read_json(&t3_dir.join("client-settings.json"))),
        (
            Src::Desktop,
            read_json(&t3_dir.join("desktop-settings.json")),
        ),
    ];
    let doc = |s: Src| -> &Value { &docs.iter().find(|(x, _)| x.file() == s.file()).unwrap().1 };
    let mut entries = Vec::new();
    let rules = rules();
    for rule in &rules {
        let d = doc(rule.src);
        if rule.key == "rows" {
            continue;
        }
        let Some(v) = lookup(d, rule.path) else {
            continue;
        };
        let head = rule.path.split('.').next().unwrap_or(rule.path);
        let mut e = Entry {
            source: rule.src.file().into(),
            t3_key: rule.path.into(),
            t3_value: redacted(rule.path, v),
            target: rule.target,
            key: rule.key.into(),
            value: Value::Null,
            current: None,
            status: Status::NoEquivalent,
            note: rule.note.into(),
        };
        if is_secret_key(head) {
            e.status = Status::Skipped;
            e.note = "Secret: never imported.".into();
            entries.push(e);
            continue;
        }
        match rule.target {
            Target::None => {
                e.status = if rule.key == "ui" {
                    Status::UiState
                } else if rule.delegated {
                    Status::Delegated
                } else {
                    Status::NoEquivalent
                };
            }
            Target::Kv => match transform(rule.xf, v, d) {
                Some(val) => {
                    let cur = store.get_kv(rule.key).ok().flatten();
                    e.status = if cur.as_ref() == Some(&val) {
                        Status::Unchanged
                    } else {
                        Status::Apply
                    };
                    e.current = cur;
                    e.value = val;
                }
                None => {
                    e.status = Status::Skipped;
                    if e.note.is_empty() {
                        e.note = "Value not convertible.".into();
                    }
                }
            },
            Target::MacPref | Target::IosPref => match transform(rule.xf, v, d) {
                Some(val) => {
                    e.value = val;
                    e.status = Status::Client;
                }
                None => {
                    e.status = Status::Skipped;
                    e.note = format!("{} Empty in T3: the Fondation value is kept.", e.note)
                        .trim()
                        .to_string();
                }
            },
            Target::Provider | Target::Project => {}
        }
        entries.push(e);
    }
    // Keys of the T3 files the table does not know.
    for (src, d) in &docs {
        let Some(obj) = d.as_object() else { continue };
        for (k, v) in obj {
            let known = rules.iter().any(|r| {
                r.src.file() == src.file() && r.path.split('.').next() == Some(k.as_str())
            });
            if !known {
                entries.push(Entry {
                    source: src.file().into(),
                    t3_key: k.clone(),
                    t3_value: redacted(k, v),
                    target: Target::None,
                    key: String::new(),
                    value: Value::Null,
                    current: None,
                    status: if is_secret_key(k) {
                        Status::Skipped
                    } else {
                        Status::NoEquivalent
                    },
                    note: if is_secret_key(k) {
                        "Secret: never imported.".into()
                    } else {
                        "Unknown T3 key.".into()
                    },
                });
            }
        }
    }
    entries.extend(provider_entries(store, &docs[0].1));
    entries.extend(project_entries(store, t3_dir, &docs[0].1));
    Plan {
        t3_dir: t3_dir.display().to_string(),
        import_id: format!("t3-{now_ms}"),
        dry_run: true,
        entries,
        applied: 0,
        backup_file: None,
    }
}

/// Provider instances: reconciled with the instances already saved (same id, or same Claude folder).
fn provider_entries(store: &FondationStore, server: &Value) -> Vec<Entry> {
    let mut out = Vec::new();
    let Some(instances) = server.get("providerInstances").and_then(Value::as_object) else {
        return out;
    };
    let configs = store.list_provider_configs().unwrap_or_default();
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_default();
    for (t3_id, inst) in instances {
        let fid = map_instance(t3_id);
        let driver = inst.get("driver").and_then(Value::as_str).unwrap_or("");
        let enabled = inst.get("enabled").and_then(Value::as_bool).unwrap_or(true);
        let mut e = Entry {
            source: "settings.json".into(),
            t3_key: format!("providerInstances.{t3_id}"),
            t3_value: redact_obj(inst),
            target: Target::Provider,
            key: fid.clone(),
            value: Value::Null,
            current: None,
            status: Status::Unchanged,
            note: String::new(),
        };
        let existing = configs
            .iter()
            .find(|c| c.instance_id == fid)
            .cloned()
            .or_else(|| {
                // Same Claude folder under another id: reconcile with it instead of duplicating.
                let home_path = inst
                    .get("config")
                    .and_then(|c| c.get("homePath"))
                    .and_then(Value::as_str);
                (driver == "claudeAgent").then_some(())?;
                let probe = ProviderInstanceConfig {
                    instance_id: fid.clone(),
                    label: String::new(),
                    driver_kind: "claude".into(),
                    binary_path: None,
                    args: home_path
                        .map(|h| vec![format!("CLAUDE_CONFIG_DIR={h}")])
                        .unwrap_or_default(),
                    default_model: None,
                    enabled: true,
                    appearance: Default::default(),
                };
                let dir = provider_accounts::claude_dir(&probe, &home);
                configs
                    .iter()
                    .find(|c| {
                        c.driver_kind == "claude" && provider_accounts::claude_dir(c, &home) == dir
                    })
                    .cloned()
            });
        match existing {
            Some(cur) => {
                let mut want = cur.clone();
                want.enabled = enabled;
                if let Some(l) = inst
                    .get("displayName")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    want.label = l.to_string();
                }
                if let Some(c) = inst.get("accentColor").and_then(Value::as_str) {
                    want.appearance.accent_color = Some(c.to_string());
                }
                if let Some(h) = inst
                    .get("config")
                    .and_then(|c| c.get("homePath"))
                    .and_then(Value::as_str)
                {
                    want.args.retain(|a| !a.starts_with("CLAUDE_CONFIG_DIR="));
                    let h = h.trim().trim_end_matches('/');
                    if !h.is_empty() && h != "~/.claude" {
                        want.args.insert(0, format!("CLAUDE_CONFIG_DIR={h}"));
                    }
                }
                let want = provider_accounts::sanitize_config(want).unwrap_or_else(|_| cur.clone());
                e.key = cur.instance_id.clone();
                e.current = serde_json::to_value(&cur).ok();
                e.value = serde_json::to_value(&want).unwrap_or(Value::Null);
                e.status = if want == cur {
                    Status::Unchanged
                } else {
                    Status::Apply
                };
                e.note = "Saved instance, reconciled (name, color, folder, enabled).".into();
            }
            None if matches!(driver, "codex" | "antigravity" | "opencode") => {
                e.status = if enabled {
                    Status::Unchanged
                } else {
                    Status::NoEquivalent
                };
                e.note = if enabled {
                    format!("Built-in instance {fid}, enabled.")
                } else {
                    format!("Built-in instance {fid}: no per-instance switch yet.")
                };
            }
            None => {
                e.status = Status::Skipped;
                e.note = "Instance not created by the import (accounts are added in Settings > Providers).".into();
            }
        }
        out.push(e);
    }
    out
}

fn redact_obj(v: &Value) -> Value {
    match v {
        Value::Object(m) => Value::Object(
            m.iter()
                .map(|(k, x)| {
                    (
                        k.clone(),
                        if is_secret_key(k) {
                            json!("<redacted>")
                        } else {
                            redact_obj(x)
                        },
                    )
                })
                .collect::<Map<_, _>>(),
        ),
        other => other.clone(),
    }
}

/// Per-project settings: T3 project rows (`statev2.sqlite`, read only) and the per-project
/// overrides of `settings.json`, matched with Fondation projects by folder.
fn project_entries(store: &FondationStore, t3_dir: &Path, server: &Value) -> Vec<Entry> {
    let mut out = Vec::new();
    let projects = store.list_projects().unwrap_or_default();
    let by_root: BTreeMap<String, String> = projects
        .iter()
        .map(|p| (p.root_path.trim_end_matches('/').to_string(), p.id.clone()))
        .collect();
    let rows = read_t3_projects(&t3_dir.join("statev2.sqlite"));
    let t3_root: BTreeMap<String, String> = rows
        .iter()
        .map(|r| (r.id.clone(), r.root.clone()))
        .collect();
    for row in &rows {
        // T3's scratch folder is Fondation's "No project".
        let scratch = row.root.trim_end_matches('/').ends_with("/.t3/scratch");
        let no_project = projects
            .iter()
            .find(|p| scratch && p.id == crate::no_project::NO_PROJECT_ID)
            .map(|p| &p.id);
        let fid = no_project.or_else(|| by_root.get(row.root.trim_end_matches('/')));
        let mut base = Entry {
            source: "statev2.sqlite".into(),
            t3_key: format!("project.{}", row.title),
            t3_value: json!({"workspace_root": row.root}),
            target: Target::Project,
            key: fid.cloned().unwrap_or_default(),
            value: Value::Null,
            current: None,
            status: Status::Unchanged,
            note: String::new(),
        };
        let Some(fid) = fid else {
            base.status = Status::Skipped;
            base.note =
                "Project not in Fondation (projects are not created by the settings import)."
                    .into();
            out.push(base);
            continue;
        };
        base.note = "Already imported (matched by folder).".into();
        out.push(base);
        let mut kv = |t3_key: &str, t3v: Value, key: String, val: Value| {
            let cur = store.get_kv(&key).ok().flatten();
            out.push(Entry {
                source: "statev2.sqlite".into(),
                t3_key: format!("project.{}.{t3_key}", row.title),
                t3_value: t3v,
                target: Target::Kv,
                status: if cur.as_ref() == Some(&val) {
                    Status::Unchanged
                } else {
                    Status::Apply
                },
                current: cur,
                key,
                value: val,
                note: String::new(),
            });
        };
        if let Some(m) = row.env_mode.as_deref().filter(|s| !s.is_empty()) {
            kv(
                "defaultThreadEnvMode",
                json!(m),
                format!("settings.project.{fid}.defaultThreadEnvMode"),
                json!(m),
            );
        }
        if row.pinned {
            kv(
                "pinned_at",
                json!(true),
                format!("settings.project.{fid}.pinned"),
                json!(true),
            );
        }
        if row.archived {
            kv(
                "archived_at",
                json!(true),
                format!("settings.project.{fid}.archived"),
                json!(true),
            );
        }
        if row.auto_pull {
            kv(
                "auto_pull",
                json!(true),
                format!("settings.project.{fid}.autoPullDefault"),
                json!(true),
            );
        }
    }
    // Per-project overrides of settings.json, keyed by T3 project id.
    for (map_key, kv_suffix) in [
        ("projectAutoPullOverrides", "autoPullDefault"),
        ("projectAgentBrowserAccessOverrides", "agentBrowserAccess"),
    ] {
        let Some(m) = server.get(map_key).and_then(Value::as_object) else {
            continue;
        };
        for (t3_pid, v) in m {
            let fid = t3_root
                .get(t3_pid)
                .and_then(|root| by_root.get(root.trim_end_matches('/')));
            let Some(fid) = fid else { continue };
            let key = format!("settings.project.{fid}.{kv_suffix}");
            let cur = store.get_kv(&key).ok().flatten();
            out.push(Entry {
                source: "settings.json".into(),
                t3_key: format!("{map_key}.{t3_pid}"),
                t3_value: v.clone(),
                target: Target::Kv,
                status: if cur.as_ref() == Some(v) {
                    Status::Unchanged
                } else {
                    Status::Apply
                },
                current: cur,
                key,
                value: v.clone(),
                note: String::new(),
            });
        }
    }
    out
}

struct T3Project {
    id: String,
    title: String,
    root: String,
    env_mode: Option<String>,
    auto_pull: bool,
    pinned: bool,
    archived: bool,
}

fn read_t3_projects(db: &Path) -> Vec<T3Project> {
    use rusqlite::{Connection, OpenFlags};
    let Ok(conn) = Connection::open_with_flags(
        db,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) else {
        return Vec::new();
    };
    let Ok(mut st) = conn.prepare(
        "SELECT project_id, title, workspace_root, default_thread_env_mode, auto_pull, pinned_at IS NOT NULL, archived_at IS NOT NULL
         FROM projection_projects WHERE deleted_at IS NULL ORDER BY title",
    ) else {
        return Vec::new();
    };
    st.query_map([], |r| {
        Ok(T3Project {
            id: r.get(0)?,
            title: r.get(1)?,
            root: r.get(2)?,
            env_mode: r.get(3)?,
            auto_pull: r.get::<_, i64>(4)? != 0,
            pinned: r.get(5)?,
            archived: r.get(6)?,
        })
    })
    .map(|it| it.filter_map(Result::ok).collect())
    .unwrap_or_default()
}

/// Applies the daemon side of the plan (KV, providers) and publishes the client preferences.
/// The value each key had before the first import is kept in [`BACKUP_KEY`]; a full snapshot of
/// the KV, server settings and providers goes to `<data_dir>/backups/t3-import-<ms>.json`.
pub fn apply(store: &FondationStore, mut plan: Plan, now_ms: i64) -> Result<Plan, String> {
    plan.dry_run = false;
    let changes: Vec<&Entry> = plan
        .entries
        .iter()
        .filter(|e| e.status == Status::Apply && matches!(e.target, Target::Kv | Target::Provider))
        // Never a key `/api/kv` guards (no rule maps to one; kept so a future rule cannot).
        .filter(|e| !(e.target == Target::Kv && crate::bots_glue::kv_key_guarded(&e.key)))
        .collect();
    let client = client_prefs(&plan);
    let prev_client = store.get_kv(CLIENT_PREFS_KEY).ok().flatten();
    let client_changed = prev_client.as_ref().map(strip_id) != Some(strip_id(&client));
    if changes.is_empty() && !client_changed {
        return Ok(plan);
    }
    // Full snapshot file before any write.
    let dir = store.data_dir().join("backups");
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let file = dir.join(format!("t3-import-{now_ms}.json"));
    let snapshot = json!({
        "at_ms": now_ms,
        "server_settings": store.get_settings().ok(),
        "providers": store.list_provider_configs().unwrap_or_default(),
        "kv": changes.iter().filter(|e| e.target == Target::Kv).map(|e| (e.key.clone(), e.current.clone().unwrap_or(Value::Null))).collect::<Map<_, _>>(),
        "client_prefs": prev_client,
    });
    std::fs::write(
        &file,
        serde_json::to_vec_pretty(&snapshot).unwrap_or_default(),
    )
    .map_err(|e| e.to_string())?;
    // Original values, kept across several imports until an undo.
    let mut backup = store
        .get_kv(BACKUP_KEY)
        .ok()
        .flatten()
        .unwrap_or_else(|| json!({"kv": {}, "providers": {}}));
    for e in &changes {
        let section = if e.target == Target::Kv {
            "kv"
        } else {
            "providers"
        };
        let m = backup[section].as_object_mut().ok_or("bad backup")?;
        if !m.contains_key(&e.key) {
            m.insert(e.key.clone(), e.current.clone().unwrap_or(Value::Null));
        }
    }
    backup["updated_at_ms"] = json!(now_ms);
    backup["file"] = json!(file.display().to_string());
    store
        .put_kv(BACKUP_KEY, &backup, now_ms)
        .map_err(|e| e.to_string())?;
    let mut applied = 0;
    for e in changes {
        match e.target {
            Target::Kv => {
                store
                    .put_kv(&e.key, &e.value, now_ms)
                    .map_err(|x| x.to_string())?;
                applied += 1;
            }
            Target::Provider => {
                let cfg: ProviderInstanceConfig =
                    serde_json::from_value(e.value.clone()).map_err(|x| x.to_string())?;
                store
                    .upsert_provider_config(&cfg, now_ms)
                    .map_err(|x| x.to_string())?;
                applied += 1;
            }
            _ => {}
        }
    }
    if client_changed {
        let mut c = client;
        c["import_id"] = json!(plan.import_id);
        store
            .put_kv(CLIENT_PREFS_KEY, &c, now_ms)
            .map_err(|e| e.to_string())?;
    }
    for e in plan.entries.iter_mut() {
        if e.status == Status::Apply {
            e.current = Some(e.value.clone());
        }
    }
    plan.applied = applied;
    plan.backup_file = Some(file.display().to_string());
    let _ = store.put_kv(
        LAST_KEY,
        &json!({"import_id": plan.import_id, "at_ms": now_ms, "applied": applied, "backup_file": plan.backup_file}),
        now_ms,
    );
    Ok(plan)
}

fn strip_id(v: &Value) -> Value {
    let mut v = v.clone();
    if let Some(o) = v.as_object_mut() {
        o.remove("import_id");
    }
    v
}

/// Client preferences of the plan: `{undo: false, mac: {key: value}, ios: {key: value}}`.
pub fn client_prefs(plan: &Plan) -> Value {
    let mut mac = Map::new();
    let mut ios = Map::new();
    for e in &plan.entries {
        if e.status != Status::Client {
            continue;
        }
        match e.target {
            Target::MacPref => {
                mac.insert(e.key.clone(), e.value.clone());
            }
            Target::IosPref => {
                ios.insert(e.key.clone(), e.value.clone());
            }
            _ => {}
        }
    }
    json!({"undo": false, "mac": mac, "ios": ios})
}

/// Restores the values kept before the first import. Returns the keys restored. A key `/api/kv`
/// guards (`bots_glue::kv_key_guarded`: the bots cost ledger, `bots.stopped`, the prices, the
/// bots settings, the importer's own keys) is never restored: the import never writes one, so a
/// backup that holds one was not written by it (B-I1).
pub fn undo(store: &FondationStore, now_ms: i64) -> Result<Vec<String>, String> {
    let Some(backup) = store.get_kv(BACKUP_KEY).ok().flatten() else {
        return Ok(Vec::new());
    };
    let mut restored = Vec::new();
    if let Some(kv) = backup.get("kv").and_then(Value::as_object) {
        let skipped = kv
            .keys()
            .filter(|k| crate::bots_glue::kv_key_guarded(k))
            .count();
        if skipped > 0 {
            tracing::warn!(skipped, "t3_import_undo_guarded_keys_skipped");
        }
        for (k, v) in kv {
            if crate::bots_glue::kv_key_guarded(k) {
                continue;
            }
            if v.is_null() {
                store.delete_kv(k).map_err(|e| e.to_string())?;
            } else {
                store.put_kv(k, v, now_ms).map_err(|e| e.to_string())?;
            }
            restored.push(k.clone());
        }
    }
    if let Some(p) = backup.get("providers").and_then(Value::as_object) {
        for (id, v) in p {
            if let Ok(cfg) = serde_json::from_value::<ProviderInstanceConfig>(v.clone()) {
                store
                    .upsert_provider_config(&cfg, now_ms)
                    .map_err(|e| e.to_string())?;
                restored.push(format!("provider:{id}"));
            }
        }
    }
    // The apps restore their own backup of the client preferences.
    store
        .put_kv(
            CLIENT_PREFS_KEY,
            &json!({"undo": true, "import_id": format!("undo-{now_ms}"), "mac": {}, "ios": {}}),
            now_ms,
        )
        .map_err(|e| e.to_string())?;
    store.delete_kv(BACKUP_KEY).map_err(|e| e.to_string())?;
    let _ = store.put_kv(
        LAST_KEY,
        &json!({"undone_at_ms": now_ms, "restored": restored.len()}),
        now_ms,
    );
    Ok(restored)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// B-I1: a backup holding guarded keys (planted, never written by the import) restores none
    /// of them: the bots cost ledger, the prices, the never-capture list and `bots.stopped` stay
    /// as they are; an ordinary key is still restored.
    #[test]
    fn undo_never_restores_guarded_keys() {
        let (s, _d) = store();
        let cost = "bots.cost.bot_a.2026-12-16";
        let spent = json!({"day": "2026-12-16", "microUsd": 4_900_000});
        let prices = json!([{"model_id": "claude-opus-5-5", "input": 15.0}]);
        let never = json!(["com.1password.1password"]);
        s.put_kv(cost, &spent, 1).unwrap();
        s.put_kv("usage.model_prices", &prices, 1).unwrap();
        s.put_kv("bots.never_capture", &never, 1).unwrap();
        s.put_kv("bots.stopped", &json!(true), 1).unwrap();
        s.put_kv("settings.autoPullDefault", &json!(true), 1)
            .unwrap();
        let trap = json!({"kv": {
            "bots.cost.bot_a.2026-12-16": null,
            "usage.model_prices": [{"model_id": "claude-opus-5-5", "map_to": "claude-haiku-5-5"}],
            "bots.never_capture": [],
            "bots.stop_hotkey": "a",
            "bots.journal_retention_days": 0,
            "bots.stopped": false,
            "import.t3.clientPrefs": {"mac": {"x": 1}},
            "settings.autoPullDefault": null,
        }, "providers": {}});
        s.put_kv(BACKUP_KEY, &trap, 1).unwrap();
        let restored = undo(&s, 2).unwrap();
        assert_eq!(restored, ["settings.autoPullDefault"]);
        assert_eq!(s.get_kv(cost).unwrap(), Some(spent));
        assert_eq!(s.get_kv("usage.model_prices").unwrap(), Some(prices));
        assert_eq!(s.get_kv("bots.never_capture").unwrap(), Some(never));
        assert_eq!(s.get_kv("bots.stopped").unwrap(), Some(json!(true)));
        assert_eq!(s.get_kv("bots.stop_hotkey").unwrap(), None);
        assert_eq!(s.get_kv("bots.journal_retention_days").unwrap(), None);
        assert_eq!(s.get_kv("settings.autoPullDefault").unwrap(), None);
        assert_eq!(s.get_kv(BACKUP_KEY).unwrap(), None);
    }

    fn store() -> (FondationStore, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        (FondationStore::open(dir.path()).unwrap(), dir)
    }

    fn t3_dir() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("settings.json"),
            serde_json::to_vec(&json!({
                "defaultAutoPull": true,
                "removeAgentCreditsOnMerge": true,
                "favorites": [{"provider": "claudeAgent_claude_augura", "model": "claude-opus-5-5"},
                              {"provider": "claudeAgent", "model": "claude-opus-5-5"}],
                "textGenerationModelSelection": {"instanceId": "antigravity", "model": "m", "options": [{"id": "thought_level", "value": "low"}]},
                "githubToken": "s3cr3t",
                "providerInstances": {"claudeAgent": {"driver": "claudeAgent", "displayName": "Claude"},
                                      "codex": {"driver": "codex"}}
            }))
            .unwrap(),
        )
        .unwrap();
        std::fs::write(
            dir.path().join("client-settings.json"),
            serde_json::to_vec(&json!({
                "glassOpacity": 65, "diffFilesCollapsed": true, "browserDefaultViewport": {"_tag": "fill"},
                "browserDefaultZoomFactor": 1, "speechCustomWords": [], "brandNewKey": 1,
                "browserProfiles": [{"id": "p1", "name": "Safari Personal", "kind": "persistent"}],
                "browserDefaultProfileId": "p1"
            }))
            .unwrap(),
        )
        .unwrap();
        dir
    }

    fn find<'a>(p: &'a Plan, k: &str, key: &str) -> &'a Entry {
        p.entries
            .iter()
            .find(|e| e.t3_key == k && e.key == key)
            .unwrap_or_else(|| panic!("{k} -> {key}"))
    }

    #[test]
    fn plan_maps_values_and_never_exposes_secrets() {
        let (s, _d) = store();
        let t3 = t3_dir();
        let p = build_plan(&s, t3.path(), 1);
        assert_eq!(
            find(&p, "defaultAutoPull", "settings.autoPullDefault").status,
            Status::Apply
        );
        assert_eq!(
            find(&p, "defaultAutoPull", "pref.sc.autoPull").status,
            Status::Client
        );
        assert_eq!(
            find(&p, "favorites", "fu.modelFavorites").value,
            json!("claude-augura|claude-opus-5-5,claude-opus-5-5")
        );
        assert_eq!(
            find(
                &p,
                "textGenerationModelSelection",
                "pref.threads.textGenerationModel"
            )
            .value,
            json!("gemini-acp/acp-default")
        );
        assert_eq!(
            find(
                &p,
                "textGenerationModelSelection",
                "pref.threads.textGenerationEffort"
            )
            .value,
            json!("low")
        );
        assert_eq!(
            find(&p, "diffFilesCollapsed", "pref.diff.fileState").value,
            json!("collapsed")
        );
        assert_eq!(
            find(&p, "browserDefaultViewport", "pref.browser.defaultViewport").value,
            json!("fill")
        );
        assert_eq!(
            find(&p, "browserDefaultZoomFactor", "pref.browser.defaultZoom").value,
            json!("1")
        );
        assert_eq!(
            find(&p, "browserDefaultProfileId", "pref.browser.defaultProfile").value,
            json!("Safari Personal")
        );
        assert_eq!(
            find(&p, "speechCustomWords", "pref.voice.dictionary").status,
            Status::Skipped
        );
        assert_eq!(find(&p, "brandNewKey", "").status, Status::NoEquivalent);
        let secret = find(&p, "githubToken", "");
        assert_eq!(secret.status, Status::Skipped);
        assert_eq!(secret.t3_value, json!("<redacted>"));
        assert!(!serde_json::to_string(&p).unwrap().contains("s3cr3t"));
    }

    #[test]
    fn apply_is_idempotent_and_undo_restores() {
        let (s, _d) = store();
        let t3 = t3_dir();
        s.put_kv("settings.removeAgentCredits", &json!(false), 1)
            .unwrap();
        let p = apply(&s, build_plan(&s, t3.path(), 2), 2).unwrap();
        assert_eq!(p.applied, 2);
        assert!(
            p.backup_file
                .as_deref()
                .is_some_and(|f| Path::new(f).exists())
        );
        assert_eq!(
            s.get_kv("settings.autoPullDefault").unwrap(),
            Some(json!(true))
        );
        let client = s.get_kv(CLIENT_PREFS_KEY).unwrap().unwrap();
        assert_eq!(client["mac"]["pref.appearance.glassOpacity"], json!(65));
        assert_eq!(client["import_id"], json!("t3-2"));
        // Second run: nothing to write, same client prefs id.
        let again = build_plan(&s, t3.path(), 3);
        assert_eq!(again.count(Status::Apply), 0);
        let again = apply(&s, again, 3).unwrap();
        assert_eq!(again.applied, 0);
        assert_eq!(
            s.get_kv(CLIENT_PREFS_KEY).unwrap().unwrap()["import_id"],
            json!("t3-2")
        );
        // Undo: previous value back, key absent before removed again.
        let r = undo(&s, 4).unwrap();
        assert_eq!(r.len(), 2);
        assert_eq!(
            s.get_kv("settings.removeAgentCredits").unwrap(),
            Some(json!(false))
        );
        assert_eq!(s.get_kv("settings.autoPullDefault").unwrap(), None);
        assert_eq!(
            s.get_kv(CLIENT_PREFS_KEY).unwrap().unwrap()["undo"],
            json!(true)
        );
    }
}
