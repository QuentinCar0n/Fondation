using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Chats;

/// <summary>A line of the menu of a thread. <paramref name="Icon"/>: the name of a role of <c>AppIcon</c>.</summary>
public sealed record ChatMenuItem(string Title, string Icon = "None", Action? Run = null)
{
    /// <summary>At the right: a key, an hour.</summary>
    public string Detail { get; init; } = "";
    public IReadOnlyList<ChatMenuItem>? Items { get; init; }
    public bool Checked { get; init; }
    public bool Disabled { get; init; }
    public bool Destructive { get; init; }
    public bool SeparatorBefore { get; init; }

    /// <summary>The words of a second click: "Click again to archive".</summary>
    public string Confirm { get; init; } = "";
}

/// <summary>
/// The menus of the threads, as data (rowSMItems, bulkSMItems, groupMenu of FondationMacApp.swift). What opens a
/// dialog goes through <see cref="ShowDialog"/>. Lives on the UI thread.
/// </summary>
public sealed class ChatMenus(AppModel app, ChatsViewModel chats)
{
    /// <summary>An overlay of the area with its argument: see <see cref="ChatDialogs"/>.</summary>
    public Action<string, object> ShowDialog { get; set; } = (id, argument) => app.Shell.Overlays.Show(id, argument);

    private string Key(string command) => app.Keys.Hint(command) ?? "";

    /// <summary>What a right click on a row opens: for the whole selection when the row is in it.</summary>
    public IReadOnlyList<ChatMenuItem> OfRow(string id)
    {
        var chosen = chats.List.Selection;
        return chats.List.Advanced && chosen.Count > 1 && chosen.Contains(id) ? OfSeveral([.. chosen]) : OfThread(id);
    }

    public IReadOnlyList<ChatMenuItem> OfThread(string id) =>
        chats.List.Thread(id) is not { } t ? [] : chats.IsBotHome(id) ? OfBotHome(t) : chats.List.Advanced ? Advanced(t) : Simple(t);

    /// <summary>The choices of a snooze for these threads.</summary>
    public IReadOnlyList<ChatMenuItem> Snoozes(IReadOnlyList<string> ids)
    {
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        return
        [
            .. WallClock.Snoozes(app.Prefs, now).Select(s => new ChatMenuItem(s.Label, Run: () => _ = chats.SnoozeAsync(ids, s.UntilMs)) { Detail = s.Detail }),
            new(Texts.Snooze_Indefinitely, Run: () => _ = chats.SnoozeAsync(ids, Rust.SnoozeIndefinitelyMs())),
            new(Texts.Snooze_Custom, Run: () => ShowDialog(ChatDialogs.Snooze, ids)) { SeparatorBefore = true },
        ];
    }

    private IEnumerable<ChatMenuItem> Find(ThreadView t) =>
        app.Shell.ThreadId == t.id ? [new(Texts.ThreadMenu_Find, "FindInChat", () => app.Commands.Run("chat.find")) { Detail = Key("chat.find"), Disabled = !app.Commands.CanRun("chat.find") }] : [];

    private ChatMenuItem Pin(ThreadView t, bool separator = false) =>
        new(t.pinned ? Texts.ThreadMenu_Unpin : Texts.ThreadMenu_Pin, t.pinned ? "Unpin" : "Pin", () => _ = chats.PinAsync([t.id], !t.pinned)) { Detail = Key("thread.pin"), SeparatorBefore = separator };

    private ChatMenuItem Unread(ThreadView t) => new(Texts.ThreadMenu_MarkUnread, "Unread", () => chats.MarkUnread([t.id]));

    private ChatMenuItem Snooze(ThreadView t, bool working) =>
        t.snoozedUntilMs is not null ? new(Texts.ThreadMenu_Wake, "Snooze", () => _ = chats.WakeAsync([t.id]))
            : new(Texts.ThreadMenu_Snooze, "Snooze") { Disabled = working, Items = working ? null : Snoozes([t.id]) };

    private ChatMenuItem Rename(ThreadView t, bool separator) => new(Texts.ThreadMenu_Rename, "Rename", () => chats.List.StartRename(t.id)) { SeparatorBefore = separator };

    private IEnumerable<ChatMenuItem> Coordinator(ThreadView t)
    {
        var c = new CoordinatorThread(t.id, t.providerInstanceId, t.parentThreadId, t.linkOrigin, t.isSideChat, t.mode == "coordinator");
        if (!Rust.CanSwitchCoordinator(c)) return [];
        if (Rust.CoordinatorUnavailableReason(c, chats.Providers.List) is { } reason) return [new(Rust.CoordinatorTitle(), "People") { Disabled = true }, new(reason) { Disabled = true }];
        var on = t.mode == "coordinator";
        return [new(Rust.CoordinatorTitle(), "People", () => _ = chats.CoordinatorAsync(t.id, !on)) { Checked = on }];
    }

    private IEnumerable<ChatMenuItem> End(ThreadView t, bool working)
    {
        yield return new(Texts.ThreadMenu_Archive, "Archive", () => _ = chats.ArchiveAsync([t.id]))
        {
            SeparatorBefore = true, Disabled = working, Confirm = !working && app.Prefs.Bool("pref.confirmArchive") ? Texts.Archive_ClickAgain : "",
        };
        yield return new(app.Prefs.Bool("pref.confirmDelete") ? Texts.ThreadMenu_DeleteAsk : Texts.ThreadMenu_Delete, "Delete", () => _ = chats.DeleteAsync([t.id])) { Destructive = true };
    }

    private IReadOnlyList<ChatMenuItem> Simple(ThreadView t) =>
        [.. Find(t), Pin(t, app.Shell.ThreadId == t.id), .. Coordinator(t), Rename(t, true), .. End(t, Rust.IsRunWorking(t.status))];

    private IReadOnlyList<ChatMenuItem> OfBotHome(ThreadView t)
    {
        var working = Rust.IsRunWorking(t.status);
        return [.. Find(t), Pin(t, app.Shell.ThreadId == t.id), .. working ? [] : new[] { Unread(t) }, Snooze(t, working), Rename(t, true), Copies(t, true)];
    }

    private IReadOnlyList<ChatMenuItem> Advanced(ThreadView t)
    {
        var working = Rust.IsRunWorking(t.status);
        var settled = t.settledAtMs is not null;
        var renaming = chats.List.IsRegenerating(t.id);
        var ownFolder = t.worktreePath is { Length: > 0 } path && chats.List.Projects.All(p => !string.Equals(p.RootPath, path, StringComparison.OrdinalIgnoreCase));
        List<ChatMenuItem> items = [.. Find(t), Pin(t)];
        if (!working) items.Add(Unread(t));
        items.Add(Snooze(t, working));
        items.AddRange(Coordinator(t));
        items.Add(new(settled ? Texts.ThreadMenu_Unsettle : Texts.ThreadMenu_Settle, "Settle", () => _ = settled ? chats.UnsettleAsync([t.id]) : chats.SettleAsync([t.id])) { Detail = Key("thread.settle") });
        items.Add(Rename(t, true));
        items.Add(new(renaming ? Texts.Chats_Regenerating : Texts.ThreadMenu_Regenerate, "Refresh", () => _ = chats.RegenerateTitlesAsync([t.id])) { Disabled = renaming });
        items.Add(new(Texts.ThreadMenu_Move, "Folder", () => ShowDialog(ChatDialogs.Move, t.id)) { Disabled = working });
        items.Add(new(Texts.ThreadMenu_Organize, "Layers") { Items = Organize([t.id], t.groupName) });
        items.Add(new(Texts.ThreadMenu_Continue, "Laptop", () => ShowDialog(ChatDialogs.Continue, t.id)) { SeparatorBefore = true });
        if (app.Prefs.Bool("pref.labs.guestLinks") && app.Commands.CanRun("thread.shareWithGuest")) items.Add(new(Texts.ThreadMenu_Guest, "Person", () => app.Commands.Run("thread.shareWithGuest")));
        if (ownFolder) items.Add(new(Texts.ThreadMenu_TurnInto, "NewFolder", () => _ = chats.TurnIntoProjectAsync(t.id)) { Disabled = working });
        if (t.branch is { Length: > 0 } branch && branch != "main") items.Add(new(Texts.ThreadMenu_NewOnBranch.Fill(("branch", branch)), "NewChat", () => app.Shell.StartDraft(t.projectId)));
        items.Add(Copies(t, true));
        items.Add(new(Texts.ThreadMenu_Advanced, "Settings") { Items = More(t) });
        items.AddRange(End(t, working));
        return items;
    }

    /// <summary>Into a group, or out of it.</summary>
    private IReadOnlyList<ChatMenuItem> Organize(IReadOnlyList<string> ids, string? group)
    {
        var names = chats.List.Sections.groupNames;
        var grouped = group is { Length: > 0 } && group != "subagents";
        if (!grouped && names.Count == 0) return [new(Texts.Groups_AddTo, "Add", () => ShowDialog(ChatDialogs.Group, new GroupRequest(ids)))];
        var into = Groups(ids, grouped ? group : null);
        return grouped
            ? [new(Texts.Groups_MoveTo, "Layers") { Items = into }, new(Texts.Groups_Remove, "Clear", () => _ = chats.GroupAsync(ids, ""))]
            : [new(Texts.Groups_Add, "Layers") { Items = into }];
    }

    private IReadOnlyList<ChatMenuItem> Groups(IReadOnlyList<string> ids, string? except)
    {
        List<ChatMenuItem> into = [.. chats.List.Sections.groupNames.Where(n => n != except).Select(n => new ChatMenuItem(n, Run: () => _ = chats.GroupAsync(ids, n)))];
        into.Add(new(Texts.Groups_New, "Add", () => ShowDialog(ChatDialogs.Group, new GroupRequest(ids))) { SeparatorBefore = into.Count > 0 });
        return into;
    }

    private ChatMenuItem Copies(ThreadView t, bool separator)
    {
        List<ChatMenuItem> items = [new(Texts.Copies_Link, "Link", () => chats.CopyLink(t.id)), new(Texts.Copies_Path, "Folder", () => chats.CopyPath(t.id))];
        if (t.branch is { Length: > 0 } branch) items.Add(new(Texts.Copies_Branch, "Branch", () => chats.Copied(branch, Texts.Copy_Branch)));
        items.Add(new(Texts.Copies_Transcript, "Chat", () => _ = chats.CopyTranscriptAsync(t.id)));
        items.Add(new(Texts.Copies_Id, "Tag", () => chats.Copied(t.id, Texts.Copy_ThreadId)));
        return new(Texts.Copies_Title, "Copy") { Items = items, SeparatorBefore = separator };
    }

    private IReadOnlyList<ChatMenuItem> More(ThreadView t)
    {
        var never = t.autoSettleDisabledAtMs is not null;
        var project = chats.List.ProjectOf(t.projectId);
        var scope = project?.Id ?? "none";
        var scoped = chats.List.Scope == scope;
        var outside = chats.IsOutOfBackup(t.id);
        return
        [
            new(Texts.ThreadMenu_AutoSettle, "Clock")
            {
                Items =
                [
                    new(Texts.ThreadMenu_FollowSettings, Run: () => _ = chats.AutoSettleAsync(t.id, false)) { Checked = !never },
                    new(Texts.ThreadMenu_Never, Run: () => _ = chats.AutoSettleAsync(t.id, true)) { Checked = never },
                ],
            },
            new(outside ? Texts.ThreadMenu_IncludeBackup : Texts.ThreadMenu_ExcludeBackup, "Storage", () => _ = chats.SetOutOfBackupAsync(t.id, !outside)),
            new(scoped ? Texts.ThreadMenu_ShowAll : Texts.ThreadMenu_FilterBy.Fill(("project", project?.Name ?? Texts.Chats_NoProject)), "Filter", () => chats.List.SetScope(scoped ? "all" : scope)) { SeparatorBefore = true },
            new(Texts.ThreadMenu_ProjectSettings, "Settings", () => app.OpenSettings("projects")),
        ];
    }

    /// <summary>Several rows chosen.</summary>
    public IReadOnlyList<ChatMenuItem> OfSeveral(IReadOnlyList<string> ids)
    {
        var pinned = ids.Any(id => chats.List.Thread(id)?.pinned == true);
        string With(string text) => text.Fill(("count", ids.Count));
        return
        [
            new(With(pinned ? Texts.Bulk_Unpin : Texts.Bulk_Pin), pinned ? "Unpin" : "Pin", () => _ = chats.PinAsync(ids, !pinned)),
            new(With(Texts.Bulk_Snooze), "Snooze") { Items = Snoozes(ids) },
            new(With(Texts.Bulk_Settle), "Settle", () => _ = chats.SettleAsync(ids)),
            new(With(Texts.Bulk_Unread), "Unread", () => chats.MarkUnread(ids)),
            new(With(Texts.Bulk_Regenerate), "Refresh", () => _ = chats.RegenerateTitlesAsync(ids)),
            new(Texts.Bulk_AddToGroup, "Layers") { Items = Groups(ids, null) },
            new(With(Texts.Bulk_Delete), "Delete", () => _ = chats.DeleteAsync(ids)) { SeparatorBefore = true, Destructive = true },
        ];
    }

    public IReadOnlyList<ChatMenuItem> OfGroup(string name, IReadOnlyList<string> ids)
    {
        var threads = ids.Select(chats.List.Thread).OfType<ThreadView>().ToList();
        var pinned = threads.All(t => t.pinned);
        var asleep = chats.List.Sections.snoozed.Where(id => chats.List.Thread(id)?.groupName == name).ToList();
        List<ChatMenuItem> items =
        [
            new(Texts.Groups_NewThread, "NewChat", () => app.Shell.StartDraft(threads.FirstOrDefault()?.projectId)),
            new(pinned ? Texts.Groups_Unpin : Texts.Groups_Pin, pinned ? "Unpin" : "Pin", () => _ = chats.PinAsync(ids, !pinned)),
            new(Texts.Groups_Settle, "Settle", () => _ = chats.SettleAsync(ids)),
        ];
        if (asleep.Count > 0) items.Add(new(Texts.Groups_Wake, "Sunrise", () => _ = chats.WakeAsync(asleep)));
        items.Add(new(Texts.Groups_Snooze, "Snooze") { Items = Snoozes(ids) });
        items.Add(new(Texts.Groups_Rename, "Rename", () => ShowDialog(ChatDialogs.Group, new GroupRequest(ids, name))) { SeparatorBefore = true });
        items.Add(new(Texts.Groups_Ungroup, "Clear", () => _ = chats.GroupAsync(ids, "")));
        return items;
    }

    public IReadOnlyList<ChatMenuItem> OfFolder(ProjectInfo project)
    {
        var pinned = app.PinnedProjects.Contains(project.Id);
        return
        [
            new(Texts.Folders_NewChat, "NewChat", () => app.Shell.StartDraft(project.Id)),
            new(Texts.Folders_CopyPath, "Copy", () => chats.Copied(project.RootPath, Texts.Copy_Path)),
            new(pinned ? Texts.Folders_Unpin : Texts.Folders_Pin, pinned ? "Unpin" : "Pin", () => app.TogglePinnedProject(project.Id)),
            new(Texts.Folders_Settings, "Settings", () => app.OpenSettings("projects")),
        ];
    }

    public IReadOnlyList<ChatMenuItem> OfSettled() =>
    [
        new(Texts.Chats_ArchiveSettled, "Archive", () => _ = chats.ArchiveSettledAsync()) { Disabled = chats.List.SettledShown == 0 },
        new(Texts.Chats_ShowArchived, "Archive", () => app.OpenSettings("archive")),
    ];

    /// <param name="branch">The branch the project is on, or "".</param>
    public IReadOnlyList<ChatMenuItem> OfDraft(ProjectInfo? project, string branch, Action discard)
    {
        List<ChatMenuItem> copies = [];
        if (project is { RootPath.Length: > 0 }) copies.Add(new(Texts.Copies_Path, "Folder", () => chats.Copied(project.RootPath, Texts.Copy_Path)));
        if (branch.Length > 0) copies.Add(new(Texts.Copies_Branch, "Branch", () => chats.Copied(branch, Texts.Copy_Branch)));
        List<ChatMenuItem> items = [];
        if (copies.Count > 0) items.Add(new(Texts.Copies_Title, "Copy") { Items = copies });
        items.Add(new(Texts.Folders_Settings, "Settings", () => app.OpenSettings("projects")));
        items.Add(new(Texts.Draft_Discard, "Delete", discard) { Destructive = true, SeparatorBefore = true });
        return items;
    }
}

/// <summary>The overlays of the area.</summary>
public static class ChatDialogs
{
    public const string Snooze = "chats.snooze", Group = "chats.group", Move = "chats.move", Continue = "chats.continue", RowLayout = "chats.rowLayout", ProjectIcon = "chats.projectIcon";
}

/// <param name="Renaming">The group to rename, or null: a new one.</param>
public sealed record GroupRequest(IReadOnlyList<string> Ids, string? Renaming = null);
