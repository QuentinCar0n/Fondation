import AppKit
import FondationKit
import Foundation

/// Toutes les préférences locales de la fenêtre Settings (UserDefaults, préfixe `pref.`).
/// Les vues utilisent `@AppStorage(Pref.x)`; le reste de l'app lit les mêmes clés.
enum Pref {
    // General
    static let threadNotifications = "pref.threadNotifications"   // "off" | "notifications" | "sound" | "notifications-and-sound"
    static let inAppNotifications = "pref.inAppNotifications"     // Bool
    // Settings > Notifications (NoticeCenter, design/notifications/inventory.md)
    static let notifyDockBadge = "pref.notify.dockBadge"          // Bool, unread count on the Dock icon
    static func notifyCategory(_ s: NoticeSetting) -> String { "pref.notify.\(s.rawValue)" } // Bool
    static let navSearch = "pref.nav.search"                      // Bool
    static let navPRs = "pref.nav.prs"                            // Bool
    static let navSchedules = "pref.nav.schedules"                // Bool
    static let navIssues = "pref.nav.issues"                      // Bool
    static let navUsage = "pref.nav.usage"                        // Bool
    static let projectOrder = "pref.projectOrder"                 // "updated_at" | "created_at" | "name"
    static let workingSection = "pref.workingSection"             // Bool
    static let confirmUnpin = "pref.confirmUnpin"
    static let confirmArchive = "pref.confirmArchive"
    static let confirmDelete = "pref.confirmDelete"
    static let confirmTerminalClose = "pref.confirmTerminalClose"
    static let language = "pref.language"                         // "system" | "en" | "fr"
    static let timeFormat = "pref.timeFormat"                     // "locale" | "12h" | "24h"

    // Appearance
    static let themeName = "pref.appearance.theme"                // AccentPalette id (indigo, tide...) or legacy alias (t3code, iris...) or "custom:<name>"
    static let customThemes = "pref.appearance.customThemes"      // JSON [CustomTheme]
    static let contrast = "pref.appearance.contrast"              // Double 50...150 (%)
    static let glassOpacity = "pref.appearance.glassOpacity"      // Double 0...100 (%)
    static let chatWidth = "pref.appearance.chatWidth"            // "compact" | "comfortable" | "wide" | "full"
    static let htmlPreviewWidth = "pref.appearance.htmlPreviewWidth" // "chat" | "wide" | "full"
    static let effortDisplay = "pref.appearance.effortDisplay"    // "label" | "bars"
    static let renderMath = "pref.appearance.renderMath"          // Bool
    static let uiFontFamily = "pref.appearance.uiFontFamily"      // String ("" = système)
    static let uiFontSize = "pref.appearance.uiFontSize"          // Int px
    static let monoFontFamily = "pref.appearance.monoFontFamily"  // String ("" = SF Mono)
    static let codeFontSize = "pref.appearance.codeFontSize"      // Int px
    static let wordWrap = SharedPrefs.wordWrap                    // Bool
    static let codeLigatures = "pref.appearance.codeLigatures"    // Bool
    static let reduceMotion = "pref.appearance.reduceMotion"      // Bool
    static let panelAnimationMs = "pref.appearance.panelAnimationMs" // Int 0...500
    static let envIdentification = "pref.appearance.envIdentification" // "artwork" | "nightly" | "dev" | "version" | "none"
    static let composerContext = "pref.appearance.composerContext" // Bool
    static let separateFonts = "pref.appearance.separateFonts"    // Bool
    static let fontSmoothing = "pref.appearance.fontSmoothing"    // Bool
    static let promptFontFamily = "pref.appearance.promptFontFamily" // String
    static let terminalFontFamily = "pref.appearance.terminalFontFamily" // String
    static let promptFontSize = "pref.appearance.promptFontSize"  // Int px (T3 fontSizePrompt)
    static let terminalFontSize = "pref.appearance.terminalFontSize" // Int px (T3 fontSizeTerminal)

    // Chat
    static let richTextComposer = "pref.chat.richTextComposer"    // Bool
    static let modelPickerStyle = "pref.chat.modelPicker"         // "full" | "minimal"
    static let modelChipLabel = "pref.chat.modelChipLabel"        // "full" | "compact" | "icon"
    static let sendShortcut = "pref.chat.sendShortcut"            // "enter" | "cmdEnter"
    static let composerSpellcheck = "pref.chat.spellcheck"        // Bool
    static let followUpBehavior = "pref.chat.followUpBehavior"    // "steer" | "queue"
    static let openSubagentsIn = "pref.chat.openSubagentsIn"      // "panel" | "main"
    static let toolCallsInChat = "pref.chat.toolCalls"            // "showAll" | "hideSuccessful" | "zen"
    static let screenReaderAnnouncements = "pref.chat.srAnnouncements" // "off" | "status" | "statusAndMessages" | "everything"
    static let screenReaderWindowTitle = "pref.chat.srWindowTitle" // Bool

    // Diffs & pull requests
    static let diffLayout = SharedPrefs.diffLayout                // "stacked" | "split"
    static let diffHideWhitespace = SharedPrefs.diffHideWhitespace // Bool
    static let diffFileState = SharedPrefs.diffFileState          // "collapsed" | "expanded"
    static let diffColors = "pref.diff.colors"                    // "red-green" | "blue-orange"
    static let openPanelsProactively = "pref.pr.openPanelsProactively" // Bool
    static let openPRsInApp = "pref.pr.openInApp"                 // Bool

    // Keybindings
    static let keybindings = "pref.keybindings"                   // JSON [Keybinding] (miroir serveur kv "keybindings")

    // Voice
    static let micOrder = "pref.voice.micOrder"                   // JSON [uniqueID]
    static let dictationMode = "pref.voice.dictationMode"         // "auto" | "toggle" | "hold"
    static let transcriber = "pref.voice.transcriber"             // "unset" | "apple" | "whisper"
    static let silenceFiltering = "pref.voice.silenceFiltering"   // Bool
    static let removeFillers = "pref.voice.removeFillers"         // Bool
    static let voiceDictionary = "pref.voice.dictionary"          // JSON [String] (partagé : kv "voice.sharedDictionary")
    static let cleanupTranscripts = "pref.voice.cleanup"          // Bool
    static let readAloud = "pref.voice.readAloud"                 // "off" | "system"

    // SnapShots
    static let snapshots = "pref.snapshots.enabled"               // Bool

    // Providers
    static let providerHealthInterval = "pref.providers.healthIntervalSecs" // Int
    static let compactIdleThreads = "pref.providers.compactIdle"  // "onReturn" | "never" | "afterHour"
    static let selectedProvider = "pref.providers.selected"       // instance id
    static func providerUsageAccess(_ id: String) -> String { "pref.provider.\(id).usageAccess" }
    static func providerAccent(_ id: String) -> String { "pref.provider.\(id).accent" }
    static func providerSignIn(_ id: String) -> String { "pref.provider.\(id).signInMethod" }

    // Threads
    static let addProjectBaseDir = "pref.threads.addProjectBaseDir" // String
    static let cloneIntoHostFolders = "pref.threads.cloneIntoHostFolders" // Bool
    static let defaultModel = "pref.threads.defaultModel"         // model id
    static let defaultEffort = "pref.threads.defaultEffort"       // "low" | "medium" | "high" | "max"
    static let fallbackModel = "pref.threads.fallbackModel"       // "instance/model" ou ""
    static let defaultWorkspace = "pref.threads.defaultWorkspace" // "local" | "worktree"
    static let snoozeOptions = "pref.threads.snoozeOptions"       // JSON [SnoozeOption]
    static let resumeAfterLimits = "pref.threads.resumeAfterLimits" // Bool
    static let snoozeUntilLimits = "pref.threads.snoozeUntilLimits" // Bool
    // Legacy local auto-settle keys: read once by AutoSettleSettings, copied to the daemon KV, deleted.
    static let autoSettleMerged = "pref.threads.autoSettleMerged" // Bool
    static let autoSettleInactive = "pref.threads.autoSettleInactive" // Bool
    static let autoSettleDays = "pref.threads.autoSettleDays"     // Int
    static let keepThreadsWithPR = "pref.threads.keepThreadsWithPR" // Bool
    static let textGenerationModel = "pref.threads.textGenerationModel" // "instance/model" ou ""
    static let textGenerationEffort = "pref.threads.textGenerationEffort" // "low" | "medium" | "high"
    static let threadTitleInstructions = "pref.threads.titleInstructions" // String
    static let responseStreaming = "pref.threads.responseStreaming" // "turn" | "paragraph"

    // Browser
    static let browserAgentAccess = "pref.browser.agentAccess"
    static let browserProfiles = "pref.browser.profiles"          // JSON [String]
    static let browserDefaultProfile = "pref.browser.defaultProfile"
    static let openLinksIn = "pref.browser.openLinksIn"           // "system" | "app"
    static let autoShowPreview = "pref.browser.autoShowPreview"
    static let searchEngine = "pref.browser.searchEngine"         // "duckduckgo" | "google" | "bing" | "kagi"
    static let browserBlockPopups = "pref.browser.blockPopups"
    static let recordingFps = "pref.browser.recordingFps"         // "30" | "60"
    static let recordKeys = "pref.browser.recordKeys"
    static let recordMouse = "pref.browser.recordMouse"
    static let browserViewport = "pref.browser.defaultViewport"   // "fill" | "responsive" | preset id
    static let browserViewportW = "pref.browser.defaultViewportW" // Int
    static let browserViewportH = "pref.browser.defaultViewportH" // Int
    static let browserZoom = "pref.browser.defaultZoom"           // "1", "1.25"...
    static let browserAppearance = "pref.browser.defaultAppearance" // "system" | "light" | "dark"

    // Devices
    static let deviceHub = "pref.devices.hub"
    static let agentDeviceAccess = "pref.devices.agentAccess"
    static let deviceSources = "pref.devices.sources"             // JSON [String]

    // Source control
    static let autoPull = "pref.sc.autoPull"
    static let removeAgentCredits = "pref.sc.removeAgentCredits"
    static let mergeMethod = "pref.sc.mergeMethod"                // "last" | "squash" | "merge" | "rebase"
    static let lastMergeMethod = "activity.pr.mergeMethod"        // last method picked in a merge menu
    static let gitEnabled = "pref.sc.gitEnabled"
    static func offerHost(_ id: String) -> String { "pref.sc.offer.\(id)" }
    static let commitWriting = "pref.sc.commitWriting"            // "repo_conventions" | "conventional" | "plain"
    static let reviewGuides = "pref.sc.reviewGuides"
    static let hideAccounts = "pref.sc.hideAccounts"
    static let commitInstructions = "pref.sc.commitInstructions"  // String (commitWriting == "custom")
    static let followPRTemplates = "pref.sc.followPRTemplates"    // Bool
    static let writerModelOn = "pref.sc.writerModelOn"            // Bool
    static let writerModel = "pref.sc.writerModel"                // "instance/model"
    static let reviewModelOn = "pref.sc.reviewModelOn"            // Bool
    static let reviewModel = "pref.sc.reviewModel"                // "instance/model"
    static let reviewInstructions = "pref.sc.reviewInstructions"  // String

    // Worktrees
    static let worktreeLocation = "pref.wt.location"
    static let worktreeFromRemote = "pref.wt.startFromRemote"
    static let worktreeCopyEnv = "pref.wt.copyEnvFiles"
    static let worktreeBranchNaming = "pref.wt.branchNaming"      // "static" | "generated"
    static let worktreeBranchPrefix = "pref.wt.branchPrefix"
    static let worktreeDeleteWithThreads = "pref.wt.deleteWithThreads"
    static let worktreeDeleteMerged = "pref.wt.deleteMerged"
    static let worktreeKeepDirty = "pref.wt.keepDirty"
    static let worktreeSubmodules = "pref.wt.submodules"          // "recursive" | "top-level" | "none"
    static let worktreeBranchInstructions = "pref.wt.branchInstructions" // String (naming == "custom")
    static let worktreeSettledDays = "pref.wt.settledDays"        // Int, -1 = off
    static let worktreeDeleteUnchanged = "pref.wt.deleteUnchanged" // Bool
    static let worktreeKeepWhen = "pref.wt.keepWhen"              // "any-local-files" | "uncommitted-changes" | "tracked-changes"

    // Environments / Sharing
    static let environmentsView = "pref.env.view"                 // "map" | "list"
    static let previewTunnel = "pref.sharing.previewTunnel"

    // Maintenance
    static let providerUpdateChecks = "pref.maint.providerUpdateChecks"
    static let continueAfterRestart = "pref.maint.continueAfterRestart"
    static let backgroundProfile = "pref.maint.backgroundProfile" // "performance" | "balanced" | "saver"
    static let deleteBrowserArtifactsDays = "pref.maint.deleteBrowserArtifactsDays" // Int, 0 = off
    static let deleteLogsDays = "pref.maint.deleteLogsDays"       // Int, 0 = off
    static let lastCleanup = "pref.maint.lastCleanup"             // String

    // Labs
    static let boringSidebar = "pref.labs.boringSidebar"
    static let guestLinks = "pref.labs.guestLinks"
    static let linkedEnvironments = "pref.labs.linkedEnvironments"
    static let workflows = "pref.labs.workflows"
    /// Read by the composer (ComposerExtras.suggestionsEnabled), on by default.
    static let suggestNextPrompt = "pref.chat.suggestNextPrompt"
    static let suggestNextPromptDefault = true
    static let mcpGateway = "pref.labs.mcpGateway"
    static let simlock = "pref.labs.simlock"
    static let fastWorktreeCheckout = "pref.labs.fastWorktreeCheckout"
    static let agentFeedback = "pref.labs.agentFeedback"          // "off" | "ask" | "always"

    /// Efface toutes les préférences locales (y compris la nav et les raccourcis) : retour aux défauts des `@AppStorage`.
    static func resetAllDeviceDefaults() {
        let d = UserDefaults.standard
        for key in d.dictionaryRepresentation().keys where key.hasPrefix("pref.") {
            d.removeObject(forKey: key)
        }
        d.removeObject(forKey: "AppleLanguages")
    }
}

// ── Raccourcis clavier ──

struct Keybinding: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var command: String
    var shortcut: String       // ex. "cmd+shift+k"
    var when: String           // "" = Always
}

struct KeybindingCommand: Identifiable, Hashable {
    /// Identifiant unique de la ligne (T3 a parfois deux raccourcis par défaut pour une commande : `chat.new#2`).
    let id: String
    /// Commande T3 (`chat.new`), commune aux lignes en double.
    let command: String
    let title: String
    /// Groupe T3 (`navigation`, `threads`, `composer`, `terminal`, `preview`, `appearance`, `scripts`, `other`).
    let group: String
    let defaultShortcut: String
    let defaultWhen: String
}

enum KeybindingCatalog {
    /// Liste exacte des raccourcis par défaut de T3, dans l'ordre de la page Settings › Keybindings
    /// (libellés de `Bie`/`Vie`/`Hie`, défauts de `Ept`, clauses `when` normalisées comme T3 les affiche).
    static let commands: [KeybindingCommand] = [
        .init(id: "commandPalette.toggle", command: "commandPalette.toggle", title: "Command Palette: Toggle", group: "navigation", defaultShortcut: "cmd+k", defaultWhen: "!terminalFocus"),
        .init(id: "editor.openFavorite", command: "editor.openFavorite", title: "Editor: Open Favorite", group: "navigation", defaultShortcut: "cmd+o", defaultWhen: ""),
        .init(id: "filePicker.toggle", command: "filePicker.toggle", title: "File Picker: Toggle", group: "navigation", defaultShortcut: "cmd+p", defaultWhen: "!terminalFocus"),
        .init(id: "navigation.back", command: "navigation.back", title: "Navigation: Back", group: "navigation", defaultShortcut: "cmd+[", defaultWhen: "!terminalFocus"),
        .init(id: "navigation.forward", command: "navigation.forward", title: "Navigation: Forward", group: "navigation", defaultShortcut: "cmd+]", defaultWhen: "!terminalFocus"),
        .init(id: "projectSearch.toggle", command: "projectSearch.toggle", title: "Project Search: Toggle", group: "navigation", defaultShortcut: "shift+cmd+f", defaultWhen: "!terminalFocus"),
        .init(id: "rightPanel.close", command: "rightPanel.close", title: "Right Panel: Close", group: "navigation", defaultShortcut: "cmd+w", defaultWhen: "!terminalFocus"),
        .init(id: "rightPanel.new", command: "rightPanel.new", title: "Right Panel: New", group: "navigation", defaultShortcut: "cmd+t", defaultWhen: "rightPanelOpen && !terminalFocus"),
        .init(id: "rightPanel.toggle", command: "rightPanel.toggle", title: "Right Panel: Toggle", group: "navigation", defaultShortcut: "alt+cmd+b", defaultWhen: ""),
        .init(id: "rightPanel.toggleMaximized", command: "rightPanel.toggleMaximized", title: "Right Panel: Toggle Maximized", group: "navigation", defaultShortcut: "alt+cmd+e", defaultWhen: ""),
        .init(id: "sidebar.toggle", command: "sidebar.toggle", title: "Sidebar: Toggle", group: "navigation", defaultShortcut: "cmd+b", defaultWhen: ""),
        .init(id: "chat.find", command: "chat.find", title: "Chat: Find", group: "threads", defaultShortcut: "cmd+f", defaultWhen: "!terminalFocus && !previewFocus"),
        .init(id: "chat.new", command: "chat.new", title: "Chat: New", group: "threads", defaultShortcut: "cmd+n", defaultWhen: "!terminalFocus"),
        .init(id: "chat.new#2", command: "chat.new", title: "Chat: New", group: "threads", defaultShortcut: "shift+cmd+o", defaultWhen: "!terminalFocus"),
        .init(id: "chat.newLocal", command: "chat.newLocal", title: "Chat: New Local", group: "threads", defaultShortcut: "shift+cmd+n", defaultWhen: "!terminalFocus"),
        .init(id: "chat.newWithoutProject", command: "chat.newWithoutProject", title: "Chat: New Without Project", group: "threads", defaultShortcut: "alt+cmd+n", defaultWhen: "!terminalFocus"),
        .init(id: "pullRequest.copyNumber", command: "pullRequest.copyNumber", title: "Pull Request: Copy Number", group: "threads", defaultShortcut: "shift+cmd+k", defaultWhen: "!terminalFocus"),
        .init(id: "thread.copyReference", command: "thread.copyReference", title: "Pull Request: Copy Link or Thread", group: "threads", defaultShortcut: "shift+cmd+c", defaultWhen: "!terminalFocus"),
        .init(id: "thread.editQueuedMessage", command: "thread.editQueuedMessage", title: "Queue: Edit Last Queued Message", group: "threads", defaultShortcut: "alt+up", defaultWhen: "composerFocus"),
        .init(id: "thread.jump.1", command: "thread.jump.1", title: "Thread: Jump: 1", group: "threads", defaultShortcut: "cmd+1", defaultWhen: "!modelPickerOpen && isDesktop"),
        .init(id: "thread.jump.2", command: "thread.jump.2", title: "Thread: Jump: 2", group: "threads", defaultShortcut: "cmd+2", defaultWhen: "!modelPickerOpen && isDesktop"),
        .init(id: "thread.jump.3", command: "thread.jump.3", title: "Thread: Jump: 3", group: "threads", defaultShortcut: "cmd+3", defaultWhen: "!modelPickerOpen && isDesktop"),
        .init(id: "thread.jump.4", command: "thread.jump.4", title: "Thread: Jump: 4", group: "threads", defaultShortcut: "cmd+4", defaultWhen: "!modelPickerOpen && isDesktop"),
        .init(id: "thread.jump.5", command: "thread.jump.5", title: "Thread: Jump: 5", group: "threads", defaultShortcut: "cmd+5", defaultWhen: "!modelPickerOpen && isDesktop"),
        .init(id: "thread.jump.6", command: "thread.jump.6", title: "Thread: Jump: 6", group: "threads", defaultShortcut: "cmd+6", defaultWhen: "!modelPickerOpen && isDesktop"),
        .init(id: "thread.jump.7", command: "thread.jump.7", title: "Thread: Jump: 7", group: "threads", defaultShortcut: "cmd+7", defaultWhen: "!modelPickerOpen && isDesktop"),
        .init(id: "thread.jump.8", command: "thread.jump.8", title: "Thread: Jump: 8", group: "threads", defaultShortcut: "cmd+8", defaultWhen: "!modelPickerOpen && isDesktop"),
        .init(id: "thread.jump.9", command: "thread.jump.9", title: "Thread: Jump: 9", group: "threads", defaultShortcut: "cmd+9", defaultWhen: "!modelPickerOpen && isDesktop"),
        .init(id: "thread.next", command: "thread.next", title: "Thread: Next", group: "threads", defaultShortcut: "shift+cmd+]", defaultWhen: ""),
        .init(id: "thread.pin", command: "thread.pin", title: "Thread: Pin", group: "threads", defaultShortcut: "shift+cmd+p", defaultWhen: "!terminalFocus"),
        .init(id: "thread.previous", command: "thread.previous", title: "Thread: Previous", group: "threads", defaultShortcut: "shift+cmd+[", defaultWhen: ""),
        .init(id: "thread.settle", command: "thread.settle", title: "Thread: Settle", group: "threads", defaultShortcut: "shift+cmd+s", defaultWhen: "!terminalFocus"),
        .init(id: "thread.archive", command: "thread.archive", title: "Thread: Archive", group: "threads", defaultShortcut: "ctrl+cmd+a", defaultWhen: "!terminalFocus"),
        .init(id: "thread.steerQueuedMessage", command: "thread.steerQueuedMessage", title: "Queue: Send First Queued Message", group: "threads", defaultShortcut: "ctrl+enter", defaultWhen: "(!terminalFocus && (!editableFocus || composerFocus)) && ((isMac || !composerFocus) || composerEmpty)"),
        .init(id: "thread.steerQueuedMessage#2", command: "thread.steerQueuedMessage", title: "Queue: Send First Queued Message", group: "threads", defaultShortcut: "shift+cmd+enter", defaultWhen: "!terminalFocus"),
        .init(id: "thread.undo", command: "thread.undo", title: "Thread: Undo", group: "threads", defaultShortcut: "cmd+z", defaultWhen: "!terminalFocus && !editableFocus"),
        .init(id: "composer.branch", command: "composer.branch", title: "Composer: Branch", group: "composer", defaultShortcut: "shift+cmd+g", defaultWhen: "!terminalFocus"),
        .init(id: "composer.dictation", command: "composer.dictation", title: "Composer: Start or Finish Dictation", group: "composer", defaultShortcut: "shift+cmd+d", defaultWhen: "!terminalFocus"),
        .init(id: "composer.effort", command: "composer.effort", title: "Composer: Effort", group: "composer", defaultShortcut: "shift+cmd+e", defaultWhen: "!terminalFocus"),
        .init(id: "composer.host", command: "composer.host", title: "Composer: Host", group: "composer", defaultShortcut: "shift+cmd+h", defaultWhen: "!terminalFocus"),
        .init(id: "composer.mode", command: "composer.mode", title: "Composer: Mode", group: "composer", defaultShortcut: "shift+cmd+a", defaultWhen: "!terminalFocus"),
        .init(id: "composer.previousWorktree", command: "composer.previousWorktree", title: "Composer: Previous Worktree", group: "composer", defaultShortcut: "shift+cmd+l", defaultWhen: "!terminalFocus"),
        .init(id: "composer.sendAlternate", command: "composer.sendAlternate", title: "Composer: Opposite Queue or Steer Action", group: "composer", defaultShortcut: "cmd+enter", defaultWhen: "composerFocus && turnRunning"),
        .init(id: "composer.sendAndNewThread", command: "composer.sendAndNewThread", title: "Composer: Send and Start New Thread", group: "composer", defaultShortcut: "alt+cmd+enter", defaultWhen: "composerFocus && !draftThreadRoute"),
        .init(id: "composer.sendAndNextThread", command: "composer.sendAndNextThread", title: "Composer: Send and Go to Next Thread", group: "composer", defaultShortcut: "cmd+enter", defaultWhen: "(composerFocus && !draftThreadRoute) && !turnRunning"),
        .init(id: "composer.sendBackground", command: "composer.sendBackground", title: "Composer: Start in Background", group: "composer", defaultShortcut: "alt+cmd+enter", defaultWhen: "composerFocus && draftThreadRoute"),
        .init(id: "composer.sendBackground#2", command: "composer.sendBackground", title: "Composer: Start in Background", group: "composer", defaultShortcut: "cmd+enter", defaultWhen: "composerFocus && draftThreadRoute"),
        .init(id: "composer.stash", command: "composer.stash", title: "Composer: Stash", group: "composer", defaultShortcut: "cmd+s", defaultWhen: "!terminalFocus"),
        .init(id: "composer.workspace", command: "composer.workspace", title: "Composer: Workspace", group: "composer", defaultShortcut: "shift+cmd+x", defaultWhen: "!terminalFocus"),
        .init(id: "modelPicker.jump.1", command: "modelPicker.jump.1", title: "Model Picker: Jump: 1", group: "composer", defaultShortcut: "cmd+1", defaultWhen: "modelPickerOpen && isDesktop"),
        .init(id: "modelPicker.jump.2", command: "modelPicker.jump.2", title: "Model Picker: Jump: 2", group: "composer", defaultShortcut: "cmd+2", defaultWhen: "modelPickerOpen && isDesktop"),
        .init(id: "modelPicker.jump.3", command: "modelPicker.jump.3", title: "Model Picker: Jump: 3", group: "composer", defaultShortcut: "cmd+3", defaultWhen: "modelPickerOpen && isDesktop"),
        .init(id: "modelPicker.jump.4", command: "modelPicker.jump.4", title: "Model Picker: Jump: 4", group: "composer", defaultShortcut: "cmd+4", defaultWhen: "modelPickerOpen && isDesktop"),
        .init(id: "modelPicker.jump.5", command: "modelPicker.jump.5", title: "Model Picker: Jump: 5", group: "composer", defaultShortcut: "cmd+5", defaultWhen: "modelPickerOpen && isDesktop"),
        .init(id: "modelPicker.jump.6", command: "modelPicker.jump.6", title: "Model Picker: Jump: 6", group: "composer", defaultShortcut: "cmd+6", defaultWhen: "modelPickerOpen && isDesktop"),
        .init(id: "modelPicker.jump.7", command: "modelPicker.jump.7", title: "Model Picker: Jump: 7", group: "composer", defaultShortcut: "cmd+7", defaultWhen: "modelPickerOpen && isDesktop"),
        .init(id: "modelPicker.jump.8", command: "modelPicker.jump.8", title: "Model Picker: Jump: 8", group: "composer", defaultShortcut: "cmd+8", defaultWhen: "modelPickerOpen && isDesktop"),
        .init(id: "modelPicker.jump.9", command: "modelPicker.jump.9", title: "Model Picker: Jump: 9", group: "composer", defaultShortcut: "cmd+9", defaultWhen: "modelPickerOpen && isDesktop"),
        .init(id: "modelPicker.nextProvider", command: "modelPicker.nextProvider", title: "Model Picker: Next Provider", group: "composer", defaultShortcut: "shift+cmd+down", defaultWhen: "modelPickerOpen"),
        .init(id: "modelPicker.previousProvider", command: "modelPicker.previousProvider", title: "Model Picker: Previous Provider", group: "composer", defaultShortcut: "shift+cmd+up", defaultWhen: "modelPickerOpen"),
        .init(id: "modelPicker.toggle", command: "modelPicker.toggle", title: "Model Picker: Toggle", group: "composer", defaultShortcut: "shift+cmd+m", defaultWhen: "!terminalFocus"),
        .init(id: "terminal.close", command: "terminal.close", title: "Terminal: Close", group: "terminal", defaultShortcut: "cmd+w", defaultWhen: "terminalFocus"),
        .init(id: "terminal.new", command: "terminal.new", title: "Terminal: New", group: "terminal", defaultShortcut: "cmd+n", defaultWhen: "terminalFocus"),
        .init(id: "terminal.next", command: "terminal.next", title: "Terminal: Next", group: "terminal", defaultShortcut: "ctrl+alt+]", defaultWhen: "terminalFocus && !isMac"),
        .init(id: "terminal.next#2", command: "terminal.next", title: "Terminal: Next", group: "terminal", defaultShortcut: "shift+cmd+]", defaultWhen: "terminalFocus && isMac"),
        .init(id: "terminal.previous", command: "terminal.previous", title: "Terminal: Previous", group: "terminal", defaultShortcut: "ctrl+alt+[", defaultWhen: "terminalFocus && !isMac"),
        .init(id: "terminal.previous#2", command: "terminal.previous", title: "Terminal: Previous", group: "terminal", defaultShortcut: "shift+cmd+[", defaultWhen: "terminalFocus && isMac"),
        .init(id: "terminal.split", command: "terminal.split", title: "Terminal: Split", group: "terminal", defaultShortcut: "cmd+d", defaultWhen: "terminalFocus"),
        .init(id: "terminal.splitVertical", command: "terminal.splitVertical", title: "Terminal: Split Vertical", group: "terminal", defaultShortcut: "shift+cmd+d", defaultWhen: "terminalFocus"),
        .init(id: "terminal.toggle", command: "terminal.toggle", title: "Terminal: Toggle", group: "terminal", defaultShortcut: "cmd+j", defaultWhen: ""),
        .init(id: "diff.toggle", command: "diff.toggle", title: "Diff: Toggle", group: "preview", defaultShortcut: "cmd+d", defaultWhen: "!terminalFocus"),
        .init(id: "preview.find", command: "preview.find", title: "Preview: Find on Page", group: "preview", defaultShortcut: "cmd+f", defaultWhen: "previewFocus"),
        .init(id: "preview.focusUrl", command: "preview.focusUrl", title: "Preview: Focus URL", group: "preview", defaultShortcut: "cmd+l", defaultWhen: "previewFocus"),
        .init(id: "preview.refresh", command: "preview.refresh", title: "Preview: Refresh", group: "preview", defaultShortcut: "cmd+r", defaultWhen: "previewFocus"),
        .init(id: "preview.resetZoom", command: "preview.resetZoom", title: "Preview: Reset Zoom", group: "preview", defaultShortcut: "cmd+0", defaultWhen: "previewFocus"),
        .init(id: "preview.toggle", command: "preview.toggle", title: "Preview: Toggle", group: "preview", defaultShortcut: "shift+cmd+j", defaultWhen: ""),
        .init(id: "preview.zoomIn", command: "preview.zoomIn", title: "Preview: Zoom In", group: "preview", defaultShortcut: "cmd+plus", defaultWhen: "previewFocus"),
        .init(id: "preview.zoomIn#2", command: "preview.zoomIn", title: "Preview: Zoom In", group: "preview", defaultShortcut: "cmd+=", defaultWhen: "previewFocus"),
        .init(id: "preview.zoomOut", command: "preview.zoomOut", title: "Preview: Zoom Out", group: "preview", defaultShortcut: "cmd+-", defaultWhen: "previewFocus"),
        .init(id: "appearance.cycle", command: "appearance.cycle", title: "Appearance: Cycle", group: "appearance", defaultShortcut: "alt+shift+cmd+a", defaultWhen: "!terminalFocus"),
        .init(id: "theme.select", command: "theme.select", title: "Theme: Select", group: "appearance", defaultShortcut: "alt+cmd+a", defaultWhen: "!terminalFocus"),
        .init(id: "themeEditor.toggle", command: "themeEditor.toggle", title: "Theme Editor: Toggle", group: "appearance", defaultShortcut: "alt+shift+cmd+t", defaultWhen: ""),
        .init(id: "threadPanel.toggle", command: "threadPanel.toggle", title: "Thread Panel: Toggle", group: "other", defaultShortcut: "shift+cmd+b", defaultWhen: "!terminalFocus"),
        .init(id: "usage.open", command: "usage.open", title: "Usage: Toggle", group: "other", defaultShortcut: "cmd+u", defaultWhen: "!terminalFocus"),
        .init(id: "usage.cost", command: "usage.cost", title: "Usage: Cost", group: "other", defaultShortcut: "c", defaultWhen: "usagePageOpen"),
        .init(id: "usage.tokens", command: "usage.tokens", title: "Usage: Tokens", group: "other", defaultShortcut: "t", defaultWhen: "usagePageOpen"),
        .init(id: "usage.limits", command: "usage.limits", title: "Usage: Limits", group: "other", defaultShortcut: "l", defaultWhen: "usagePageOpen"),
        .init(id: "usage.period.day", command: "usage.period.day", title: "Usage: Period: Past 24h", group: "other", defaultShortcut: "shift+cmd+1", defaultWhen: "usagePageOpen"),
        .init(id: "usage.period.week", command: "usage.period.week", title: "Usage: Period: 7 days", group: "other", defaultShortcut: "shift+cmd+2", defaultWhen: "usagePageOpen"),
        .init(id: "usage.period.month", command: "usage.period.month", title: "Usage: Period: 30 days", group: "other", defaultShortcut: "shift+cmd+3", defaultWhen: "usagePageOpen"),
        .init(id: "usage.period.quarter", command: "usage.period.quarter", title: "Usage: Period: 90 days", group: "other", defaultShortcut: "shift+cmd+4", defaultWhen: "usagePageOpen"),
        .init(id: "view.reopenClosed", command: "view.reopenClosed", title: "Reopen Closed Tab", group: "other", defaultShortcut: "shift+cmd+t", defaultWhen: ""),
        .init(id: "workspace.focusNext", command: "workspace.focusNext", title: "Focus Next Workspace Area", group: "other", defaultShortcut: "f6", defaultWhen: ""),
        .init(id: "workspace.focusNext#2", command: "workspace.focusNext", title: "Focus Next Workspace Area", group: "other", defaultShortcut: "cmd+f6", defaultWhen: ""),
        .init(id: "workspace.focusPrevious", command: "workspace.focusPrevious", title: "Focus Previous Workspace Area", group: "other", defaultShortcut: "shift+cmd+f6", defaultWhen: ""),
        .init(id: "workspace.focusPrevious#2", command: "workspace.focusPrevious", title: "Focus Previous Workspace Area", group: "other", defaultShortcut: "shift+f6", defaultWhen: ""),
    ]

    /// Groupes T3 (`$Y` + `Other`), dans l'ordre d'affichage.
    static let groupTitles: [(id: String, title: String, prefixes: [String])] = [
        ("navigation", "Navigation", ["navigation", "sidebar", "rightPanel", "commandPalette", "filePicker", "projectSearch", "editor"]),
        ("threads", "Threads", ["thread", "chat", "pullRequest"]),
        ("composer", "Composer", ["composer", "modelPicker"]),
        ("terminal", "Terminal", ["terminal"]),
        ("preview", "Preview & diff", ["preview", "diff"]),
        ("appearance", "Appearance", ["theme", "appearance", "themeEditor"]),
        ("scripts", "Project scripts", ["script"]),
        ("other", "Other", []),
    ]

    /// Groupe d'une commande quelconque, selon son préfixe (règle `Mie` de T3).
    static func group(forCommand command: String) -> String {
        let base = String(baseCommand(command).split(separator: ".").first ?? "")
        return groupTitles.first { $0.prefixes.contains(base) }?.id ?? "other"
    }

    /// `chat.new#2` -> `chat.new`.
    static func baseCommand(_ id: String) -> String { String(id.split(separator: "#").first ?? Substring(id)) }

    /// Libellé T3 d'une commande (catalogue, sinon découpage `a.bC` -> `A: B C` comme `iX`).
    static func title(for id: String) -> String {
        if let c = command(id) { return c.title }
        if let t = KeybindingExtras.title(for: baseCommand(id)) { return t }
        let base = baseCommand(id)
        if let c = commands.first(where: { $0.command == base }) { return c.title }
        return base.split(separator: ".").map { part in
            let spaced = part.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
            return spaced.split(whereSeparator: { "-_ ".contains($0) }).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }.joined(separator: ": ")
    }

    static func command(_ id: String) -> KeybindingCommand? { commands.first { $0.id == id } }

    static var defaults: [Keybinding] {
        commands.map { Keybinding(id: "default.\($0.id)", command: $0.id, shortcut: $0.defaultShortcut, when: $0.defaultWhen) }
    }

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("FondationUltra", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("keybindings.json")
    }

    /// Lecture synchrone pour l'app : raccourcis courants (défauts si rien n'est enregistré).
    static func load() -> [Keybinding] {
        if let s = UserDefaults.standard.string(forKey: Pref.keybindings),
           let data = s.data(using: .utf8),
           let list = try? JSONDecoder().decode([Keybinding].self, from: data) {
            return migrate(list) ?? defaults
        }
        return defaults
    }

    /// Ancien catalogue (avant la copie exacte de T3) : identifiant -> (raccourci, when) par défaut.
    private static let legacyDefaults: [String: (String, String)] = [
        "chat.newAlt": ("shift+cmd+o", "!terminalFocus"), "pullRequest.copyLink": ("shift+cmd+c", "!terminalFocus"),
        "queue.editLast": ("alt+up", "composerFocus"), "run.stop": ("cmd+.", ""), "terminal.new": ("shift+cmd+j", ""),
        "diff.toggle": ("cmd+\\", ""), "terminal.toggle": ("cmd+j", ""),
    ]
    private static let legacyRename: [String: String] = [
        "chat.newAlt": "chat.new#2", "pullRequest.copyLink": "thread.copyReference", "queue.editLast": "thread.editQueuedMessage",
        "run.stop": "thread.stop",
    ]

    /// Liste enregistrée par l'ancien catalogue : `nil` si elle ne contient que des défauts inchangés
    /// (on repart des défauts T3), sinon la liste avec les commandes renommées.
    static func migrate(_ list: [Keybinding]) -> [Keybinding]? {
        guard list.contains(where: { legacyDefaults[$0.command] != nil || legacyRename[$0.command] != nil }) else { return list }
        let untouched = list.allSatisfy { kb in
            guard kb.id == "default.\(kb.command)" else { return false }
            if let l = legacyDefaults[kb.command] { return l == (kb.shortcut, kb.when) }
            if let c = command(kb.command) { return c.defaultShortcut == kb.shortcut && c.defaultWhen == kb.when }
            return false
        }
        if untouched { return nil }
        var out = defaults
        for kb in list where !(kb.id == "default.\(kb.command)" && (legacyDefaults[kb.command].map { $0 == (kb.shortcut, kb.when) } ?? (command(kb.command).map { $0.defaultShortcut == kb.shortcut && $0.defaultWhen == kb.when } ?? false))) {
            var k = kb
            k.command = legacyRename[kb.command] ?? kb.command
            if kb.id.hasPrefix("default."), let i = out.firstIndex(where: { $0.id == "default.\(k.command)" }) {
                k.id = out[i].id
                out[i] = k
            } else {
                out.append(k)
            }
        }
        return out
    }

    static func encode(_ list: [Keybinding]) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? enc.encode(list)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    /// Convertit "shift+cmd+k" en "⇧⌘K".
    static func glyphs(_ shortcut: String) -> String {
        guard !shortcut.isEmpty else { return "Unassigned" }
        var mods = ""
        var key = ""
        for part in shortcut.lowercased().split(separator: "+") {
            switch part {
            case "ctrl": mods += "⌃"
            case "alt", "opt", "option": mods += "⌥"
            case "shift": mods += "⇧"
            case "cmd", "command": mods += "⌘"
            case "up": key = "Up"
            case "down": key = "Down"
            case "left": key = "Left"
            case "right": key = "Right"
            case "enter", "return": key = "↩"
            case "esc", "escape": key = "Esc"
            case "space": key = "Space"
            case "tab": key = "Tab"
            case "plus": key = "+"
            default: key = part.uppercased()
            }
        }
        // Ordre macOS : ⌃⌥⇧⌘
        let order: [Character] = ["⌃", "⌥", "⇧", "⌘"]
        let sorted = order.filter { mods.contains($0) }.map(String.init).joined()
        return sorted + key
    }

    /// Construit un raccourci "alt+cmd+k" depuis un NSEvent clavier.
    static func shortcut(from event: NSEvent) -> String? {
        let f = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var parts: [String] = []
        if f.contains(.control) { parts.append("ctrl") }
        if f.contains(.option) { parts.append("alt") }
        if f.contains(.shift) { parts.append("shift") }
        if f.contains(.command) { parts.append("cmd") }
        let key: String
        switch event.keyCode {
        case 126: key = "up"
        case 125: key = "down"
        case 123: key = "left"
        case 124: key = "right"
        case 36: key = "enter"
        case 53: return nil
        case 49: key = "space"
        case 48: key = "tab"
        case 122: key = "f1"
        case 120: key = "f2"
        case 99: key = "f3"
        case 118: key = "f4"
        case 96: key = "f5"
        case 97: key = "f6"
        case 98: key = "f7"
        case 100: key = "f8"
        case 101: key = "f9"
        case 109: key = "f10"
        case 103: key = "f11"
        case 111: key = "f12"
        default:
            guard let c = event.charactersIgnoringModifiers?.lowercased(), !c.isEmpty else { return nil }
            key = c == "+" ? "plus" : c
        }
        parts.append(key)
        return parts.joined(separator: "+")
    }
}

// ── Options de snooze ──

struct SnoozeOption: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var when: String      // "after" | "today" | "tomorrow" | "monday" ... "sunday" | "indefinitely"
    var amount: Int = 1   // utilisé si when == "after"
    var unit: String = "hours" // "minutes" | "hours" | "days"
    var time: String = "09:00" // utilisé pour les jours

    static let defaults: [SnoozeOption] = [
        .init(when: "after", amount: 1, unit: "hours"),
        .init(when: "after", amount: 3, unit: "hours"),
        .init(when: "today", time: "18:00"),
        .init(when: "tomorrow", time: "09:00"),
        .init(when: "monday", time: "09:00"),
    ]

    static func load() -> [SnoozeOption] {
        guard let s = UserDefaults.standard.string(forKey: Pref.snoozeOptions),
              let d = s.data(using: .utf8),
              let list = try? JSONDecoder().decode([SnoozeOption].self, from: d) else { return defaults }
        return list
    }

    var label: String {
        switch when {
        case "after": return "In \(amount) \(amount == 1 ? String(unit.dropLast()) : unit)"
        case "today": return "This evening"
        case "tomorrow": return "Tomorrow"
        case "indefinitely": return "Indefinitely"
        default: return "Next \(when.capitalized)"
        }
    }

    /// Date cible calculée à partir de maintenant (nil = indéfiniment).
    func targetDate(from now: Date = Date()) -> Date? {
        let cal = Calendar.current
        let hm = time.split(separator: ":").compactMap { Int($0) }
        let h = hm.first ?? 9
        let m = hm.count > 1 ? hm[1] : 0
        switch when {
        case "after":
            let comp: Calendar.Component = unit == "minutes" ? .minute : unit == "days" ? .day : .hour
            return cal.date(byAdding: comp, value: amount, to: now)
        case "today":
            return cal.date(bySettingHour: h, minute: m, second: 0, of: now)
        case "tomorrow":
            return cal.date(byAdding: .day, value: 1, to: cal.date(bySettingHour: h, minute: m, second: 0, of: now) ?? now)
        case "indefinitely":
            return nil
        default:
            let names = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
            guard let idx = names.firstIndex(of: when) else { return nil }
            var dc = DateComponents()
            dc.weekday = idx + 1
            dc.hour = h
            dc.minute = m
            return cal.nextDate(after: now, matching: dc, matchingPolicy: .nextTime)
        }
    }
}

// ── Helpers système ──

enum SettingsShell {
    /// Exécute une commande via un shell de login et renvoie sa sortie (stdout + stderr).
    static func capture(_ command: String) async -> (status: Int32, output: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-lc", command]
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                do {
                    try p.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    cont.resume(returning: (p.terminationStatus, String(data: data, encoding: .utf8) ?? ""))
                } catch {
                    cont.resume(returning: (-1, error.localizedDescription))
                }
            }
        }
    }

    /// Ouvre Terminal.app sur une commande visible par l'utilisateur (installation, connexion...).
    static func runInTerminal(_ command: String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fondation-\(UUID().uuidString.prefix(8)).command")
        let script = "#!/bin/zsh -l\necho '$ \(command.replacingOccurrences(of: "'", with: "'\\''"))'\n\(command)\necho\necho 'Done. You can close this window.'\n"
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            NSWorkspace.shared.open(url)
        } catch {
            NSSound.beep()
        }
    }

    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    static func open(_ url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }
}

/// Encodage JSON compact pour les tableaux stockés en `@AppStorage`.
enum PrefJSON {
    static func decode<T: Decodable>(_ s: String, as: T.Type) -> T? {
        s.data(using: .utf8).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    static func encode<T: Encodable>(_ v: T) -> String {
        (try? JSONEncoder().encode(v)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}
