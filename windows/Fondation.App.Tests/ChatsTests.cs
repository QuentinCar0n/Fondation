using System.Text.Json;
using Fondation.App.Chats;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>The threads of the sidebar on a fake daemon: sections, clicks, menus, actions and their undo.</summary>
public sealed class ChatsTests : IDisposable
{
    private readonly TestApp app = new();
    private readonly ChatsViewModel chats;
    private readonly ChatMenus menus;
    private readonly List<ChatQuestion> asked = [];
    private readonly List<(string Id, object Argument)> dialogs = [];

    public ChatsTests()
    {
        chats = new ChatsViewModel(app.Model, new ProviderBook(app.Core, a => a()), a => a()) { Ask = q => { asked.Add(q); return Task.FromResult(true); } };
        menus = new ChatMenus(app.Model, chats) { ShowDialog = (id, argument) => dialogs.Add((id, argument)) };
        app.Prefs.Set("pref.workingSection", true);
    }

    public void Dispose() => app.Dispose();

    private SidebarViewModel List => chats.List;

    private void Advanced(bool on = true) => app.Prefs.Set(SettingsNavViewModel.ModeKey, on ? "advanced" : "simple");

    private static ThreadInfo T(string id, Func<ThreadView, ThreadView>? with = null, string project = "p1", long at = 1000)
    {
        var view = new ThreadView(id, project, "Thread " + id, "idle", at);
        if (with is not null) view = with(view);
        return new ThreadInfo(view.id, view.projectId, view.title, view.status, view.updatedAtMs) { Full = view };
    }

    private string[] Keys => [.. List.Rows.Select(r => r.Key)];
    private string[] Shelves => [.. List.Shelves.Select(r => r.Key)];
    private JsonElement[] Commands => [.. app.Core.Requests.Where(r => r.StartsWith("POST /api/dispatch ", StringComparison.Ordinal)).Select(r => JsonDocument.Parse(r["POST /api/dispatch ".Length..]).RootElement.GetProperty("command"))];
    private static string[] Titles(IEnumerable<ChatMenuItem> items) => [.. items.Select(i => i.Title)];
    private static ChatMenuItem Item(IEnumerable<ChatMenuItem> items, string title) => items.Single(i => i.Title == title);

    [Fact]
    public void Threads_go_to_their_section()
    {
        var later = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + 3_600_000;
        app.Give(T("a", at: 5000), T("pin", t => t with { pinned = true }), T("run", t => t with { status = "running" }), T("nap", t => t with { snoozedUntilMs = later }),
            T("woke", t => t with { snoozedUntilMs = 5 }), T("ask", t => t with { pendingApprovals = 1 }), T("side", t => t with { isSideChat = true }), T("bot", project: "prj_bot_1"));
        Assert.Equal(["card:pin", "card:a", "card:ask", "card:woke"], Keys);
        Assert.Equal(["shelf:working", "shelf:snoozed", "shelf:settled"], Shelves);
        var rows = List.Rows.OfType<ThreadRow>().ToDictionary(r => r.Id);
        Assert.Equal(ThreadStatus.NeedsYou, rows["ask"].Status);
        Assert.True(rows["woke"].Face.Woke);
        ((ShelfRow)List.Shelves[1]).ToggleCommand.Execute(null);
        ((ShelfRow)List.Shelves[0]).ToggleCommand.Execute(null);
        Assert.Equal(["shelf:working", "card:run", "shelf:snoozed", "snoozed:nap", "shelf:settled"], Shelves);
        Assert.NotEmpty(((ThreadRow)List.Shelves[3]).Face.Moment);
    }

    [Fact]
    public void Clicks_choose_one_several_or_a_range()
    {
        app.Give(T("a", at: 4), T("b", at: 3), T("c", at: 2), T("d", at: 1));
        List.Click("a");
        Assert.Equal("a", app.Model.Shell.ThreadId);
        // The simple interface knows one thread at a time.
        List.Click("b", ctrl: true);
        Assert.Equal("b", app.Model.Shell.ThreadId);
        Advanced();
        List.Click("d", ctrl: true);
        Assert.Equal(["b", "d"], List.Selection.Order());
        Assert.Equal("b", app.Model.Shell.ThreadId);
        List.Click("a", shift: true);
        Assert.Equal(["a", "b", "c", "d"], List.Selection.Order());
        List.Click("c");
        Assert.Empty(List.Selection);
        List.Click("a", ctrl: true);
        List.ClearSelection();
        Assert.Equal(["c"], List.Rows.OfType<ThreadRow>().Where(r => r.IsSelected).Select(r => r.Id));
    }

    [Fact]
    public async Task Groups_show_in_the_advanced_interface()
    {
        app.Give(T("a", t => t with { groupName = "Ship" }, at: 3), T("b", at: 2), T("c", t => t with { groupName = "Ship" }, at: 1));
        Assert.Equal(3, List.Rows.Count);
        Advanced();
        Assert.Equal(["group:active:Ship", "card:a", "card:c", "card:b"], Keys);
        var group = (GroupRow)List.Rows[0];
        Assert.Equal(["a", "c"], group.ThreadIds);
        group.ToggleCommand.Execute(null);
        Assert.Equal(["group:active:Ship", "card:b"], Keys);
        Assert.Equal(["New thread in group", "Pin group", "Settle group", "Snooze group", "Rename group", "Ungroup threads"], Titles(menus.OfGroup("Ship", group.ThreadIds)));
        await chats.DropOnGroupAsync("b", "Ship");
        Assert.Equal(("update_thread", "b", "Ship"), (Commands[0].GetProperty("type").GetString(), Commands[0].GetProperty("thread_id").GetString(), Commands[0].GetProperty("group_name").GetString()));
        Assert.Equal(["Move to group", "Remove from group"], Titles(Item(menus.OfThread("a"), "Organize").Items!));
        Assert.Equal(["Ship", "New group…"], Titles(Item(Item(menus.OfThread("b"), "Organize").Items!, "Add to group").Items!));
    }

    [Fact]
    public void The_menu_follows_the_interface_and_the_thread()
    {
        app.Give(T("a", t => t with { branch = "fix/x", worktreePath = @"C:\trees\a" }), T("run", t => t with { status = "running" }));
        Assert.Equal(["Pin", Rust.CoordinatorTitle(), "Rename…", "Archive", "Delete…"], Titles(menus.OfRow("a")));
        Advanced();
        Assert.Equal(["Pin", "Mark as Unread", "Snooze", Rust.CoordinatorTitle(), "Settle", "Rename…", "Regenerate Title", "Move to Project…", "Organize", "Continue on Another Machine…",
            "Turn into Project", "New Chat on fix/x", "Copy", "Advanced", "Archive", "Delete…"], Titles(menus.OfRow("a")));
        Assert.Equal(["Link", "Path", "Branch", "Transcript", "Chat ID"], Titles(Item(menus.OfRow("a"), "Copy").Items!));
        Assert.Equal(["Add to group…"], Titles(Item(menus.OfRow("a"), "Organize").Items!));
        Assert.Equal("Click again to archive", Item(menus.OfRow("a"), "Archive").Confirm);
        app.Prefs.Set("pref.confirmArchive", false);
        app.Prefs.Set("pref.confirmDelete", false);
        Assert.Equal("", Item(menus.OfRow("a"), "Archive").Confirm);
        var running = menus.OfRow("run");
        Assert.DoesNotContain("Mark as Unread", Titles(running));
        Assert.True(Item(running, "Archive").Disabled && Item(running, "Snooze").Disabled && !Item(running, "Delete").Disabled);
        List.Click("a");
        Assert.Equal("Find in Chat", menus.OfRow("a")[0].Title);
        List.Click("run", ctrl: true);
        Assert.Equal(["Pin (2)", "Snooze (2)", "Settle (2)", "Mark as Unread (2)", "Regenerate Titles (2)", "Add to Group", "Delete (2)…"], Titles(menus.OfRow("run")));
    }

    [Fact]
    public void A_bots_home_keeps_the_short_menu()
    {
        Advanced();
        app.Give(T("home"));
        List.BotHomes = ["home"];
        Assert.Equal(["Pin", "Mark as Unread", "Snooze", "Rename…", "Copy"], Titles(menus.OfThread("home")));
    }

    [Fact]
    public async Task Settle_can_be_undone_for_ten_seconds()
    {
        app.Give(T("a"), T("b"));
        List.Click("a");
        await chats.SettleAsync(["a"]);
        Assert.Null(app.Model.Shell.ThreadId);
        Assert.Equal(("Settled,", "Settled 1 thread", "Undid settle of 1 thread"), (chats.Undo!.Summary, chats.Undo.Spoken, chats.Undo.Undone));
        await chats.UndoAsync();
        Assert.Null(chats.Undo);
        Assert.Equal([true, false], Commands.Select(c => c.GetProperty("settled").GetBoolean()));
        await chats.SnoozeAsync(["a", "b"], 5);
        Assert.Equal("Snoozed 2,", chats.Undo!.Summary);
    }

    [Fact]
    public async Task Refusals_are_told()
    {
        app.Give(T("a"), T("b"));
        app.Core.Routes["POST /api/dispatch"] = _ => new(409, "no");
        await chats.PinAsync(["a"], true);
        await chats.SnoozeAsync(["a", "b"], 5);
        await chats.SettleAsync(["a"]);
        Assert.Equal(["Failed to pin thread", "Failed to snooze threads", "Could not settle the thread"], app.Model.Toasts.Toasts.Select(t => t.Title));
        Assert.Null(chats.Undo);
        app.Core.Routes["POST /api/threads/archive"] = _ => new(200, """{"done":["a"],"failures":[{"thread_id":"b","message":"It works"}]}""");
        await chats.ArchiveAsync(["a", "b"]);
        Assert.Equal(("Could not archive 1 thread", "It works"), (app.Model.Toasts.Toasts[^1].Title, app.Model.Toasts.Toasts[^1].Description));
        Assert.Equal("Archived,", chats.Undo!.Summary);
    }

    [Fact]
    public async Task Unpin_and_delete_ask_when_the_setting_says_so()
    {
        app.Give(T("a", t => t with { pinned = true }), T("b"));
        await chats.PinAsync(["a"], false);
        Assert.Empty(asked);
        app.Prefs.Set("pref.confirmUnpin", true);
        await chats.PinAsync(["a"], false);
        await chats.DeleteAsync(["a", "b"]);
        Assert.Equal(["Unpin thread \"Thread a\"?", "Delete 2 threads?"], asked.Select(q => q.Title));
        chats.Ask = _ => Task.FromResult(false);
        var before = Commands.Length;
        await chats.DeleteAsync(["a"]);
        Assert.Equal(before, Commands.Length);
        List.BotHomes = ["a"];
        await chats.DeleteAsync(["a"]);
        Assert.Equal("This conversation belongs to a bot", app.Model.Toasts.Toasts[^1].Title);
    }

    [Fact]
    public async Task A_drop_moves_pins_unpins_or_settles()
    {
        app.Give(T("p", t => t with { pinned = true }), T("a", at: 3), T("b", at: 2));
        List.Drag("b");
        Assert.Equal(["target:Pinned", "card:p", "target:Active", "card:a", "card:b"], Keys);
        await chats.DropAsync("b", "active", "a");
        Assert.Equal(["b", "a"], Commands[^1].GetProperty("thread_ids").EnumerateArray().Select(i => i.GetString()));
        await chats.DropAsync("a", "pinned", "p");
        Assert.Equal(("reorder_threads", "pinned"), (Commands[^2].GetProperty("type").GetString(), Commands[^2].GetProperty("section").GetString()));
        Assert.True(Commands[^1].GetProperty("pinned").GetBoolean());
        await chats.DropAsync("p", "active");
        Assert.False(Commands[^1].GetProperty("pinned").GetBoolean());
        await chats.DropAsync("b", "settled");
        Assert.Equal("settle_thread", Commands[^1].GetProperty("type").GetString());
        Assert.DoesNotContain(Keys, k => k.StartsWith("target:", StringComparison.Ordinal));
        var count = Commands.Length;
        await chats.DropAsync("a", "active", "a");
        Assert.Equal(count, Commands.Length);
    }

    [Fact]
    public async Task Rename_and_titles()
    {
        app.Give(T("a"));
        List.StartRename("a");
        Assert.True(((ThreadRow)List.Rows[0]).Face.Renaming);
        Assert.False(await chats.RenameAsync("a", "  "));
        Assert.Equal("a", List.Renaming);
        Assert.True(await chats.RenameAsync("a", " Thread a "));
        Assert.Empty(Commands);
        await chats.RenameAsync("a", "New");
        Assert.Equal("New", Commands[^1].GetProperty("title").GetString());
        app.Core.Routes["GET /api/threads/a"] = _ => new(200, """{"items":[{"kind":{"type":"user_message","text":"thread a"}}]}""");
        await chats.RegenerateTitlesAsync(["a", "gone"]);
        Assert.Equal(["Title kept", "Failed to regenerate 1 of 2 thread titles"], app.Model.Toasts.Toasts.Select(t => t.Title));
        Assert.False(List.IsRegenerating("a"));
    }

    [Fact]
    public async Task Search_finds_messages_too_and_remembers()
    {
        app.Give(T("a"), T("b"));
        app.Core.Routes["GET /api/search?q=cart"] = _ => new(200, """[{"thread_id":"b","thread_title":"Thread b","ordinal":1,"snippet":"the cart is empty","score_millis":1,"source":"user"},{"thread_id":"zz","thread_title":"Hidden","ordinal":1,"snippet":"cart","score_millis":1}]""");
        List.Search = "cart";
        await Task.Yield();
        Assert.Equal(["section:In messages"], Keys.Take(1));
        var hit = Assert.IsType<MessageHitRow>(List.Rows[1]);
        Assert.Equal(2, List.Rows.Count);
        Assert.Equal("You:", hit.Excerpt.prefix);
        hit.OpenCommand.Execute(null);
        Assert.Equal("b", app.Model.Shell.ThreadId);
        Assert.Equal(["cart"], List.RecentSearches);
        List.ClearSearchHistory();
        Assert.Empty(List.RecentSearches);
    }

    [Fact]
    public void A_scope_filters_and_says_when_it_is_empty()
    {
        app.Give(T("a"), T("n", project: ProjectInfo.NoProjectId));
        List.SetScope("none");
        Assert.Equal(["card:n"], Keys);
        List.SetScope("p2");
        Assert.Equal(["message:No threads in api yet", "button:Show all projects"], Keys);
        ((ButtonRow)List.Rows[1]).Run();
        Assert.Equal(2, List.Rows.Count);
    }

    [Fact]
    public async Task The_settled_shelf_opens_and_pages()
    {
        app.Core.Routes["GET /api/shell/archived"] = _ => new(200, "[]");
        app.Core.Give(new ShellInfo("Desk", [new("p1", "web", @"C:\web")], [T("a")], 30));
        var shelf = (ShelfRow)List.Shelves[0];
        Assert.Equal("30", shelf.Count);
        shelf.ToggleCommand.Execute(null);
        List.Settled = [.. Enumerable.Range(0, 30).Select(i => new ThreadView("s" + i, "p1", "Old " + i, "idle", 1) with { settledAtMs = 1 })];
        List.Refresh();
        Assert.Equal(1 + 25 + 1 + 1, List.Shelves.Count);
        var more = List.Shelves.OfType<MoreRow>().Single();
        Assert.Equal("Show 5 more", more.Text);
        app.Core.Routes["GET /api/shell/archived"] = _ => new(500, "");
        more.ToggleCommand.Execute(null);
        await Task.Yield();
        Assert.Equal("Could not load older threads. Retry", more.Text);
        Assert.Equal("button:Archive settled", Shelves[^1]);
    }

    [Fact]
    public void Folders_move_with_the_manual_order_only()
    {
        app.Prefs.Set(SidebarViewModel.FoldersKey, true);
        app.Give(T("a"), T("b", project: "p2"));
        app.Prefs.Set("pref.projectOrder", "created_at");
        Assert.Equal(["p1", "p2"], List.Projects.Select(p => p.Id));
        app.Prefs.Set("pref.projectOrder", "manual");
        Assert.True(List.CanOrderProjects);
        List.MoveProject("p2", "p1");
        Assert.Equal(["p2", "p1"], List.Rows.OfType<FolderRow>().Select(f => f.Id));
    }

    [Fact]
    public void A_card_takes_the_lines_of_its_layout()
    {
        app.Give(T("a", t => t with { branch = "main" }));
        var row = (ThreadRow)List.Rows[0];
        Assert.Equal(["top title:truncate spacer time", "middle projectIcon projectName spacer"], row.Face.Lines.Split('\n'));
        var layout = Rust.MoveSidebarRowItem(Rust.SidebarRowLayout(""), "branch", "bottom", null);
        app.Prefs.Set(SidebarViewModel.LayoutKey, Rust.SidebarRowLayoutJson(layout));
        Assert.Equal("bottom branch:wide", row.Face.Lines.Split('\n')[^1]);
    }

    [Fact]
    public void Snooze_choices_have_an_hour_and_an_instant()
    {
        app.Prefs.Set("pref.timeFormat", "24h");
        var now = new DateTimeOffset(2027, 3, 3, 10, 0, 0, TimeZoneInfo.Local.GetUtcOffset(new DateTime(2027, 3, 3, 10, 0, 0))).ToUnixTimeMilliseconds();
        var all = WallClock.Snoozes(app.Prefs, now);
        Assert.Equal([("In 1 hour", "11:00"), ("In 3 hours", "13:00"), ("This evening", "18:00"), ("Tomorrow", "09:00"), ("Next week", "Mon 09:00")], all.Select(a => (a.Label, a.Detail)));
        Assert.Equal(now + 3_600_000, all[0].UntilMs);
        Assert.Equal("18:00", WallClock.Wake(app.Prefs, all[2].UntilMs, now));
        Assert.Equal("Tomorrow 09:00", WallClock.Wake(app.Prefs, all[3].UntilMs, now));
        Assert.Equal("Indefinitely", WallClock.Wake(app.Prefs, Rust.SnoozeIndefinitelyMs(), now));
    }

    [Fact]
    public async Task Add_project_goes_step_by_step()
    {
        using var temp = new TempFolder();
        app.Prefs.Set(AddProjectViewModel.BaseKey, temp.Path);
        var add = new AddProjectViewModel(app.Model);
        Assert.Equal(["Choose folder", "Clone from GitHub"], add.Sources.Select(s => s.Title));
        Advanced();
        add = new AddProjectViewModel(app.Model);
        var closed = 0;
        add.Closed += () => closed++;
        add.Input = "git";
        Assert.Equal(3, add.Sources.Count);
        add.Input = "";
        add.Move(-1);
        Assert.Equal(3, add.Highlighted);
        add.Open(ProjectSource.GitUrl);
        Assert.Equal("", add.Chip);
        add.Input = "https://github.com/owner/shop.git";
        Assert.Equal("Continue", add.Chip);
        await add.AdvanceAsync();
        Assert.True(add.ChoosingPlace);
        Assert.Equal(Path.Combine(temp.Path, "github.com", "owner"), add.Place);
        Assert.Equal(("shop", "Create & Clone"), (Path.GetFileName(add.Input), add.Chip));
        add.Back();
        Assert.Equal("https://github.com/owner/shop.git", add.Input);
        await add.AdvanceAsync();
        app.Core.Routes["POST /api/sources/clone"] = _ => new(500, "");
        await add.AdvanceAsync();
        Assert.Equal(1, closed);
        var toast = app.Model.Toasts.Toasts.Single();
        Assert.Equal(("Failed to clone shop", "Retry", "Remove project"), (toast.Title, toast.Action!.Title, toast.Secondary!.Title));
    }

    [Fact]
    public async Task A_folder_is_made_added_and_opened()
    {
        using var temp = new TempFolder();
        app.Give();
        string? used = null;
        var pick = new AddProjectViewModel(app.Model, new(ProjectSource.LocalFolder, f => used = f)) { Input = temp.File("none") };
        Assert.Equal("Use folder", pick.Chip);
        await pick.AdvanceAsync();
        Assert.Equal("Folder not found.", pick.Error);
        pick.Input = temp.Path;
        await pick.AdvanceAsync();
        Assert.Equal(temp.Path, used);

        app.Core.Routes["POST /api/sources/local"] = _ => new(200, """{"project_id":"p2","root_path":"x"}""");
        var add = new AddProjectViewModel(app.Model, new(ProjectSource.LocalFolder)) { Input = temp.File("new") };
        Assert.Equal("Create & Add", add.Chip);
        await add.AdvanceAsync();
        Assert.True(Directory.Exists(temp.File("new")));
        Assert.Equal("p2", app.Model.Shell.DraftProject?.Id);
        Assert.Equal("~\\x", AddProjectViewModel.Abbreviate(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "x")));
    }

    [Fact]
    public async Task The_health_line_says_the_most_urgent_thing()
    {
        app.Core.Routes["GET /api/providers"] = _ => new(200, """[{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":false,"models":[]}]""");
        var book = new ProviderBook(app.Core, a => a());
        var low = false;
        string? disk = null;
        var health = new SidebarHealth(app.Model, book, () => disk, () => low);
        await book.LoadAsync();
        // No daemon yet: that comes first.
        Assert.Equal(HealthIssue.Connection, health.Issue);
        Assert.Equal("Claude Code needs setup", health.ProvidersTitle);
        low = true;
        health.Look();
        Assert.True(health.Pressure && List.LowMemory);
        await health.CheckAsync();
        Assert.True(health.CheckFailed);
        disk = "9.9.9";
        await health.CheckAsync();
        Assert.Equal((false, "9.9.9"), (health.CheckFailed, health.DiskVersion));
        health.StartCountdown();
        Assert.Equal(SidebarHealth.CountdownFrom, health.Countdown);
        Assert.True(health.Cancel());
        Assert.False(health.Cancel());
    }
}
