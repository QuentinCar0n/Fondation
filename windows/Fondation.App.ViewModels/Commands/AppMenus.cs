namespace Fondation.App.Commands;

/// <summary>An item of a menu of the app. No <paramref name="Command"/>: a separator, or the parent of <paramref name="Items"/>.</summary>
public sealed record MenuEntry(string Title, string? Command = null, IReadOnlyList<MenuEntry>? Items = null)
{
    public static readonly MenuEntry Separator = new("");

    public bool IsSeparator => Command is null && Items is null;

    /// <summary>A key shown beside the item when the command has none in the catalog.</summary>
    public string? FixedKey { get; init; }
}

public sealed record AppMenu(string Id, string Title, IReadOnlyList<MenuEntry> Items);

/// <summary>
/// The menus of the Mac's menu bar (ShellCommands.swift), in its order. Windows shows them under the menu
/// button of the title bar. An area adds its own with <c>AppRegistry.Menu</c>.
/// </summary>
public static class AppMenus
{
    /// <summary>The settings page a command opens: <c>settings.keybindings</c>.</summary>
    public const string SettingsPrefix = "settings.", PermissionPrefix = "permission:", DraftPrefix = "draftIn:";

    public static IReadOnlyList<AppMenu> All { get; } =
    [
        new("file", Texts.Menu_File,
        [
            new(Texts.Menu_NewChat, "chat.new"),
            new(Texts.Menu_NewChatWithoutProject, "chat.newWithoutProject"),
            new(Texts.Menu_NewLocalChat, "chat.newLocal"),
            MenuEntry.Separator,
            new(Texts.Menu_AddProject, "addProject"),
            new(Texts.Menu_NewBot, "newBot"),
            MenuEntry.Separator,
            new(Texts.Menu_Settings, "settings") { FixedKey = "Ctrl+," },
            MenuEntry.Separator,
            new(Texts.Menu_Quit, "quit") { FixedKey = "Ctrl+Q" },
        ]),
        new("edit", Texts.Menu_Edit, [new(Texts.Menu_FindInChat, "chat.find")]),
        new("go", Texts.Menu_Go,
        [
            new(Texts.Menu_CommandPalette, "commandPalette.toggle"),
            new(Texts.Menu_GoToFile, "filePicker.toggle"),
            new(Texts.Menu_SearchProject, "projectSearch.toggle"),
            MenuEntry.Separator,
            new(Texts.Menu_Back, "navigation.back"),
            new(Texts.Menu_Forward, "navigation.forward"),
            new(Texts.Menu_PreviousChat, "thread.previous"),
            new(Texts.Menu_NextChat, "thread.next"),
            MenuEntry.Separator,
            new(Texts.Menu_PullRequests, "pullRequests"),
            new(Texts.Menu_Issues, "issues"),
            new(Texts.Menu_Usage, "usage.open"),
            new(Texts.Menu_Health, "health"),
        ]),
        new("chat", Texts.Menu_Chat,
        [
            new(Texts.Menu_Stop, "thread.stop"),
            MenuEntry.Separator,
            new(Texts.Menu_Model, "modelPicker.toggle"),
            new(Texts.Menu_Autonomy, null,
            [
                new(Texts.Permission_Supervised, PermissionPrefix + "supervised"),
                new(Texts.Permission_AutoAcceptEdits, PermissionPrefix + "auto_accept_edits"),
                new(Texts.Permission_Auto, PermissionPrefix + "auto"),
                new(Texts.Permission_FullAccess, PermissionPrefix + "full_access"),
            ]),
            MenuEntry.Separator,
            new(Texts.Menu_Pin, "thread.pin"),
            new(Texts.Menu_Settle, "thread.settle"),
            new(Texts.Menu_Rename, "rename"),
            new(Texts.Menu_RegenerateTitle, "thread.regenerateTitle"),
            new(Texts.Menu_Archive, "thread.archive"),
            MenuEntry.Separator,
            new(Texts.Menu_CopyLink, "thread.copyReference"),
            new(Texts.Menu_Undo, "thread.undo"),
        ]),
        new("view", Texts.Menu_View,
        [
            new(Texts.Menu_ToggleSidebar, "sidebar.toggle"),
            new(Texts.Menu_ToggleRightPanel, "rightPanel.toggle"),
            new(Texts.Menu_MaximizeRightPanel, "rightPanel.toggleMaximized"),
            new(Texts.Menu_ToggleChatDetails, "threadPanel.toggle"),
            MenuEntry.Separator,
            new(Texts.Menu_Changes, "diff.toggle"),
            new(Texts.Menu_Terminal, "terminal.toggle"),
            new(Texts.Menu_Preview, "preview.toggle"),
            new(Texts.Menu_ReopenClosedTab, "view.reopenClosed"),
            MenuEntry.Separator,
            new(Texts.Menu_Theme, "theme.select"),
            new(Texts.Menu_CycleAppearance, "appearance.cycle"),
            new(Texts.Menu_ThemeEditor, "themeEditor.toggle"),
            MenuEntry.Separator,
            new(Texts.Menu_FocusNext, "workspace.focusNext"),
            new(Texts.Menu_FocusPrevious, "workspace.focusPrevious"),
        ]),
        new("help", Texts.Menu_Help,
        [
            // Fondation Help, Report a Problem and Contact Support lead to placeholder addresses: hidden,
            // as every item without a handler (see CommandCenter.CanRun and MenuBuilder).
            new(Texts.Menu_FondationHelp, "help.open"),
            new(Texts.Menu_KeyboardShortcuts, SettingsPrefix + "keybindings"),
            new(Texts.Menu_Welcome, "welcome"),
            MenuEntry.Separator,
            new(Texts.Menu_ReportProblem, "help.report"),
            new(Texts.Menu_ContactSupport, "help.contact"),
            new(Texts.Menu_WhatsNew, "help.whatsNew"),
        ]),
    ];

    /// <summary>Items that are not shown at all while nothing handles them; the others are shown disabled.</summary>
    public static bool HiddenWithoutHandler(string command) => command.StartsWith("help.", StringComparison.Ordinal);
}
