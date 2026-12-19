// Mots-clés de recherche des réglages, repris de T3 apps/mobile/src/features/settings/settings-search.ts
// (`SETTINGS_SEARCH_TERMS`) : ce que chaque page contient en plus du titre de sa ligne. Les clés sont
// les titres des pages Fondation (`MSHomeIndex.leaves`). Généré depuis la source T3, ne pas éditer à la main.

enum MSSettingsSearchTerms {
    static let byPage: [String: [String]] = [
        // T3 account
        "Fondation Account": ["sign in", "sign out", "login", "clerk", "connect"],
        // T3 SettingsEnvironments
        "Remote control": ["servers", "connections", "pair", "add environment", "remote", "linked environments", "link machine", "tailscale"],
        // T3 SettingsNotifications
        "Notifications": ["push", "alerts", "live activity", "agent activity"],
        // T3 SettingsAppearance
        "Appearance": ["show usage consumed", "usage limits", "usage bars", "bar direction", "used", "remaining", "quota", "percent", "theme", "dark mode", "light mode", "colors", "font size", "text size", "code", "diffs", "terminal", "word break", "math", "tool calls in chat", "hide tool calls", "commands edits searches", "work log", "zen", "final answers only"],
        // T3 SettingsThreadRows
        "Thread rows": ["thread list", "customize", "layout", "sidebar", "card", "branch", "worktree", "project name", "environment", "machine", "pull request", "issues", "provider", "agents", "subagents", "spacer", "hide", "row height"],
        // T3 SettingsNavigation
        "Navigation tabs": ["tabs", "tab order", "reorder", "hide tabs"],
        // T3 SettingsKeyboard
        "Keyboard": ["return key", "send message", "new line", "hardware keyboard"],
        // T3 SettingsVoice
        "Voice": ["microphone", "dictation", "transcription", "transcribe on", "transcription model", "this device", "environment", "on-device", "audio input", "preferred microphone", "microphone order", "bluetooth", "read aloud", "text to speech", "speech provider"],
        // T3 SettingsScheduledTasks
        "Scheduled tasks": ["automations", "schedule", "cron", "recurring", "webhook"],
        // T3 SettingsProjectOverview
        "Projects": ["project", "overview", "checkouts", "delete project", "pin", "pinned projects"],
        // T3 SettingsOrganization
        "General": ["language", "locale", "translation", "english", "project grouping", "group projects", "organization", "sidebar", "working section", "new threads", "last project", "open on launch", "startup", "launch", "new chat", "last chat"],
        // T3 SettingsThreads
        "Threads": ["new threads", "default workspace", "default permissions", "access", "response streaming", "preview browser", "browser access", "auto-settle", "settle", "snooze", "usage limits", "auto-resume", "thread behavior"],
        // T3 SettingsFollowUp
        "Chat": ["follow-ups", "queue", "steer", "while the agent is running", "attachments", "resize image attachments", "image resizing", "downscale", "2000px", "full resolution", "original size", "opening threads", "last message", "haptics", "streaming haptics", "vibration", "vibrate"],
        // T3 SettingsArchive
        "Archive": ["archive", "archived", "restore", "unarchive"],
        // T3 SettingsProviderAccounts
        "Providers": ["provider accounts", "codex", "claude", "cursor", "opencode", "sign in", "login", "auth"],
        // T3 SettingsEnvironmentSourceControl
        "Source control & issues": ["git", "pull requests", "co-authors", "agent credits", "default branch", "automatically pull", "clone into host folders", "ghq"],
        // T3 SettingsWorktrees
        "Worktrees": ["worktree", "branch naming", "branch prefix", "submodules", "start from remote"],
        // T3 SettingsLabs
        "Labs": ["beta", "boring sidebar", "group by project", "project folders", "fast worktree checkout", "clone cache", "background compaction", "agent feedback"],
        // T3 SettingsEnvironmentMaintenance
        "Maintenance": ["updates", "provider updates", "restart", "manage environments"],
        // T3 SettingsAbout
        "About": ["version", "diagnostics", "client storage", "cache", "legal", "privacy", "terms", "open source licenses"],
    ]
}
