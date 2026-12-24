using System.Text.Json;
using Fondation.App.Composer;
using Fondation.App.Core;
using Fondation.App.Shell;
using Fondation.App.Surfaces;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>The right panel on a fake daemon: which surfaces are offered, the terminals, the files, the side chat, the card.</summary>
public sealed class SurfacesTests : IDisposable
{
    private const string Status = """{"is_repo":true,"branch":"feature","dirty_files":2,"ahead":0,"behind":0}""";
    private readonly TestApp app = new();
    private readonly TempFolder temp = new();
    private readonly ProjectFacts facts;

    public SurfacesTests()
    {
        app.Core.Routes["GET /api/providers"] = _ => new(200, "[]");
        app.Core.Routes["GET /api/projects/p1/files?path="] = _ => new(200, """[{"name":"src","path":"src","is_dir":true,"size_bytes":0},{"name":"README.md","path":"README.md","is_dir":false,"size_bytes":12}]""");
        Give(new ThreadView("a", "p1", "Thread a", "idle", 1000) with { lastSeq = 4 });
        app.Core.Go(CoreConnection.Online);
        app.Model.Shell.Open("a");
        facts = new ProjectFacts(app.Model, new Git.RepoModel(app.Model));
        app.Core.Requests.Clear();
    }

    public void Dispose()
    {
        app.Dispose();
        temp.Dispose();
    }

    private void Give(params ThreadView[] threads) => app.Give([.. threads.Select(t => new ThreadInfo(t.id, t.projectId, t.title, t.status, t.updatedAtMs) { Full = t })]);

    private static async Task Until(Func<bool> done)
    {
        for (var i = 0; i < 400 && !done(); i++) await Task.Delay(5);
        Assert.True(done());
    }

    private int Asked(string start) => app.Core.Requests.Count(r => r.StartsWith(start, StringComparison.Ordinal));

    // The tabs

    [Fact]
    public void Several_tabs_close_and_each_can_come_back()
    {
        var p = new Shell.PanelTabs().OpenTab("diff").OpenTab("files").OpenTab("terminal").OpenTab("browser");
        Assert.Equal(["diff", "files"], p.CloseToRight("files").Tabs);
        Assert.Equal(["browser", "terminal"], p.CloseToRight("files").Closed.Reverse());
        var one = p.CloseOthers("files");
        Assert.Equal(["files"], one.Tabs);
        Assert.True(one is { Active: "files", Open: true });
        Assert.False(p.CloseAll().Open);
        Assert.Equal(4, p.CloseAll().Closed.Count);
        Assert.Equal("browser", p.CloseAll().Reopen().Active);
    }

    [Fact]
    public async Task A_surface_says_why_it_cannot_open()
    {
        var offer = new SurfaceOffer(app.Model, facts);
        Assert.Null(offer.Reason("diff"));
        app.Core.Routes["GET /api/projects/p1/git/status?thread_id=a"] = _ => new(200, """{"is_repo":false}""");
        await facts.RefreshGitAsync();
        Assert.Equal("Available for Git repositories.", offer.Reason("diff"));
        Assert.Null(offer.Reason("terminal"));
        Assert.Null(offer.Reason("sidechat"));
        Assert.Equal("No pull request on this branch yet.", offer.Reason("pr"));
        Assert.Equal("No linked items available.", offer.Reason("linked"));
        app.Model.Shell.StartDraft("p1");
        Assert.Equal("Available after the first message.", offer.Reason("sidechat"));
        Assert.Equal("Available from a thread.", offer.Reason("agents"));
        Assert.Null(offer.Reason("browser"));
    }

    [Fact]
    public void The_order_is_that_of_the_Mac_and_the_simple_interface_has_less()
    {
        var offer = new SurfaceOffer(app.Model, facts);
        var all = new[] { ("agents", true), ("sidechat", true), ("mdevice", true), ("terminal", false), ("ext", false), ("files", false), ("diff", false), ("browser", false), ("pr", true), ("linked", true) };
        app.Model.Prefs.Set("fondation.ui.mode", "advanced");
        Assert.Equal(["diff", "files", "terminal", "browser", "pr", "linked", "mdevice", "sidechat", "agents", "ext"], offer.Offered(all));
        app.Model.Prefs.Set("fondation.ui.mode", "simple");
        Assert.Equal(["diff", "files", "terminal", "browser", "mdevice", "ext"], offer.Offered(all));
    }

    [Fact]
    public void A_long_page_title_is_cut() => Assert.Equal(("Documentation of …", "Short"), (SurfaceOffer.Short("Documentation of the shop"), SurfaceOffer.Short("Short")));

    [Fact]
    public async Task Another_branch_is_told_restored_or_dismissed()
    {
        Give(new ThreadView("a", "p1", "Thread a", "idle", 1000) with { branch = "main" });
        app.Core.Routes["GET /api/projects/p1/git/status?thread_id=a"] = _ => new(200, Status);
        app.Core.Routes["GET /api/projects/p1/git/refs?thread_id=a"] = _ => new(200, """[{"name":"main","is_remote":false,"is_current":false},{"name":"feature","is_remote":false,"is_current":true}]""");
        await facts.RefreshGitAsync();
        Assert.Equal(("main", "feature"), (facts.BranchChanged!.from, facts.BranchChanged.to));
        var change = facts.BranchChanged;
        await facts.RestoreAsync(change);
        Assert.Contains(app.Core.Requests, r => r.StartsWith("POST", StringComparison.Ordinal) && r.Contains("git") && r.Contains("main"));
        facts.DismissBranch(change);
        Assert.Null(facts.BranchChanged);
    }

    // The terminals

    [Fact]
    public async Task Terminals_open_close_and_take_what_is_typed_in_order()
    {
        app.Core.Routes["POST /api/terminals"] = _ => new(200, """{"terminal_id":"term_p1","cols":92,"rows":26,"cursor_row":0,"cursor_col":2,"lines":["$ "]}""");
        var model = new TerminalsModel(app.Model) { ResizeDelay = TimeSpan.Zero, RunDelay = TimeSpan.Zero };
        model.Show();
        var first = model.Active!;
        await first.Opened;
        Assert.Equal("term_p1", first.Id);
        Assert.Equal("$ ", first.Screen.Lines()![0]);
        first.Write("ls");
        first.Write("\r");
        await Until(() => string.Concat(app.Core.Requests.Where(r => r.Contains("term_p1/write")).Select(r => JsonDocument.Parse(r[r.IndexOf('{')..]).RootElement.GetProperty("input").GetString())) == "ls\r");

        model.Apply(TerminalCommand.SplitStacked);
        Assert.Equal((2, "term_p1_2", true), (model.Group.ids.Count, model.Active!.Id, model.Group.stacked));
        app.Core.Say("terminal_grid_diff", """{"terminal_id":"term_p1","cols":92,"rows":26,"cursor_row":0,"cursor_col":5,"dirty_rows":[{"row":0,"text":"$ done"}]}""");
        Assert.Equal("$ done", first.Screen.Lines()![0].TrimEnd());
        model.Apply(TerminalCommand.Close);
        model.Apply(TerminalCommand.Close);
        Assert.Null(model.Active);
        Assert.Equal(2, Asked("DELETE /api/terminals/term_p1"));

        // "Run in terminal" makes one when there is none.
        await model.RunAsync("npm test\n");
        await Until(() => app.Core.Requests.Any(r => r.Contains("/write") && r.Contains("npm test")));
        Assert.Equal("terminal", app.Model.Shell.Panel.Shown);
    }

    // The files

    [Fact]
    public async Task Files_open_are_searched_and_saved()
    {
        app.Core.Routes["GET /api/projects/p1/file?path=README.md"] = r => new(200, """{"path":"README.md","content":"# Shop\nsecond line","size_bytes":18,"is_binary":false}""");
        app.Core.Routes["GET /api/projects/p1/files/search?q=cart&limit=200"] = _ => new(200, """[{"name":"cart.ts","path":"src/cart.ts","is_dir":false,"size_bytes":3}]""");
        app.Core.Routes["GET /api/projects/p1/search?q=cart"] = _ => new(200, """[{"path":"src/cart.ts","line_number":7,"line_text":"cart()"}]""");
        var model = new FilesModel(app.Model) { SearchDelay = TimeSpan.Zero };
        await Until(() => !model.Tree.loading);
        Assert.Equal(["src", "README.md"], model.Tree.rows.Select(r => r.name));
        await model.SetQueryAsync("cart");
        Assert.Equal(("cart.ts", "src"), (Assert.Single(model.Hits).Name, model.Hits[0].Folder));
        await model.SearchContentsAsync();
        Assert.Equal(new ContentHit("src/cart.ts", 7, "cart()"), Assert.Single(model.Contents!));

        await model.OpenAsync("README.md");
        Assert.True(model.State!.pane is FilePane.Markdown && model.State.canEdit);
        model.Edit(true);
        Assert.True(model.State!.pane is FilePane.Editor);
        app.Core.Routes["PUT /api/projects/p1/file"] = _ => new(500, "disk full");
        await model.SaveAsync("# Other");
        Assert.True(model.Editing);
        Assert.Single(app.Model.Toasts.Toasts);
        app.Core.Routes["PUT /api/projects/p1/file"] = _ => new(200, "{}");
        await model.SaveAsync("# Other");
        Assert.False(model.Editing);

        await model.OpenAsync("gone.txt");
        Assert.Equal("Could not read file", model.Toast);
        Assert.Equal("README.md", model.File!.Path);
    }

    // The side chat

    [Fact]
    public async Task The_first_message_makes_the_side_chat_and_the_next_goes_to_it()
    {
        var model = new SideChatModel(app.Model);
        await model.RestoreAsync();
        Assert.False(model.HasThread || model.CanSend);
        model.SetText("  why this library?  ");
        await model.SendAsync();
        var made = Assert.Single(app.Core.Made);
        Assert.Equal((true, "a", "p1", "why this library?"), (made.isSideChat, made.parentThreadId, made.projectId, made.title));
        Assert.Equal(("thr_new1", "why this library?"), (app.Core.Turns[^1].threadId, app.Core.Turns[^1].text));
        model.SetText("and then?");
        await model.SendAsync();
        Assert.Single(app.Core.Made);
        Assert.Equal("thr_new1", app.Core.Turns[^1].threadId);

        // What comes in the side chat shows by itself.
        app.Core.Give("thr_new1", new Core.TimelineEntry("m1", 1, TimelineRole.User, "why this library?", false));
        await Until(() => model.HasMessages);

        app.Core.TurnFailure = "The model is gone";
        model.SetText("again");
        await model.SendAsync();
        Assert.Equal("again", model.Text);
        Assert.Single(app.Model.Toasts.Toasts);
    }

    [Fact]
    public async Task The_latest_side_chat_comes_back_with_its_thread()
    {
        var side = new ThreadView("s1", "p1", "Side", "idle", 10) with { isSideChat = true, parentThreadId = "a", lastSeq = 2 };
        Give(new ThreadView("a", "p1", "Thread a", "idle", 1000), new ThreadView("b", "p1", "Thread b", "idle", 900), side, side with { id = "s2", lastSeq = 9 });
        var model = new SideChatModel(app.Model);
        await Until(() => model.Page.ThreadId == "s2");
        app.Model.Shell.Open("b");
        await Until(() => model.Page.ThreadId is null);
        await model.DeleteAsync();
        Assert.Equal(0, Asked("POST /api/dispatch"));
    }

    // The card

    [Fact]
    public void The_card_follows_the_panel()
    {
        var model = new DetailsModel(app.Model, facts, null);
        app.Model.Shell.Panel = app.Model.Shell.Panel.Show(false);
        Assert.True(model.Permanent && app.Model.Conversation.DetailsShown);
        model.Toggle();
        Assert.False(model.Shown || app.Model.Conversation.DetailsShown);
        model.Toggle();
        model.OpenSurface("diff");
        Assert.True(model.Peeking && !model.Permanent);
        model.Close();
        Assert.False(model.Shown);
        app.Model.Shell.Panel = app.Model.Shell.Panel.Show(false);
        Assert.True(model.Permanent);
    }

    [Fact]
    public async Task The_card_knows_the_pull_request_the_automations_and_the_family()
    {
        app.Core.Routes["GET /api/projects/p1/git/status?thread_id=a"] = _ => new(200, Status);
        app.Core.Routes["GET /api/projects/p1/prs"] = _ => new(200, """[{"number":7,"title":"Cart","head_ref":"feature","url":"https://example.com/pull/7","is_draft":false,"review_decision":"CHANGES_REQUESTED"}]""");
        app.Core.Routes["GET /api/projects/p1/issues"] = _ => new(200, """[{"number":3,"title":"Slow","state":"open","url":"u"}]""");
        app.Core.Routes["GET /api/schedules"] = _ => new(200, """[{"id":"s","project_id":"p1","title":"Nightly","enabled":true,"last_thread_id":null},{"id":"o","project_id":"p1","title":"Other","enabled":true,"last_thread_id":"b"}]""");
        Give(new ThreadView("a", "p1", "Thread a", "idle", 1000), new ThreadView("c", "p1", "Child", "running", 10) with { parentThreadId = "a" }, new ThreadView("s", "p1", "Side", "idle", 10) with { parentThreadId = "a", isSideChat = true });
        await facts.RefreshGitAsync();
        await facts.ReadListsAsync(true);
        await facts.ReadSchedulesAsync(true);
        var model = new DetailsModel(app.Model, facts, null);
        Assert.Equal(("feature", 7UL, "Uncommitted"), (model.Branch, model.PullRequest!.Number, model.ChangesAgainst));
        Assert.Equal("Nightly", Assert.Single(model.Automations).Title);
        Assert.Equal(("Child", "Side"), (Assert.Single(model.Agents).title, Assert.Single(model.SideChats).title));
        Assert.Empty(model.Issues);
        app.Model.Prefs.Set("fondation.linkedIssues.a", "[3]");
        Assert.Equal("Slow", Assert.Single(model.Issues).Title);
        Assert.Equal(["environment", "openIn", "scripts", "branch", "git", "automations", "relationships"], model.Sections.SelectMany(s => s).Select(b => b.id));
        model.ToggleItem("lineage");
        model.ToggleItem("sideChats");
        Assert.DoesNotContain(model.Sections.SelectMany(s => s), b => b.id == "relationships");
        model.Reset();
        model.StopWatching(7);
        Assert.Null(model.PullRequest);
        await facts.MergeAsync(7, "abc");
        Assert.Contains(app.Core.Requests, r => r.Contains("/merge") && r.Contains("abc") && r.Contains("squash"));
    }

    [Fact]
    public void Other_repositories_are_kept_for_each_thread()
    {
        var model = new DetailsModel(app.Model, facts, null);
        var folder = Path.Combine(temp.Path, "docs");
        Directory.CreateDirectory(Path.Combine(folder, ".git"));
        Assert.Equal("Detached HEAD", DetailsModel.BranchOf(folder));
        File.WriteAllText(Path.Combine(folder, ".git", "HEAD"), "ref: refs/heads/main\n");
        Assert.Equal("main", DetailsModel.BranchOf(folder));
        model.AddRepository(folder);
        model.AddRepository(folder);
        Assert.Equal(folder, Assert.Single(model.Repositories));
        app.Model.Shell.StartDraft("p1");
        Assert.Empty(model.Repositories);
        app.Model.Shell.Open("a");
        model.RemoveRepository(folder);
        Assert.Empty(model.Repositories);
    }
}
