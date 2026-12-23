using System.Collections.ObjectModel;
using Fondation.App.Core;
using Fondation.App.Daemon;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Xunit;

namespace Fondation.App.Tests;

public sealed class ShellTests : IDisposable
{
    private const long Now = 1_800_000_000_000;
    private readonly TempFolder temp = new();
    private readonly SettingsStore settings;
    private readonly Prefs prefs;

    public ShellTests()
    {
        settings = new SettingsStore(temp.File("app/settings.json"), _ => { });
        prefs = new Prefs(temp.File("core"), _ => { });
    }

    public void Dispose()
    {
        prefs.Dispose();
        temp.Dispose();
    }

    private static ThreadInfo T(string id, string? project = "p1", string status = "idle", long age = 0) =>
        new(id, project, "Thread " + id, status, Now - age);

    private static ShellInfo Shell(params ThreadInfo[] threads) =>
        new("PC", [new("p1", "web", @"C:\web"), new("p2", "api", @"C:\api"), new(ProjectInfo.NoProjectId, "No project", "")], threads, 4);

    private SidebarViewModel Sidebar(List<string>? opened = null) => new(prefs, id => opened?.Add(id), () => Now);

    [Fact]
    public void The_flat_list_has_a_card_per_thread_in_the_order_of_the_daemon()
    {
        var opened = new List<string>();
        var s = Sidebar(opened);
        Assert.IsType<MessageRow>(Assert.Single(s.Rows));
        s.Show(Shell(T("a"), T("b", ProjectInfo.NoProjectId, age: 7_200_000), T("c", "prj_bot_x")));
        var rows = s.Rows.Cast<ThreadRow>().ToList();
        Assert.Equal(["a", "b"], rows.Select(r => r.Id));
        Assert.Equal("Thread a, web", rows[0].AccessibleName);
        Assert.Equal(("No project", false, "2h"), (rows[1].ProjectName, rows[1].HasProject, rows[1].StatusText));
        Assert.Equal("4", s.SettledCount);
        rows[1].OpenCommand.Execute(null);
        Assert.Equal(["b"], opened);
    }

    [Fact]
    public void Folders_hold_the_threads_of_each_project()
    {
        prefs.Set(SidebarViewModel.FoldersKey, true);
        prefs.Set("pref.projectOrder", "updated_at");
        var s = Sidebar();
        s.Show(Shell(T("1"), T("2"), T("3"), T("4", age: 60_000), T("n", null), T("z", "p2", age: -5)));
        string[] Keys() => [.. s.Rows.Select(r => r.Key)];
        Assert.Equal(
            ["folder:__chats__", "slim:n", "section:Projects", "folder:p2", "slim:z", "folder:p1", "slim:1", "slim:2", "slim:3", "more:p1"], Keys());
        var more = s.Rows.OfType<MoreRow>().Single();
        Assert.Equal("Show 1 more", more.Text);
        more.ToggleCommand.Execute(null);
        Assert.Contains("slim:4", Keys());
        Assert.Equal("Show less", more.Text);
        s.Rows.OfType<FolderRow>().Single(f => f.Id == "p1").ToggleCommand.Execute(null);
        Assert.Equal("folder:p1", Keys()[^1]);
        // Kept for the next start.
        Assert.Equal("p1", prefs.Text(SidebarViewModel.CollapsedKey));
    }

    [Fact]
    public void A_new_shell_changes_the_rows_in_place()
    {
        var s = Sidebar();
        s.Show(Shell(T("a"), T("b"), T("c")));
        var b = (ThreadRow)s.Rows[1];
        s.Select("b");
        s.Show(Shell(T("b", status: "failed", age: -5), T("a"), T("d")));
        Assert.Same(b, s.Rows[0]);
        Assert.Equal((true, ThreadStatus.Failed, "Failed"), (b.IsSelected, b.Status, b.StatusText));
        Assert.Equal(["b", "a", "d"], s.Rows.Cast<ThreadRow>().Select(r => r.Id));
    }

    [Fact]
    public void Search_looks_in_titles_and_project_names()
    {
        var s = Sidebar();
        s.Show(Shell(T("a"), T("b", "p2")));
        s.Search = " API";
        Assert.Equal("b", s.FirstThreadId);
        s.Search = "thread A";
        Assert.Equal("a", s.FirstThreadId);
        s.Search = "nothing";
        Assert.Equal("No matching threads", ((MessageRow)Assert.Single(s.Rows)).Text);
    }

    [Theory]
    [InlineData("awaiting_input", 0, ThreadStatus.NeedsYou)]
    [InlineData("compacting", 0, ThreadStatus.Working)]
    [InlineData("failed", 0, ThreadStatus.Failed)]
    [InlineData("completed", 119_000, ThreadStatus.Done)]
    [InlineData("completed", 121_000, ThreadStatus.Age)]
    [InlineData("cancelled", 0, ThreadStatus.Age)]
    public void Status_words_follow_the_run_state(string state, long age, ThreadStatus expected) =>
        Assert.Equal(expected, ThreadStatuses.Of(state, Now - age, Now));

    [Fact]
    public void Sync_keeps_order_with_few_changes()
    {
        string a = "a", b = "b", c = "c", d = "d";
        var list = new ObservableCollection<string> { a, b, c };
        var changes = 0;
        list.CollectionChanged += (_, _) => changes++;
        Rows.Sync(list, [c, a, d]);
        Assert.Equal([c, a, d], list);
        Assert.Equal(3, changes);
    }

    [Fact]
    public async Task The_shell_opens_threads_and_goes_back()
    {
        var core = new FakeCore();
        var host = new FakeHost();
        using var session = new AppSession(core, new DaemonSupervisor(host, () => null, _ => { }, _ => { }), _ => { });
        var shell = new ShellViewModel(core, session, settings, prefs, a => a(), _ => { });
        core.Give(Shell(T("a"), T("b", null)));
        core.Timelines["a"] = [new("i2", 2, TimelineRole.Assistant, "yes", false), new("i1", 1, TimelineRole.User, "ok?", false)];
        Assert.Equal("New chat", shell.Title);
        shell.Open("a");
        await Task.Yield();
        Assert.Equal(("Thread a", "web"), (shell.Title, shell.ProjectName));
        Assert.Equal(["ok?", "yes"], shell.Thread.Items.Select(i => i.Text));
        core.Give("a", new TimelineEntry("i1", 1, TimelineRole.User, "ok?", false), new TimelineEntry("i2", 2, TimelineRole.Assistant, "yes, done", false));
        Assert.Equal("yes, done", shell.Thread.Items[1].Text);
        shell.Open("b");
        Assert.False(shell.HasProject);
        Assert.Equal("No messages yet", shell.Thread.Message);
        shell.GoBackCommand.Execute(null);
        Assert.Equal("a", shell.Thread.ThreadId);
        shell.GoForwardCommand.Execute(null);
        Assert.Equal("b", shell.Thread.ThreadId);
        // Settled elsewhere while open: the page keeps its title.
        core.Give(Shell(T("a")));
        Assert.Equal("Thread b", shell.Title);
        core.Fails = true;
        shell.Open("a");
        shell.Open("gone");
        Assert.Equal("This thread could not be loaded.", shell.Thread.Message);
        Assert.Equal("New chat", shell.Title);
    }
}
