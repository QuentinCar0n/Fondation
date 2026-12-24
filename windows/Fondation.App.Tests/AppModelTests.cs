using System.Text.Json.Nodes;
using Fondation.App.Commands;
using Fondation.App.Core;
using Fondation.App.Daemon;
using Fondation.App.Palette;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Xunit;

namespace Fondation.App.Tests;

internal sealed class FakePlatform : IPlatform
{
    public List<string> Copied { get; } = [];
    public List<string> Links { get; } = [];
    public bool CopyFails { get; set; }
    public int Quits { get; private set; }

    public bool Copy(string text) { if (!CopyFails) Copied.Add(text); return !CopyFails; }
    public void OpenLink(string url) => Links.Add(url);
    public bool OpenFile(string path) { Links.Add(path); return true; }
    public void Quit() => Quits++;
    public void MoveFocus(bool forward) => Links.Add(forward ? "next" : "previous");
}

/// <summary>The app without its views, on a fake daemon.</summary>
internal sealed class TestApp : IDisposable
{
    private readonly TempFolder temp = new();
    private readonly AppSession session;

    public TestApp(bool online = false)
    {
        Core.Routes["GET /api/settings"] = _ => new(200, """{"theme":"system","follow_up_mode":"ask"}""");
        Core.Routes["PUT /api/settings"] = body =>
        {
            var all = JsonNode.Parse(Core.Routes["GET /api/settings"](null).Body)!.AsObject();
            foreach (var (k, v) in JsonNode.Parse(body!)!.AsObject()) all[k] = v?.DeepClone();
            var text = all.ToJsonString();
            Core.Routes["GET /api/settings"] = _ => new(200, text);
            return new(200, text);
        };
        Core.Routes["POST /api/dispatch"] = _ => new(200, "{}");
        session = new AppSession(Core, new DaemonSupervisor(new FakeHost(), () => null, _ => { }, _ => { }), _ => { });
        Prefs = new Prefs(temp.File("core"), _ => { });
        Model = new AppModel(Core, session, new SettingsStore(temp.File("settings.json"), _ => { }), Prefs, temp.File("keys/keybindings.json"), Platform,
            a => a(), m => Log.Add(m));
        if (online) Core.Go(CoreConnection.Online);
    }

    public FakeCore Core { get; } = new();
    public FakePlatform Platform { get; } = new();
    public Prefs Prefs { get; }
    public AppModel Model { get; }
    public List<string> Log { get; } = [];

    public void Give(params ThreadInfo[] threads) => Core.Give(new ShellInfo("Desk",
        [new("p1", "web-shop", @"C:\web"), new("p2", "api", @"C:\api"), new(ProjectInfo.NoProjectId, "No project", "")], threads, 0));

    public static ThreadInfo T(string id, string project = "p1", string status = "idle", long at = 0) => new(id, project, "Thread " + id, status, at);

    public void Dispose()
    {
        session.Dispose();
        Prefs.Dispose();
        temp.Dispose();
    }
}

public sealed class CommandTests
{
    [Fact]
    public void The_last_handler_that_takes_a_command_does_it()
    {
        var c = new CommandCenter(_ => { });
        var did = "";
        Assert.False(c.Run("x"));
        c.Handle("x", () => { did += "a"; return true; });
        var second = c.Handle("x", () => { did += "b"; return false; });
        Assert.True(c.Run("x"));
        Assert.Equal("ba", did);
        second.Dispose();
        c.Handle("x", () => { did += "c"; }, () => false);
        Assert.True(c.Run("x") && c.CanRun("x"));
        Assert.Equal("baa", did);
        c.HandleAll("go.", rest => { did = rest; return rest != "no"; });
        Assert.True(c.Run("go.there"));
        Assert.False(c.Run("go.no"));
        c.Handle("breaks", () => throw new InvalidOperationException());
        Assert.True(c.Run("breaks"));
    }

    [Theory]
    [InlineData('K', 0x25, true, false, false, "ctrl+k")]
    [InlineData('K', 0x25, true, false, true, "ctrl+shift+k")]
    [InlineData(0xDD, 0x1A, true, false, false, "ctrl+[")] // AZERTY: this key types ^
    [InlineData('1', 0x02, true, false, false, "ctrl+1")]
    [InlineData(0xBC, 0x32, true, false, false, "ctrl+,")] // AZERTY: the comma is where M is on QWERTY
    [InlineData(0x75, 0x40, false, false, true, "shift+f6")]
    [InlineData(0x26, 0x48, false, true, false, "alt+up")]
    [InlineData(0x1B, 0x01, true, false, false, null)]
    [InlineData(0x11, 0x1D, true, false, false, null)]
    public void Keys_are_read_by_their_place(int key, int scan, bool ctrl, bool alt, bool shift, string? expected) =>
        Assert.Equal(expected, PressedKey.Of(key, scan, ctrl, alt, shift));

    [Fact]
    public void AltGr_types_text() => Assert.Null(PressedKey.Of('E', 0x12, true, true, false, altGr: true));

    [Fact]
    public void Commands_of_the_window_change_what_it_shows()
    {
        using var t = new TestApp();
        var (c, shell) = (t.Model.Commands, t.Model.Shell);
        t.Give(TestApp.T("a"), TestApp.T("b", "p2"), TestApp.T("c", ProjectInfo.NoProjectId));
        Assert.Equal(["diff"], shell.Panel.Tabs);
        Assert.True(c.Run("diff.toggle"));
        Assert.False(shell.Panel.Open);
        Assert.False(c.Run("rightPanel.close"));
        Assert.False(c.Run("rightPanel.new"));
        c.Run("terminal.toggle");
        c.Run("rightPanel.toggleMaximized");
        Assert.Equal(("terminal", true), (shell.Panel.Shown, shell.Panel.Maximized));
        c.Run("rightPanel.toggle");
        Assert.False(shell.Panel.Maximized);

        Assert.True(c.Run("thread.next"));
        Assert.Equal("a", shell.ThreadId);
        c.Run("thread.previous");
        Assert.Equal("c", shell.ThreadId);
        Assert.True(c.Run("thread.jump.2"));
        Assert.False(c.Run("thread.jump.9"));
        Assert.Equal("b", shell.ThreadId);

        c.Run("pullRequests");
        Assert.Equal(PageIds.PullRequests, shell.Page);
        c.Run("navigation.back");
        Assert.Equal((null, "b"), (shell.Page, shell.ThreadId));
        c.Run("navigation.back");
        Assert.Equal("c", shell.ThreadId);
        c.Run("navigation.forward");
        Assert.Equal("b", shell.ThreadId);

        c.Run("chat.new");
        Assert.Equal((null, "p2"), (shell.ThreadId, shell.DraftProject?.Id));
        Assert.False(c.CanRun("thread.pin"));
        c.Run("settings.keybindings");
        Assert.Equal((OverlayIds.Settings, (object?)"keybindings"), shell.Overlays.Open[^1]);
        c.Run("workspace.focusNext");
        Assert.Contains("next", t.Platform.Links);
    }

    [Fact]
    public void Only_one_search_dialog_is_open()
    {
        using var t = new TestApp();
        var (c, over) = (t.Model.Commands, t.Model.Shell.Overlays);
        c.Run("commandPalette.toggle");
        c.Run("filePicker.toggle");
        Assert.Equal([OverlayIds.FilePicker], over.Open.Select(o => o.Id));
        c.Run("filePicker.toggle");
        Assert.Empty(over.Open);
    }

    [Fact]
    public async Task Thread_commands_go_to_the_daemon_and_a_refusal_is_told()
    {
        using var t = new TestApp();
        t.Give(TestApp.T("a") with { Full = new("a", "p1", "Thread a", "idle", 0) { pinned = true } });
        t.Model.Shell.Open("a");
        t.Model.Commands.Run("thread.pin");
        Assert.Contains(t.Core.Requests, r => r.StartsWith("POST /api/dispatch") && r.Contains("\"pinned\":false"));
        t.Core.Routes["POST /api/dispatch"] = _ => new(403, "no");
        t.Model.Commands.Run("thread.archive");
        await Task.Delay(50);
        Assert.Equal("This device isn't allowed to do that any more. Pair it again in Settings.", t.Model.Toasts.Toasts[^1].Description);
        t.Model.Commands.Run("thread.copyReference");
        Assert.Equal("[Thread a](fondation://thread/a)", Assert.Single(t.Platform.Copied));
        t.Platform.CopyFails = true;
        t.Model.Commands.Run("thread.copyReference");
        Assert.Equal("Could not copy thread reference", t.Model.Toasts.Toasts[^1].Title);
    }

    [Fact]
    public async Task The_appearance_goes_round_and_is_kept_by_the_daemon()
    {
        using var t = new TestApp(online: true);
        await Task.Delay(20);
        t.Model.Commands.Run("appearance.cycle");
        Assert.Equal("light", t.Model.Daemon.Theme);
        t.Model.Commands.Run("appearance.cycle");
        Assert.Equal("dark", t.Model.Daemon.Theme);
        Assert.Contains("PUT /api/settings {\"theme\":\"dark\"}", t.Core.Requests);
        Assert.Equal("Appearance: Dark", t.Model.Toasts.Toasts[^1].Title);
        t.Core.Routes["PUT /api/settings"] = _ => new(422, "");
        Assert.False(await t.Model.Daemon.SetAsync("theme", "light"));
        Assert.Equal("dark", t.Model.Daemon.Theme);
    }

    [Fact]
    public void Every_menu_item_is_a_command_somebody_knows()
    {
        // The core's catalog, the shell's own handlers, and the commands of areas not built yet.
        string[] ofAreas = ["addProject", "newBot", "chat.newLocal", "chat.find", "rename", "thread.undo", "modelPicker.toggle", "threadPanel.toggle", "welcome"];
        using var t = new TestApp();
        t.Give(TestApp.T("a", status: "running"));
        t.Model.Shell.Open("a");
        t.Model.Shell.Panel = t.Model.Shell.Panel.CloseTab("diff");
        foreach (var item in AppMenus.All.SelectMany(m => m.Items).SelectMany(i => i.Items ?? [i]).Where(i => !i.IsSeparator))
        {
            var id = item.Command!;
            if (ofAreas.Contains(id) || id.StartsWith("permission:") || AppMenus.HiddenWithoutHandler(id)) continue;
            Assert.True(t.Model.Commands.CanRun(id) || id is "navigation.back" or "navigation.forward", id);
        }
    }
}

public sealed partial class KeyMapTests
{
    [System.Text.RegularExpressions.GeneratedRegex("\"((?:pref|fondation)\\.[A-Za-z.]+)\"")]
    private static partial System.Text.RegularExpressions.Regex SettingKey();

    /// <summary>A key that the core does not know breaks a debug build where it is read: found here first.</summary>
    [Fact]
    public void Every_setting_the_app_names_is_in_the_registry_of_the_core()
    {
        var windows = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(Here())!, ".."));
        var missing = new[] { "Fondation.App", "Fondation.App.ViewModels" }
            .SelectMany(p => Directory.EnumerateFiles(Path.Combine(windows, p), "*.cs", SearchOption.AllDirectories)).Where(f => !f.Contains(@"\obj\") && !f.Contains(@"\bin\"))
            .SelectMany(f => SettingKey().Matches(File.ReadAllText(f)).Select(m => m.Groups[1].Value)).Distinct().Where(k => k != "fondation.json")
            .Where(k => Rust.SettingSpec(k.EndsWith('.') ? k + "x" : k) is null); // a key that ends with a point takes an id
        Assert.Empty(missing);
    }

    private static string Here([System.Runtime.CompilerServices.CallerFilePath] string file = "") => file;

    [Fact]
    public async Task A_list_is_saved_in_its_file_and_taken_back_when_edited_by_hand()
    {
        using var t = new TestApp();
        var keys = new KeybindingsViewModel(t.Model);
        Assert.Equal("Ctrl+B", t.Model.Keys.Hint("sidebar.toggle"));
        keys.Record("default.sidebar.toggle");
        Assert.False(keys.Pressed(null));
        Assert.True(keys.Pressed("ctrl+shift+y"));
        Assert.Equal("Ctrl+Shift+Y", t.Model.Keys.Hint("sidebar.toggle"));
        Assert.Equal("sidebar.toggle", t.Model.Keys.CommandOf("ctrl+shift+y", []));
        Assert.Contains("ctrl+shift+y", File.ReadAllText(t.Model.Keys.File));
        Assert.Contains(t.Core.Requests, r => r.StartsWith("PUT /api/kv/keybindings.windows"));

        File.WriteAllText(t.Model.Keys.File, File.ReadAllText(t.Model.Keys.File).Replace("ctrl+shift+y", "ctrl+shift+u"));
        File.SetLastWriteTimeUtc(t.Model.Keys.File, DateTime.UtcNow.AddMinutes(1));
        await t.Model.Keys.SyncAsync(t.Core);
        Assert.Equal("Ctrl+Shift+U", t.Model.Keys.Hint("sidebar.toggle"));
        keys.Remove("default.sidebar.toggle");
        Assert.Equal("Ctrl+B", t.Model.Keys.Hint("sidebar.toggle"));
    }

    [Fact]
    public async Task A_new_device_takes_the_list_of_a_mac()
    {
        using var t = new TestApp();
        t.Core.Routes["GET /api/kv/keybindings"] = _ => new(200, """[{"id":"default.chat.new","command":"chat.new","shortcut":"cmd+y","when":"!terminalFocus"}]""");
        await t.Model.Keys.SyncAsync(t.Core);
        Assert.Equal("Ctrl+Y", t.Model.Keys.Hint("chat.new"));
        Assert.Equal("Alt+B", t.Model.Keys.Hint("rightPanel.toggle"));
    }

    [Fact]
    public void A_list_that_cannot_be_read_gives_the_defaults()
    {
        using var t = new TestApp();
        t.Prefs.Set("pref.keybindings", "[{");
        Assert.True(t.Model.Keys.Invalid);
        Assert.Equal("Ctrl+K", t.Model.Keys.Hint("commandPalette.toggle"));
    }

    [Fact]
    public void Rows_are_added_recorded_and_cancelled()
    {
        using var t = new TestApp();
        var keys = new KeybindingsViewModel(t.Model);
        keys.Add("composer.cycleHost", "!terminalFocus");
        Assert.NotNull(keys.NewRow);
        Assert.Equal(keys.NewRow, keys.Recording);
        Assert.Contains(keys.Groups.SelectMany(g => g.rows), r => r.title == "Composer: Cycle Host");
        keys.CancelNew();
        Assert.DoesNotContain(keys.Groups.SelectMany(g => g.rows), r => r.title == "Composer: Cycle Host");
        keys.Search = "nothing like it";
        Assert.Empty(keys.Groups);
        Assert.Equal("Connect an environment to change keybindings.", keys.Notice);
    }
}

public sealed class PaletteTests
{
    private static PaletteViewModel Open(TestApp t, Action? closed = null) =>
        new(t.Model.Palette.Root, t.Model.Palette.SearchAsync, closed ?? (() => { }));

    [Fact]
    public void It_starts_with_suggestions_and_lists_projects_and_chats()
    {
        using var t = new TestApp();
        t.Give(TestApp.T("a", at: 1), TestApp.T("b", at: 2));
        t.Model.Shell.Open("a");
        var p = Open(t);
        p.Start();
        Assert.Equal(["Suggested", "Create", "Go to", "View", "Projects", "Recent Chats"], p.Lines.Select(l => l.Label).OfType<string>());
        Assert.Equal("suggested:find", p.Current!.Id);
        p.Move(-1);
        Assert.Equal("thread:a", p.Current!.Id);
        // The simple interface leaves out what is advanced.
        Assert.DoesNotContain(p.Lines, l => l.Entry?.Id is "issues" or "mcp" or "triage");
        t.Prefs.Set("fondation.ui.mode", "advanced");
        p.Start();
        Assert.Contains(p.Lines, l => l.Entry?.Id == "issues");
    }

    [Fact]
    public async Task A_query_finds_commands_settings_chats_and_messages()
    {
        using var t = new TestApp();
        t.Give(TestApp.T("a"), TestApp.T("b"));
        t.Core.Routes["GET /api/search?q=theme"] = _ => new(200, """[{"thread_id":"b"}]""");
        var p = Open(t);
        p.Start();
        p.Query = "theme";
        await Task.Delay(30);
        var ids = p.Lines.Select(l => l.Entry?.Id).OfType<string>().ToList();
        Assert.Contains("theme", ids);
        Assert.Contains("settings:appearance:Theme", ids);
        Assert.Contains("thread:b", ids);
        Assert.DoesNotContain("thread:a", ids);
        Assert.Equal("web-search", ids[^1]);
        Assert.False(p.Searching);
        p.Highlight(p.Lines.First(l => l.Entry?.Id == "web-search"));
        p.RunCurrent();
        Assert.Contains("theme", Assert.Single(t.Platform.Links));
    }

    [Fact]
    public void A_submenu_opens_in_place_and_goes_back()
    {
        using var t = new TestApp();
        var closed = 0;
        var p = Open(t, () => closed++);
        p.Start();
        p.Run(p.Lines.First(l => l.Entry?.Id == "theme").Entry!);
        Assert.Equal(("Change theme", "Themes"), (p.Submenu, p.Lines[0].Label));
        Assert.Equal("Current", p.Lines[1].Entry!.Badge);
        p.Query = "ros";
        Assert.False(p.Backspace());
        p.RunCurrent();
        Assert.Equal((1, "rose"), (closed, t.Prefs.Text("pref.appearance.theme")));
        p.Query = "";
        Assert.True(p.Backspace());
        Assert.Null(p.Submenu);
        p.Escape();
        Assert.Equal(2, closed);
    }

    [Fact]
    public async Task A_path_lists_its_folders_and_adds_a_project()
    {
        using var t = new TestApp();
        using var disk = new TempFolder();
        foreach (var d in new[] { "Alpha", "beta", ".git" }) Directory.CreateDirectory(disk.File(d));
        var p = Open(t);
        p.Start();
        p.Query = disk.Path + "\\";
        await Task.Delay(100);
        Assert.Equal(["Directories"], p.Lines.Select(l => l.Label).OfType<string>());
        Assert.Equal(["Alpha", "beta"], p.Lines.Select(l => l.Entry?.Title).OfType<string>());
        p.RunCurrent();
        Assert.Contains(t.Core.Requests, r => r.Contains("create_project") && r.Contains("Alpha"));
        Assert.Equal("beta", Assert.Single(Folders.List(disk.File("BE"))).Name);
        Assert.True(Folders.IsPath("C:") && Folders.IsPath("~") && !Folders.IsPath("c++"));
    }

    [Fact]
    public async Task Files_and_lines_are_found_and_opened()
    {
        using var t = new TestApp();
        (string, int) opened = default;
        t.Core.Routes["GET /api/projects/p1/files/first?limit=100"] = _ => new(200, """{"files":["src/a.cs","b.md"],"total":3}""");
        var files = new FilePickerViewModel(t.Core, "p1", (p, l) => opened = (p, l), () => { });
        await files.RefreshAsync(TimeSpan.Zero);
        Assert.Equal("Showing the first 2 files. Search to find the rest.", files.Note);
        Assert.Equal(("a.cs", "src"), (files.Lines[0].Name, files.Lines[0].Folder));
        files.Move(1);
        files.Open();
        Assert.Equal(("b.md", 0), opened);
        await new FilePickerViewModel(t.Core, null, (_, _) => { }, () => { }).RefreshAsync(TimeSpan.Zero);

        t.Core.Routes["GET /api/shell/projects/p1/content-search?q=x&case=1&word=0&regex=0&limit=200"] =
            _ => new(200, """[{"path":"b","line_number":4,"line_text":"x1"},{"path":"a","line_number":2,"line_text":"x"},{"path":"b","line_number":9,"line_text":"x2"}]""");
        var lines = new ContentSearchViewModel(t.Core, "p1", (p, l) => opened = (p, l), () => { }) { Query = "x", MatchCase = true };
        await lines.RefreshAsync(TimeSpan.Zero);
        Assert.Equal("3 results in 2 files", lines.Note);
        Assert.Equal([true, false, true, false, false], lines.Lines.Select(l => l.IsHeader));
        lines.Move(1);
        lines.Open();
        Assert.Equal(("b", 4), opened);
        t.Core.Routes["GET /api/shell/projects/p1/content-search?q=x&case=1&word=0&regex=1&limit=200"] = _ => new(400, "");
        lines.Regex = true;
        await lines.RefreshAsync(TimeSpan.Zero);
        Assert.Equal(("Invalid search", true), (lines.Message, lines.IsError));
    }
}

public sealed class WindowStateTests
{
    [Fact]
    public void Closing_tabs_closes_the_panel_but_for_the_blank_one()
    {
        var p = new PanelTabs().Show(true).OpenTab("terminal").OpenTab("browser").Select("terminal");
        p = p.CloseTab("terminal");
        Assert.Equal("browser", p.Active);
        p = p.OpenBlank();
        Assert.Null(p.Shown);
        p = p.CloseTab("diff").CloseTab("browser");
        Assert.True(p.Open && p.ShowsLauncher);
        p = p.CloseCurrent()!;
        Assert.False(p.Open);
        Assert.Null(p.CloseCurrent());
        p = p.Reopen();
        Assert.Equal(("browser", 2), (p.Shown, p.Closed.Count));
        // From the blank tab, a surface takes its place.
        p = p.OpenBlank().OpenTab("files");
        Assert.False(p.BlankShown);
        Assert.Equal(["diff"], new PanelTabs().Show(true).Tabs);
        Assert.Equal(new PanelTabs().Show(true), new PanelTabs().OpenTab("diff"));
    }

    [Fact]
    public async Task Toasts_are_counted_not_stacked_and_go_away()
    {
        var center = new ToastCenter();
        var a = center.Show(ToastKind.Info, "Saved");
        center.Show(ToastKind.Info, "Saved");
        Assert.Equal("Saved (2)", Assert.Single(center.Toasts).Heading);
        for (var i = 0; i < 5; i++) center.Show(ToastKind.Error, "E" + i, " ");
        Assert.Equal(ToastCenter.Most, center.Toasts.Count);
        Assert.Equal("An unexpected error occurred.", center.Toasts[0].Description);
        Assert.DoesNotContain(a, center.Toasts);
        foreach (var t in center.Toasts.ToList()) center.Close(t);
        Assert.Empty(center.Toasts);
        Assert.Null(center.Show(ToastKind.Loading, "Cloning").Duration);
        await Task.CompletedTask;
    }

    [Theory]
    [InlineData(QuitGuard.Direct, 1)]
    [InlineData(QuitGuard.Hold, 0)]
    [InlineData(QuitGuard.DoublePress, 0)]
    public void One_press_quits_only_in_direct_mode(string mode, int quits)
    {
        var count = 0;
        var guard = new QuitGuard(TimeProvider.System, () => mode, () => count++);
        guard.KeyDown(false);
        Assert.Equal(quits, count);
        if (mode == QuitGuard.Direct) return;
        Assert.Equal(mode == QuitGuard.Hold ? "Hold Ctrl+Q or press twice to quit" : "Press Ctrl+Q again to quit", guard.Hint);
        guard.KeyDown(true);
        guard.KeyUp();
        Assert.Equal(0, count);
        guard.KeyDown(false);
        Assert.Equal(1, count);
    }

    [Fact]
    public async Task Holding_the_key_or_asking_twice_in_the_menu_quits()
    {
        var count = 0;
        var guard = new QuitGuard(TimeProvider.System, () => QuitGuard.Hold, () => count++);
        guard.KeyDown(false);
        await Task.Delay(1300);
        Assert.Equal(1, count);
        var menu = new QuitGuard(TimeProvider.System, () => QuitGuard.Hold, () => count++);
        menu.Request();
        Assert.Equal(1, count);
        menu.Request();
        Assert.Equal(2, count);
    }

    [Fact]
    public void Settings_are_found_by_page_group_and_setting()
    {
        using var t = new TestApp();
        var nav = new SettingsNavViewModel(t.Prefs);
        Assert.Equal(["Account", "General", "Notifications", "Agents", "Projects", "Extensions", "About"], nav.Lines.Select(l => l.Title));
        Assert.Equal(["general", "appearance", "chat", "voice"], nav.Groups.Select(g => g.Slug));
        SettingsGroup? group = null;
        string? row = null;
        nav.Target += (g, r) => (group, row) = (g, r);
        nav.Search = "microphone";
        var hit = nav.Lines.First(l => l.Row == "Microphone");
        Assert.True(hit.IsAdvancedResult);
        nav.Go(hit);
        Assert.Equal(("about", "Show advanced settings"), (nav.Current.Slug, row));
        t.Prefs.Set("fondation.ui.mode", "advanced");
        nav.Go(nav.Lines.First(l => l.Row == "Microphone"));
        Assert.Equal(("general", "voice", "Microphone"), (nav.Current.Slug, group!.Slug, row));
        nav.Search = "";
        Assert.Equal(12, nav.Lines.Count);
        Assert.True(nav.Open("chat-voice"));
        Assert.Equal("chat", group.Slug);
        Assert.False(nav.Open("nowhere"));
        nav.Search = "zzz";
        Assert.True(nav.NothingFound);
        foreach (var p in SettingsMap.Places) foreach (var s in p.Full.Concat(p.Simple)) Assert.NotNull(SettingsMap.Group(s));
    }

    [Fact]
    public async Task Banners_tell_of_the_open_thread()
    {
        using var t = new TestApp();
        var until = DateTimeOffset.UtcNow.AddMinutes(90).ToUnixTimeMilliseconds();
        t.Core.Give(new ShellInfo("Desk", [], [
            TestApp.T("a") with { Full = new("a", null, "A", "running", 0) { runId = "r", snoozedUntilMs = until } },
            TestApp.T("k") with { Full = new("k", null, "Kid", "running", 0) { parentThreadId = "a", pendingApprovals = 1 } }], 0) { Machine = new("e", "Desk", "0.9", 3, 1) });
        t.Model.Shell.Open("a");
        var banners = t.Model.Banners;
        Assert.Equal(["Desk runs a different version", "Snoozed, 1h 29m left", "Subagent waiting"], banners.Banners.Select(b => b.title));
        Assert.Equal(TimeSpan.FromSeconds(1), banners.Clock);
        banners.Dismiss(banners.Banners[0]);
        t.Model.Commands.Run("thread.stop");
        await banners.RunAsync(banners.Banners[0].actions[0]);
        Assert.Contains(t.Core.Requests, r => r.Contains("snooze_thread") && r.Contains("\"snoozed_until_ms\":null"));
        await banners.RunAsync(banners.Banners.Single(b => b.title == "Subagent waiting").actions[0]);
        Assert.Equal("k", t.Model.Shell.ThreadId);
    }

    [Fact]
    public void After_a_crash_the_thread_opens_again_once()
    {
        using var folder = new TempFolder();
        ShellViewModel Start(FakeCore core, Prefs prefs, out LaunchMemory memory)
        {
            var session = new AppSession(core, new DaemonSupervisor(new FakeHost(), () => null, _ => { }, _ => { }), _ => { });
            var app = new AppModel(core, session, new SettingsStore(folder.File("s.json"), _ => { }), prefs, folder.File("k.json"), new FakePlatform(), a => a(), _ => { });
            memory = app.Launch;
            session.Start();
            core.Go(CoreConnection.Online);
            core.Give(new ShellInfo("PC", [], [TestApp.T("a"), TestApp.T("b")], 0));
            return app.Shell;
        }
        using var prefs = new Prefs(folder.File("core"), _ => { });
        Start(new FakeCore(), prefs, out _).Open("b");
        // No clean end: the next start is there again; after a clean one it is not.
        Assert.Equal("b", Start(new FakeCore(), prefs, out var second).ThreadId);
        second.End();
        Assert.Null(Start(new FakeCore(), prefs, out _).ThreadId);
    }

    [Fact]
    public void A_screen_reader_hears_the_state_of_the_open_thread()
    {
        using var t = new TestApp();
        void Status(string s) => t.Give(TestApp.T("a", status: s));
        var said = new List<string>();
        t.Model.Reader.Said += said.Add;
        Status("idle");
        t.Model.Shell.Open("a");
        Status("running");
        Status("failed");
        Assert.Equal(["Agent started", "Failed"], said);
        Assert.Equal("Fondation", t.Model.Reader.WindowTitle);
        t.Prefs.Set(ReaderSupport.TitleKey, true);
        Assert.Equal("Failed - Thread a", t.Model.Reader.WindowTitle);
        t.Prefs.Set(ReaderSupport.SpeechKey, "off");
        Status("idle");
        Assert.Equal(2, said.Count);
    }
}
