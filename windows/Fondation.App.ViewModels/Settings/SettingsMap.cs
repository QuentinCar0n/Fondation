using Fondation.App.Core;

namespace Fondation.App.Settings;

/// <summary>
/// A group of settings (SettingsPage of SettingsRootView.swift): the unit an area builds. Its slug is in
/// the links and in <c>AppRegistry.SettingsPage</c>.
/// </summary>
/// <param name="Name">Its title on the page.</param>
/// <param name="NavTitle">Its name in the list and the search, in the advanced interface.</param>
/// <param name="SimpleNavTitle">The same in the simple one.</param>
/// <param name="HasScopeBar">It starts with "Applying settings for".</param>
/// <param name="Keywords">Its settings, for the search and the palette.</param>
/// <param name="SimpleKeywords">Those the simple interface shows; null: all.</param>
public sealed record SettingsGroup(
    string Slug, string Name, string NavTitle, string SimpleNavTitle, bool HasScopeBar, string[] Keywords, string[]? SimpleKeywords);

/// <summary>An entry of the list on the left (SettingsDestination): one or more groups, one under the other.</summary>
public sealed record SettingsPlace(string Slug, string Title, string Icon, bool Advanced, string[] Simple, string[] Full);

/// <summary>The settings as the Mac orders them.</summary>
public static class SettingsMap
{
    public static IReadOnlyList<SettingsGroup> Groups { get; } =
    [
        new("general", "General", "General", "General", false,
            ["Navigation entries", "Project grouping", "Boring sidebar", "Project order", "Working section", "Unpin confirmation", "Archive confirmation", "Delete confirmation", "Terminal close confirmation", "Quit shortcut", "Language", "Time format", "Ask before deleting or archiving"],
            ["Language", "Ask before deleting or archiving"]),
        new("appearance", "Appearance", "Appearance", "Appearance", false,
            ["Color scheme", "Theme", "Text size", "Themes", "Working indicator", "Contrast", "Glass opacity", "Chat width", "HTML preview width", "Thread details", "Sidebar thread rows", "Effort display", "Render math", "Interface font", "Monospace font", "Word wrap", "Translucent sidebar"],
            ["Color scheme", "Theme", "Themes", "Text size"]),
        new("chat", "Chat", "Chat", "Chat", false,
            ["Rich text composer", "Send with", "Send shortcut", "Follow-up behavior", "Subagents", "Side chats", "Tool calls in chat", "Screen reader"],
            ["Send with"]),
        new("diffs", "Diffs & pull requests", "Diffs & pull requests", "Diffs & pull requests", false,
            ["Diff layout", "Hide whitespace changes", "Default diff file state", "Diff colors", "Pull requests"],
            []),
        new("keybindings", "Keybindings", "Keybindings", "Keybindings", true,
            ["Shortcuts", "Keyboard", "keybindings.json"],
            []),
        new("voice", "Voice", "Voice", "Voice", true,
            ["Microphone", "Test microphone", "Dictation shortcut", "Transcribe with", "Silence filtering", "Remove filler words", "Dictionary", "Clean up transcripts", "Read aloud", "Speech provider"],
            ["Dictation shortcut", "Read aloud", "Speech provider"]),
        new("snap-shot", "SnapShots", "SnapShots", "SnapShots", false,
            ["Capture a window"],
            []),
        new("providers", "Providers", "Providers", "AI providers", true,
            ["AI providers", "Update all", "Add provider", "Binary path", "Launch arguments", "CODEX_HOME", "Models", "Sign in", "Install", "Usage providers", "Text generators", "Provider health check interval", "Compact idle threads"],
            ["AI providers", "Sign in", "Install"]),
        new("accounts", "Accounts", "Accounts", "Accounts", false,
            ["Accounts", "Add account", "Sign in", "Instructions", "Memory and history", "MCP servers", "Skills, agents and commands", "Settings and hooks", "When an account reaches its limit"],
            ["Accounts", "Add account", "Sign in", "When an account reaches its limit"]),
        new("tools", "Tools", "MCP servers", "MCP servers", true,
            ["MCP servers", "Add server", "Found in your agents", "Show servers from"],
            []),
        new("threads", "Threads", "Threads", "Defaults", true,
            ["Add project starts in", "Clone into host folders", "Default model", "Model", "Fallback model", "Permissions", "Workspace", "Snooze options", "Resume after usage limits", "Auto-settle", "Stream reasoning", "Automatic checkpoints"],
            ["Default model", "Model", "Permissions"]),
        new("browser", "Browser", "Browser", "Browser", true,
            ["Agent browser access", "Browser profiles", "Open links in", "Floating preview", "Search engine", "Recording frame rate", "Key presses", "Mouse presses"],
            []),
        new("devices", "Devices", "Devices", "Devices", true,
            ["Use devices", "Agents can use devices", "Device sources", "Local simulators", "Remote desktop", "Allow remote control", "Ask on connect"],
            []),
        new("scheduled-tasks", "Scheduled tasks", "Scheduled tasks", "Scheduled tasks", true,
            ["New task", "Run now"],
            []),
        new("projects", "Projects", "Projects", "Projects", true,
            ["Add project", "Pin", "Remove project", "Import projects", "Actions", "Add action", "Default branch", "Setup script"],
            ["Add project", "Pin", "Remove project"]),
        new("source-control", "Source control & issues", "Source control & issues", "GitHub", true,
            ["GitHub account", "GitHub App", "Automatically pull", "Remove agent credits", "Default merge method", "Git", "Jujutsu", "GitHub", "GitLab", "Bitbucket", "Azure DevOps", "Linear", "Jira", "Review guides"],
            ["GitHub account", "GitHub App", "GitHub"]),
        new("worktrees", "Worktrees", "Worktrees", "Worktrees", true,
            ["Worktree location", "Start from remote", "Branch naming", "Branch prefix", "Delete merged worktrees", "Delete inactive worktrees"],
            []),
        new("connections", "Environments", "Computers", "Computers", false,
            ["Computers", "Add computer", "Map", "List", "Add environment", "Machines"],
            ["Computers", "Add computer", "List", "Machines"]),
        new("connect", "Fondation Connect", "Account", "Account", false,
            ["Fondation Connect", "Enable Fondation Connect", "Sign in", "Relay online", "Require approval for new Fondation Connect devices", "Fondation Connect devices", "Allow", "Revoke", "Machines waiting to join", "Add machine", "Registered servers", "Deregister", "Passkey", "GitHub", "Apple"],
            ["Sign in", "Passkey", "GitHub", "Apple"]),
        new("access", "Sharing & access", "Security and login", "Security and login", false,
            ["MCP URL", "Preview tunnel", "Approve new devices", "Authorized clients", "Create link", "Pairing", "QR"],
            []),
        new("maintenance", "Maintenance", "Storage and diagnostics", "Storage and diagnostics", true,
            ["Provider update checks", "Continue threads after restarts", "Background activity", "Keep awake", "Delete old browser artifacts", "Delete old rotated logs", "Diagnostics"],
            []),
        new("labs", "Labs", "Labs", "Labs", true,
            ["Boring sidebar", "Guest links", "Linked environments", "Workflows", "Suggest next prompt", "MCP gateway", "Simlock", "Fast worktree checkout", "Agent feedback"],
            []),
        new("about", "About", "About", "About", false,
            ["Version", "Mobile app", "Paired devices", "Welcome page", "Privacy policy", "Open source licenses", "Show advanced settings"],
            ["Version", "Mobile app", "Privacy policy", "Open source licenses", "Show advanced settings"]),
        new("archived", "Archive", "Archived chats", "Archived chats", true,
            ["Archived chats", "Archived threads", "Restore", "Data controls"],
            null),
        new("customize", "Customize", "Customize", "Customize", false,
            ["Customize Fondation", "Providers", "MCP servers", "Skills", "Connectors", "Personality", "Memory"],
            []),
        new("connectors", "Connectors", "Connectors", "Connectors", false,
            ["Email", "Calendar", "Contacts", "Reminders", "Passwords", "Health", "Finances", "Location"],
            null),
        new("memory", "Memory", "Memory", "Memory", false,
            ["Conversation backup", "Back up now", "GitHub", "Repository", "Private repository", "fondation-memory", "MEMORY.md", "Use memory in new threads", "Exclude from backup"],
            ["Back up now", "Use memory in new threads", "Conversation backup"]),
        new("secrets", "Secrets", "Secrets", "Secrets", false,
            ["Secret providers", "1Password", "Add provider", "op", "Provider variables"],
            []),
        new("notifications", "Notifications", "Notifications", "Notifications", false,
            ["Notifications", "System notifications", "Sound", "In-app banners", "Taskbar badge", "Turn finished", "Needs approval", "Errors", "Pull request and CI updates", "Machine health", "Other devices", "History"],
            null),
        new("bots", "Bots", "Bots", "Bots", false,
            ["New bot", "Computer helper", "Permissions", "Stop shortcut", "Stop all bots", "Never captured", "Journal retention"],
            []),
        new("extensions", "Extensions", "Extensions", "Extensions", false,
            ["Extensions", "Automations", "Jumpspace", "Turn off", "Permissions"],
            null),
        new("jumpspace", "Jumpspace", "Jumpspace", "Jumpspace", false,
            ["Jumpspace", "Remote desktop", "Allow remote control", "Ask on connect", "Allowed devices", "Stop all"],
            null),
    ];

    public static IReadOnlyList<SettingsPlace> Places { get; } =
    [
        new("account", "Account", "Account", false, ["connect", "connections"], ["connect", "connections", "access", "secrets"]),
        new("general", "General", "SettingsGeneral", false,
            ["general", "appearance", "chat", "voice"], ["general", "appearance", "chat", "voice", "keybindings"]),
        new("notifications", "Notifications", "Bell", false, ["notifications"], ["notifications"]),
        new("agents", "Agents", "Sparkle", false,
            ["providers", "accounts", "threads", "connectors", "memory"],
            ["customize", "providers", "accounts", "threads", "tools", "connectors", "memory"]),
        new("projects", "Projects", "Folder", false, ["projects", "source-control", "archived"], ["projects", "archived"]),
        new("extensions", "Extensions", "Extension", false, ["extensions", "jumpspace"], ["extensions", "jumpspace"]),
        new("about", "About", "SettingsAbout", false, ["about"], ["about", "labs"]),
        new("git-pull-requests", "Git & pull requests", "Branch", true, [], ["source-control", "diffs", "worktrees"]),
        new("browser-and-devices", "Browser & devices", "Globe", true, [], ["browser", "devices", "snap-shot"]),
        new("automations", "Automations & bots", "Clock", true, [], ["scheduled-tasks", "bots"]),
        new("data", "Data & storage", "Storage", true, [], ["maintenance"]),
    ];

    /// <summary>Ids of the pages before they were simplified, still in links.</summary>
    private static readonly Dictionary<string, string> Legacy = new()
    {
        ["chatvoice"] = "chat", ["chat-voice"] = "chat", ["providerstools"] = "providers", ["providers-tools"] = "providers",
        ["threadsprojects"] = "threads", ["threads-projects"] = "threads", ["git"] = "source-control", ["browser-devices"] = "browser",
        ["sourcecontrol"] = "source-control", ["scheduled"] = "scheduled-tasks", ["snapshots"] = "snap-shot", ["environments"] = "connections",
        ["sharing"] = "access", ["archive"] = "archived", ["fondation connect"] = "connect",
    };

    public static SettingsGroup? Group(string slug) => Groups.FirstOrDefault(g => g.Slug == slug);

    public static string[] Members(this SettingsPlace place, bool advanced) => advanced ? place.Full : place.Simple;

    /// <summary>
    /// The place a link opens and the group in it. A group that the simple interface hides leads to the place
    /// that holds it in the advanced one.
    /// </summary>
    public static (SettingsPlace Place, SettingsGroup? Group)? Find(string slug, bool advanced)
    {
        var key = slug.Trim().ToLowerInvariant();
        key = Legacy.GetValueOrDefault(key, key);
        // A group before a place: "general" is both, and the group is what was asked for.
        var named = Group(key) ?? Groups.FirstOrDefault(g => g.Name.Equals(key, StringComparison.OrdinalIgnoreCase));
        if (named is { } group)
        {
            var place = Places.FirstOrDefault(p => p.Members(advanced).Contains(group.Slug)) ?? Places.First(p => p.Full.Contains(group.Slug));
            return (place, group);
        }
        return Places.FirstOrDefault(p => p.Slug == key) is { } found ? (found, null) : null;
    }
}
