using System.Text.Json;
using System.Text.Json.Nodes;
using Fondation.App.Conversation;
using Fondation.App.Core;
using Fondation.App.Git;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>What the pages of git and issues send and keep, on a fake daemon. The rules themselves have their tests in the core.</summary>
internal sealed class ForgeWorld : IDisposable
{
    public TestApp App { get; } = new(true);
    public ForgeModel Forge { get; }
    public RepoModel Repo { get; }
    public string Cache { get; } = Directory.CreateTempSubdirectory("fondation-forge").FullName;

    public ForgeWorld()
    {
        App.Give(TestApp.T("t1"), TestApp.T("t2", "p2"));
        Status();
        Repo = new RepoModel(App.Model);
        Forge = new ForgeModel(App.Model) { CacheFolder = Cache };
        App.Model.Shell.Open("t1");
    }

    public void Dispose()
    {
        App.Dispose();
        try { Directory.Delete(Cache, true); }
        catch (IOException) { }
    }

    public Dictionary<string, Func<string?, CoreAnswer>> Routes => App.Core.Routes;
    public void On(string route, string body, int status = 200) => Routes[route] = _ => new(status, body);

    public void Status(string branch = "feature", int dirty = 1, int ahead = 0, int behind = 0, string project = "p1", string thread = "t1")
    {
        foreach (var scope in new[] { "", $"?thread_id={thread}" })
        {
            On($"GET /api/projects/{project}/git/status{scope}", $$"""{"is_repo":true,"branch":"{{branch}}","dirty_files":{{dirty}},"ahead":{{ahead}},"behind":{{behind}},"push_hooks":null}""");
            On($"GET /api/projects/{project}/git/refs{scope}", """[{"name":"feature","is_remote":false},{"name":"origin/main","is_remote":true}]""");
        }
    }

    public static JsonObject Pull(ulong number, string title = "Fix the login", string state = "OPEN", string head = "fix-login") => new()
    {
        ["project_id"] = "p1", ["project_name"] = "web-shop", ["number"] = number, ["title"] = title, ["state"] = state, ["author"] = "ann", ["head_ref"] = head, ["base_ref"] = "main",
        ["url"] = $"https://github.com/o/web-shop/pull/{number}", ["is_draft"] = false, ["review_decision"] = null, ["additions"] = 3, ["deletions"] = 1, ["updated_at"] = "2026-03-01T00:00:00Z",
        ["labels"] = new JsonArray("bug"), ["checks"] = "passing", ["review_requests"] = new JsonArray(),
    };

    public static string List(params JsonNode[] items) => new JsonObject { ["items"] = new JsonArray(items), ["errors"] = new JsonArray(), ["projects_scanned"] = 1, ["gh_available"] = true, ["viewer"] = "me" }.ToJsonString();

    public static string Detail(ulong number, string head = "abc1234567", string state = "OPEN") => new JsonObject
    {
        ["number"] = number, ["title"] = "Fix the login", ["state"] = state, ["body"] = "Body", ["author"] = "ann", ["head_ref"] = "fix-login", ["base_ref"] = "main", ["url"] = $"https://github.com/o/web-shop/pull/{number}",
        ["is_draft"] = false, ["additions"] = 3, ["deletions"] = 1, ["changed_files"] = 1, ["created_at"] = "2026-03-01T00:00:00Z", ["updated_at"] = "2026-03-01T00:00:00Z", ["mergeable"] = "MERGEABLE", ["merge_state_status"] = "CLEAN",
        ["labels"] = new JsonArray(new JsonObject { ["name"] = "bug", ["color"] = "d73a4a" }), ["reviewers"] = new JsonArray(), ["checks"] = new JsonArray(),
        ["comments"] = new JsonArray(new JsonObject { ["author"] = "me", ["body"] = "Mine", ["created_at"] = "2026-03-01T00:00:00Z", ["url"] = "u1" }), ["files"] = new JsonArray(new JsonObject { ["path"] = "a.rs", ["additions"] = 3, ["deletions"] = 1 }),
        ["timeline"] = new JsonArray(), ["checkout_command"] = $"gh pr checkout {number}", ["head_oid"] = head, ["viewer_permission"] = "WRITE",
    }.ToJsonString();

    /// <summary>The bodies sent to a route, the last one last.</summary>
    public JsonElement[] Sent(string route) => [.. App.Core.Requests.Where(r => r.StartsWith(route + " {", StringComparison.Ordinal)).Select(r => JsonDocument.Parse(r[(route.Length + 1)..]).RootElement)];
    public int Count(string route) => App.Core.Requests.Count(r => r == route);
}

public sealed class RepoTests : IDisposable
{
    private readonly ForgeWorld w = new();
    public void Dispose() => w.Dispose();

    [Fact]
    public void The_state_follows_the_project_and_the_thread()
    {
        Assert.Equal(RepoAction.CommitPush, w.Repo.Control.primary.action);
        Assert.Equal("feature", w.Repo.Branch);
        Assert.Contains("GET /api/projects/p1/git/status?thread_id=t1", w.App.Core.Requests);
        w.Status("work", 0, project: "p2", thread: "t2");
        w.App.Model.Shell.Open("t2");
        Assert.Equal("work", w.Repo.Control.branch);
        Assert.Equal("p2", w.Repo.Project!.Id);
    }

    [Fact]
    public void A_turn_that_ends_reads_the_repository_again()
    {
        string? run = null;
        w.Repo.TurnEnded += r => run = r;
        ThreadInfo T(string status) => new("t1", "p1", "T", status, 0) { Full = new ThreadView("t1", "p1", "T", status, 0) with { runId = "r7" } };
        w.App.Give(T("running"));
        w.Status(dirty: 0, ahead: 2);
        w.App.Give(T("idle"));
        Assert.Equal("r7", run);
        Assert.Equal(RepoAction.Push, w.Repo.Control.primary.action);
    }

    [Fact]
    public async Task A_push_waits_for_its_hooks()
    {
        w.On("POST /api/projects/p1/git/push?thread_id=t1", """{"digest":"0123456789abcdefXYZ","hooks":["pre-push","post-commit"]}""", 428);
        Assert.Equal("The push waits for your approval of the repository hooks.", await w.Repo.PushAsync());
        Assert.Equal("Git hook detected: pre-push, post-commit", w.Repo.Hooks!.Title);
        Assert.Equal("BLAKE3 0123456789abcdef…", w.Repo.Hooks.Mark);
        w.On("POST /api/projects/p1/git/approve-hooks?thread_id=t1", "{}");
        w.On("POST /api/projects/p1/git/push?thread_id=t1", "{}");
        await w.Repo.ApproveHooksAsync();
        Assert.Null(w.Repo.Hooks);
        Assert.Equal("0123456789abcdefXYZ", w.Sent("POST /api/projects/p1/git/approve-hooks?thread_id=t1")[0].GetProperty("digest").GetString());
        w.On("POST /api/projects/p1/git/push?thread_id=t1", "denied", 409);
        Assert.Equal("denied", await w.Repo.PushAsync());
        Assert.Equal("Push failed", w.App.Model.Toasts.Toasts[^1].Title);
    }

    [Fact]
    public async Task Pull_and_init_leave_a_notice()
    {
        w.On("POST /api/projects/p1/git/pull?thread_id=t1", """{"status":"pulled","ref_name":"main","upstream_ref":"origin/main"}""");
        Assert.Null(await w.Repo.PullAsync());
        Assert.Equal("Updated main from origin/main", w.Repo.Notice);
        w.On("POST /api/projects/p1/git/pull?thread_id=t1", "", 500);
        Assert.Equal("Pull failed", await w.Repo.PullAsync());
        w.On("POST /api/projects/p1/git/init", "{}");
        Assert.Null(await w.Repo.InitAsync());
        Assert.Equal("Created web-shop without a first commit", w.Repo.Notice);
    }

    [Fact]
    public async Task A_commit_goes_step_by_step()
    {
        const string commit = "POST /api/projects/p1/git/commit-selected?thread_id=t1";
        w.On("GET /api/projects/p1/git/changed-files?thread_id=t1", """[{"path":"a.rs","status":" M"},{"path":"b.rs","status":"??"}]""");
        var m = new CommitModel(w.App.Model, w.Repo, RepoAction.CommitPushPr);
        await m.LoadAsync();
        Assert.Equal(("2 of 2", true, false), (m.Count, m.All, m.AsksFirst));
        m.Include("b.rs", false);
        Assert.Equal(("1 of 2", false), (m.Count, m.All));
        Assert.False(m.OnNewBranch());
        Assert.Equal("fondation/feature-changes", m.NewBranch);
        Assert.True(m.OnNewBranch());
        m.Message = "Fix the login\nMore";
        w.On(commit, "no user.name", 500);
        Assert.False(await m.CommitAsync());
        Assert.Equal("no user.name", m.Error);
        w.On(commit, "{}");
        w.On("POST /api/projects/p1/git/push?thread_id=t1", "denied", 409);
        Assert.False(await m.CommitAsync());
        Assert.Equal("Committed, but not pushed: denied", m.Error);
        w.On("POST /api/projects/p1/git/push?thread_id=t1", "{}");
        w.On("POST /api/projects/p1/prs?thread_id=t1", "exists", 409);
        Assert.False(await m.CommitAsync());
        Assert.Equal("Committed and pushed. The pull request was not created: exists", m.Error);
        w.On("POST /api/projects/p1/prs?thread_id=t1", """{"url":"https://github.com/o/r/pull/9"}""");
        Assert.True(await m.CommitAsync());
        Assert.Contains("https://github.com/o/r/pull/9", w.App.Platform.Links);
        var sent = w.Sent(commit)[^1];
        Assert.Equal(["a.rs"], sent.GetProperty("files").EnumerateArray().Select(f => f.GetString()));
        Assert.Equal("Fix the login", w.Sent("POST /api/projects/p1/prs?thread_id=t1")[^1].GetProperty("title").GetString());
        m.IncludeAll(false);
        Assert.False(m.CanCommit);
    }

    [Fact]
    public async Task A_default_branch_asks_and_a_repository_is_published()
    {
        w.Status("main");
        await w.Repo.RefreshAsync();
        var m = new CommitModel(w.App.Model, w.Repo, RepoAction.Commit);
        Assert.True(m.AsksFirst);
        m.TakeFeatureBranch();
        Assert.False(m.AsksFirst);
        var p = new PublishModel(w.Repo) { Repository = "git@h:o/r.git", IsPublic = true };
        w.On("POST /api/projects/p1/git/publish?thread_id=t1", "no remote", 500);
        await p.PublishAsync();
        Assert.Equal("no remote", p.Error);
        w.On("POST /api/projects/p1/git/publish?thread_id=t1", "{}");
        await p.PublishAsync();
        Assert.Equal("web-shop is now live on git@h:o/r.git", p.Done);
        Assert.True(w.Sent("POST /api/projects/p1/git/publish?thread_id=t1")[^1].GetProperty("public").GetBoolean());
    }

    [Fact]
    public async Task A_pull_request_is_linked_or_checked_out()
    {
        w.On("GET /api/activity/pull-requests?state=open&limit=100", ForgeWorld.List(ForgeWorld.Pull(7), ForgeWorld.Pull(8, "Other", head: "other")));
        var link = new PickPullModel(w.App.Model, w.Repo, w.Forge, false);
        await link.LoadAsync();
        Assert.Equal(2, link.Matches.Count);
        link.ToggleLink(7);
        Assert.Equal([7UL], w.Forge.LinkedPulls("t1"));
        Assert.Equal("[7]", w.App.Prefs.Text("fondation.linkedPRs.t1"));
        link.ToggleLink(7);
        Assert.Empty(w.Forge.LinkedPulls("t1"));
        link.Query = "zzz";
        Assert.Equal("No pull request matches zzz.", link.Status);
        var check = new PickPullModel(w.App.Model, w.Repo, w.Forge, true);
        await check.LoadAsync();
        Assert.False(await check.CheckOutAsync());
        Assert.Equal("Enter a pull request number or URL.", check.Error);
        check.Query = "other";
        Assert.True(check.CanCheckOut);
        w.On("GET /api/activity/projects/p1/prs/8", "not found", 404);
        Assert.False(await check.CheckOutAsync());
        Assert.Equal("Could not prepare the pull request checkout: not found", check.Error);
        w.On("GET /api/activity/projects/p1/prs/8", ForgeWorld.Detail(8));
        w.On("POST /api/activity/projects/p1/prs/8/action", "{}");
        Assert.True(await check.CheckOutAsync());
        Assert.Equal("pr_checkout", w.Sent("POST /api/activity/projects/p1/prs/8/action")[0].GetProperty("action").GetString());
    }
}

public sealed class PullTests : IDisposable
{
    private readonly ForgeWorld w = new();
    private readonly List<ForgeAsk> asked = [];
    public void Dispose() => w.Dispose();

    private const string First = "GET /api/activity/pull-requests?state=open&limit=30", Next = "GET /api/activity/pull-requests?state=open&limit=60", Act = "POST /api/activity/projects/p1/prs/7/action";

    private static JsonNode[] Many(int count) => [.. Enumerable.Range(1, count).Select(i => (JsonNode)ForgeWorld.Pull((ulong)i, $"Title {i}"))];

    private static async Task Until(Func<bool> done)
    {
        for (var i = 0; i < 200 && !done(); i++) await Task.Delay(10);
        Assert.True(done());
    }

    [Fact]
    public async Task The_list_grows_page_by_page_and_survives_a_failure()
    {
        w.On(First, ForgeWorld.List(Many(30)));
        var list = new PullList(w.App.Model, w.Forge);
        Assert.Equal(ListFace.FirstLoad, list.Face);
        await list.LoadAsync();
        Assert.Equal((ListFace.Rows, 30, (false, true)), (list.Face, list.Rows.Count, list.Foot!.Value));
        w.On(Next, "timeout", 504);
        list.More();
        await Until(() => list.MoreError == "timeout");
        Assert.True(list.Foot!.Value.Failed);
        Assert.Equal(30, list.Rows.Count);
        // Not again by itself: the foot has Retry.
        list.More();
        Assert.Equal(1, w.Count(Next));
        w.On(Next, ForgeWorld.List(Many(35)));
        await list.ReloadAsync();
        Assert.Equal((35, (false, false)), (list.Rows.Count, list.Foot!.Value));
        w.On(Next, "gone", 500);
        await list.ReloadAsync();
        Assert.Equal(("gone", 35), (list.RefreshError, list.Rows.Count));
        // The copy on the disk draws a new page at once.
        await Until(() => Directory.GetFiles(w.Cache).Length > 0);
        w.On(First, "off", 500);
        var again = new PullList(w.App.Model, new ForgeModel(w.App.Model) { CacheFolder = w.Cache });
        await again.LoadAsync();
        Assert.Equal((30, "off"), (again.Rows.Count, again.RefreshError));
    }

    [Fact]
    public async Task What_stands_in_the_place_of_the_rows()
    {
        w.On(First, "no route", 500);
        var list = new PullList(w.App.Model, w.Forge);
        await list.LoadAsync();
        Assert.Equal((ListFace.Failed, "no route"), (list.Face, list.Error));
        w.On(First, ForgeWorld.List(ForgeWorld.Pull(7)));
        await list.ReloadAsync();
        list.Search("zzz");
        await Until(() => list.Face == ListFace.NothingFound);
        list.Search("");
        list.Set("author", "bob");
        await Until(() => list.Face == ListFace.NothingMatches);
        list.SaveView(" Bob ");
        list.ClearFilters();
        await Until(() => list.Face == ListFace.Rows && !list.FiltersActive);
        Assert.Equal("Bob", Assert.Single(list.Views).name);
        list.Apply(list.Views[0]);
        Assert.Equal("bob", list.Setting("author"));
        list.DeleteView("Bob");
        Assert.Empty(list.Views);
        w.On(First, ForgeWorld.List().Replace("\"gh_available\":true", "\"gh_available\":false"));
        await list.ReloadAsync();
        Assert.Equal(ListFace.HostToolMissing, list.Face);
    }

    [Fact]
    public async Task The_arrows_choose_a_row_and_a_link_opens_one()
    {
        w.On(First, ForgeWorld.List(ForgeWorld.Pull(7), ForgeWorld.Pull(8)));
        var list = new PullList(w.App.Model, w.Forge);
        await list.LoadAsync();
        var keys = list.Rows.Select(r => r.key).ToList();
        Assert.Equal(keys[0], list.Move(1, keys));
        Assert.Equal(keys[1], list.Move(1, keys));
        Assert.Equal(keys[1], list.Move(1, keys));
        ulong? opened = null;
        list.OpenAsked += p => opened = p.number;
        list.Ask(8, "https://github.com/O/web-shop/pull/8/files");
        Assert.Equal(8UL, opened);
        // Another repository with the same number: the browser has it.
        list.Ask(8, "https://github.com/o/other/pull/8");
        Assert.Contains("https://github.com/o/other/pull/8", w.App.Platform.Links);
    }

    [Fact]
    public async Task Quick_actions_ask_and_a_sweep_does_not()
    {
        w.On(First, ForgeWorld.List(ForgeWorld.Pull(7), ForgeWorld.Pull(8), ForgeWorld.Pull(9, state: "CLOSED")));
        w.On("GET /api/activity/projects/p1/prs/7", ForgeWorld.Detail(7));
        var list = new PullList(w.App.Model, w.Forge);
        list.Set("sort", "oldest");
        list.Asked += asked.Add;
        await list.LoadAsync();
        await list.SpeedAsync(list.Rows[0], PullSpeed.Merge);
        Assert.Equal(("Merge #7?", "Squash and merge into main (web-shop). This cannot be undone.", "Merge #7"), (asked[0].Title, asked[0].Message, asked[0].Confirm));
        w.On(Act, "The pull request changed. Refresh before merging.", 409);
        await asked[0].Run("");
        Assert.Equal(new ForgeBanner("The pull request changed. Refresh before merging.", true), list.Banner);
        var sent = w.Sent(Act)[0];
        Assert.Equal(("abc1234567", true), (sent.GetProperty("expected_head_sha").GetString(), sent.GetProperty("confirm").GetBoolean()));
        w.On(Act, "{}");
        w.On("POST /api/activity/projects/p1/prs/8/action", "{}");
        list.Sweep("p1#7", "p1#9");
        Assert.Equal(["p1#7", "p1#8"], list.Swept);
        Assert.True(list.EndSweep());
        await Until(() => list.Banner?.Text == "Closed #7, #8");
        list.Sweep("p1#7", "p1#7");
        Assert.False(list.EndSweep());
    }

    private async Task<PullPage> Page(string? detail = null)
    {
        w.On("GET /api/activity/projects/p1/prs/7", detail ?? ForgeWorld.Detail(7));
        w.On("GET /api/activity/projects/p1/prs/7/comment-meta", """{"viewer":"me","comments":[{"url":"u1","comment_id":5,"author":"me","created_at":"x","minimized":false,"reason":null}]}""");
        w.On("GET /api/activity/projects/p1/prs/7/review-threads?comments=20", """[{"id":"T/1","resolved":false,"outdated":false,"path":"a.rs","line":2,"side":"RIGHT","total_comments":1,"comments":[]}]""");
        w.On("GET /api/activity/pull-requests?state=open&limit=100", ForgeWorld.List(ForgeWorld.Pull(7), ForgeWorld.Pull(8, "On top", head: "top")));
        var page = new PullPage(w.App.Model, w.Forge, w.Repo, Rust.ActivityPullRequests(ForgeWorld.List(ForgeWorld.Pull(7))).items[0]);
        page.Asked += asked.Add;
        await page.LoadAsync();
        return page;
    }

    [Fact]
    public async Task The_page_reads_its_parts()
    {
        w.Forge.Prefetch("p1", 7, false);
        w.On("GET /api/activity/projects/p1/prs/7", ForgeWorld.Detail(7));
        var page = await Page();
        Assert.Equal((PullStatus.Open, "No conflicts with the base branch."), (page.Status, page.Detail!.mergeability));
        Assert.True(Assert.Single(page.Comments).canEdit);
        Assert.Equal("me", page.Viewer);
        Assert.Single(page.Threads);
        Assert.Single(page.Stack!.layers);
        Assert.Equal(["bob", "me"], page.Candidates(["bob", "ann"]));
        var failed = new PullPage(w.App.Model, w.Forge, w.Repo, page.Row);
        w.On("GET /api/activity/projects/p1/prs/7", "", 502);
        await failed.LoadAsync();
        Assert.Equal("HTTP 502", failed.Error);
    }

    [Fact]
    public async Task A_review_carries_its_line_comments_and_its_head()
    {
        var page = await Page();
        w.On(Act, "{}");
        page.StartDraft("a.rs", new DiffCell(DiffLineType.Deleted, 4, null, "x", "k"));
        page.AddDraft(" Why? ");
        Assert.True(page.Reviewing && page.CanFinish);
        w.On("GET /api/activity/projects/p1/prs/7", ForgeWorld.Detail(7, "def7654321"));
        await page.LoadAsync();
        Assert.Equal("New commits were pushed. A merge or review still applies to abc1234.", page.StaleReview);
        page.Verdict = "request_changes";
        await page.SubmitReviewAsync();
        Assert.Equal("Request changes on #7?", asked[^1].Title);
        await asked[^1].Run("");
        var sent = w.Sent(Act)[^1];
        Assert.Equal(("request_changes", "abc1234567"), (sent.GetProperty("event").GetString(), sent.GetProperty("expected_head_sha").GetString()));
        var line = sent.GetProperty("comments")[0];
        Assert.Equal(("a.rs", 4, "LEFT", "Why?"), (line.GetProperty("path").GetString(), line.GetProperty("line").GetInt32(), line.GetProperty("side").GetString(), line.GetProperty("body").GetString()));
        Assert.Empty(page.Pending);
        Assert.Equal("", page.StaleReview);
        Assert.Equal("Review submitted", page.Banner!.Text);
    }

    [Fact]
    public async Task Writes_ask_say_and_read_again()
    {
        var page = await Page();
        w.On(Act, "{}");
        var written = 0;
        page.Written += () => written++;
        page.AskMerge("rebase");
        Assert.Equal("rebase", w.Forge.MergeMethod);
        Assert.Equal("Rebase and merge into main. This cannot be undone.", asked[^1].Message);
        await asked[^1].Run("");
        Assert.Equal((new ForgeBanner("Pull request merged", false), 1), (page.Banner!, written));
        page.AskApprove();
        Assert.Equal("Optional message", asked[^1].Placeholder);
        await asked[^1].Run(" ok ");
        Assert.Equal("ok", w.Sent(Act)[^1].GetProperty("body").GetString());
        page.ComposerText = "Bye";
        page.AskClose(true);
        Assert.EndsWith(" Your comment is posted first.", asked[^1].Message);
        await asked[^1].Run("");
        Assert.Equal("Bye", w.Sent(Act)[^1].GetProperty("comment").GetString());
        Assert.Equal("", page.ComposerText);
        await page.ChangeLabelsAsync(["bug"]);
        var count = w.Sent(Act).Length;
        await page.ChangeLabelsAsync(["ui"]);
        Assert.Equal(count + 1, w.Sent(Act).Length);
        Assert.Equal("bug", w.Sent(Act)[^1].GetProperty("remove_labels")[0].GetString());
        w.On(Act, "", 500);
        Assert.False(await page.SaveTitleAsync("New"));
        Assert.Equal(new ForgeBanner("HTTP 500", true), page.Banner);
        w.On("POST /api/activity/projects/p1/review-threads/T%2F1/action", "locked", 409);
        Assert.Equal("locked", await page.ReplyAsync(page.Threads[0], "yes"));
    }

    [Fact]
    public async Task Threads_start_from_the_page()
    {
        var page = await Page();
        await page.FixAsync("a.rs:2", "let x;");
        Assert.Equal("Fix a.rs:2 (PR #7)", w.App.Core.Made[^1].title);
        Assert.Contains(w.App.Core.Requests, r => r.StartsWith("POST /api/dispatch", StringComparison.Ordinal) && r.Contains("send_turn"));
        w.App.Core.MakeFailure = "No agent.";
        await page.ExplainAsync();
        Assert.Equal(new ForgeBanner("No agent.", true), page.Banner);
        w.App.Core.MakeFailure = null;
        page.AskWorktree();
        await asked[^1].Run("");
        Assert.Equal((true, "fix-login"), (w.App.Core.Made[^1].useWorktree, w.App.Core.Made[^1].baseBranch));
        var door = new Door();
        w.App.Model.Conversation.Composer = door;
        page.AskAboutStop(2, "Stop", "Why?");
        Assert.Null(w.App.Model.Shell.ThreadId);
        Assert.Equal("Pull request #7: Fix the login (https://github.com/o/web-shop/pull/7)\nReview guide, stop 2: Stop\nWhy?", door.Text);
    }

    private sealed class Door : IComposerDoor
    {
        public string Text = "";
        public void Reply(string text) { }
        public void Quote(string text, string? itemId) { }
        public void Put(string text, string attachmentsJson) { }
        public void Append(string text) => Text += text;
        public void Attach(string path) { }
    }

    [Fact]
    public async Task The_diff_comes_by_pages_and_by_commit()
    {
        static string File(string path) => $$"""{"path":"{{path}}","status":"modified","added":1,"removed":0,"hunks":[{"header":"@@","lines":[{"kind":"add","old_line":null,"new_line":2,"content":"x"}]}]}""";
        const string pages = "GET /api/activity/projects/p1/prs/7/diff-page";
        var page = await Page();
        w.On(pages, "API rate limit exceeded", 500);
        await page.Code.LoadAsync(false);
        Assert.False(page.Code.Loaded);
        Assert.Equal("API rate limit exceeded", page.Code.Error);
        w.On(pages, $$"""{"files":[{{File("a.rs")}}],"next_page":2}""");
        await page.Code.LoadAsync(true);
        Assert.True(page.Code.HasMorePages);
        Assert.Equal(ThreadPlace.Line, Assert.Single(page.Code.Placed).place);
        await page.Code.MoreAsync();
        Assert.NotEqual("", page.Code.MoreError);
        w.On(pages + "?page=2", $$"""{"files":[{{File("tests/b.rs")}}],"next_page":null}""");
        await page.Code.MoreAsync();
        Assert.Equal((2, "", false), (page.Code.Shown.Count, page.Code.MoreError, page.Code.HasMorePages));
        page.Code.HideTests = true;
        Assert.Single(page.Code.Shown);
        page.Code.HideTests = false;
        var file = page.Code.AllFiles[0];
        page.Code.Tick(file, true);
        Assert.Equal(1, page.Code.ViewedCount);
        page.Code.CollapseAll(true);
        Assert.True(page.Code.IsCollapsed("a.rs"));
        w.On("GET /api/activity/projects/p1/commits/c0ffee/diff", $"[{File("c.rs")}]");
        page.Code.ShowCommit(new DeskTimelineRow(DeskTimelineLook.Commit, "ann", "committed", "", "One\ntwo", "c0ffee", null, null, false));
        await Until(() => page.Code.Loaded);
        Assert.Equal(("c.rs", "One", "code"), (page.Code.Shown[0].path, page.Code.ScopeTitle, page.Tab));
    }

    [Fact]
    public async Task A_guide_is_written_and_followed()
    {
        const string guide = "/api/projects/p1/prs/7/review-guide";
        var page = await Page();
        w.On("PUT /api/review-guides/settings", """{"enabled":true,"instructions":""}""");
        w.On("GET " + guide, """{"guide":null,"run":null,"current_head_sha":"h","enabled":true}""");
        await page.Guide.OpenAsync();
        Assert.True(page.Guide.State is { pending: false, canWrite: true, guide: null });
        w.On("POST " + guide, "No model.", 409);
        await page.Guide.WriteAsync();
        Assert.Equal("No model.", page.Guide.Failure);
        static string Stop(string title) => $$"""{"title":"{{title}}","summary":"","attention":null,"excerpts":[],"files":[],"notes":[],"questions":[]}""";
        w.On("POST " + guide, $$"""{"guide":{"head_sha":"h","generated_at":"x","model_selection":{"instance_id":"i","model":"m"},"stops":[{{Stop("One")}},{{Stop("Two")}}]},"run":null,"current_head_sha":"h2","enabled":true}""");
        await page.Guide.WriteAsync();
        Assert.True(page.Guide.State.stale);
        Assert.Equal((2, 1), (page.Guide.Stops.Count, page.Guide.SeenCount));
        page.Guide.Go(5);
        Assert.Equal((1, 2), (page.Guide.Stop, page.Guide.SeenCount));
    }
}

public sealed class DiffPanelTests : IDisposable
{
    private readonly ForgeWorld w = new();
    private readonly DiffPanelModel panel;

    public DiffPanelTests() => panel = new DiffPanelModel(w.App.Model, w.Repo);
    public void Dispose() => w.Dispose();

    private const string Diff = "GET /api/threads/t1/diff?scope=changes&base=auto&ignore_ws=false";
    private const string Files = """[{"path":"src/a.rs","status":"modified","added":1,"removed":0,"hunks":[{"header":"@@","lines":[{"kind":"add","old_line":null,"new_line":2,"content":"x"}]}]},{"path":"tests/b.rs","status":"added","added":2,"removed":0,"hunks":[]}]""";

    [Fact]
    public async Task The_panel_reads_marks_and_comments()
    {
        w.Routes[Diff] = _ => new(200, Files) { Headers = new Dictionary<string, string> { ["x-fondation-diff-base"] = "origin/main" } };
        w.On("GET /api/threads/t1/viewed", """["src/a.rs"]""");
        await panel.LoadAsync();
        var p = panel.Panel;
        Assert.Equal((2, "origin/main (auto)", 3U, true), (p.files.Count, p.baseTitle, p.added, p.files[0].viewed));
        Assert.True(p.allExpanded);
        panel.HideTests = true;
        Assert.Equal("Show 1 hidden test file", panel.Panel.hiddenTestsTitle);
        w.On("POST /api/threads/t1/viewed", "{}");
        await panel.MarkViewedAsync("src/a.rs");
        Assert.False(w.Sent("POST /api/threads/t1/viewed")[0].GetProperty("viewed").GetBoolean());
        Assert.False(panel.Panel.files[0].viewed);
        w.On("POST /api/threads/t1/viewed", "", 500);
        await panel.MarkViewedAsync("src/a.rs");
        Assert.False(panel.Panel.files[0].viewed);
        Assert.Equal("Couldn't mark the file as viewed", w.App.Model.Toasts.Toasts[^1].Title);

        var line = panel.Document!.Rows("src/a.rs", false)[0].rows[0].left!;
        string? removed = null;
        panel.RemovedFromChat += t => removed = t;
        panel.Comment("src/a.rs", line, " Why ");
        var comment = Assert.Single(panel.CommentsOn(line.key));
        Assert.Equal("Comment on `src/a.rs:2`:\n```\nx\n```\nWhy", comment.block);
        panel.Delete(comment);
        Assert.Equal(comment.block, removed);
        await panel.CommentFileAsync("src/a.rs", "Split it");
        Assert.Contains(w.App.Core.Requests, r => r.Contains("Review on `src/a.rs`: Split it") || r.Contains("Review on \\u0060src/a.rs\\u0060: Split it"));
        await panel.ScopeAsync("turn");
        Assert.Equal(DiffPlaceholder.Failed, panel.Panel.placeholder);
    }

    [Fact]
    public async Task Conflicts_are_resolved_file_by_file()
    {
        const string root = "/api/threads/t1/conflicts";
        static string State(bool a, bool b, bool can) => $$"""{"operation":"merge","ours_label":"main","theirs_label":"feature","step":null,"total_steps":null,"files":[{"path":"a.rs","kind":"both-modified","resolved":{{(a ? "true" : "false")}}},{"path":"b.rs","kind":"deleted-by-us","resolved":{{(b ? "true" : "false")}}}],"unresolved":{{(a ? 0 : 1) + (b ? 0 : 1)}},"can_continue":{{(can ? "true" : "false")}}}""";
        w.On("GET " + root, State(false, false, false));
        await panel.LoadConflictsAsync("t1");
        Assert.Equal("2 files with conflicts", panel.Conflicts!.banner);
        w.On($"GET {root}/file?path=a.rs", """{"path":"a.rs","kind":"both-modified","resolved":false,"binary":false,"base":"b","ours":"o","theirs":"t","working":"w","segments":[{"kind":"common","text":"x\n"},{"kind":"conflict","index":0,"ours":"o","base":"b","theirs":"t"}],"conflict_count":1}""");
        w.On($"GET {root}/file?path=b.rs", """{"path":"b.rs","kind":"deleted-by-us","resolved":false,"binary":false,"base":"b","ours":null,"theirs":"t","working":null,"segments":[],"conflict_count":0}""");
        var m = new ConflictsModel(w.App.Model, w.Repo, "t1");
        await m.LoadAsync();
        Assert.Equal(("a.rs", false), (m.Selected, m.AllChosen));
        m.Edit(0, "o");
        m.Write(0, "mine");
        Assert.True(m.AllChosen);
        w.On($"POST {root}/resolve", "markers remain", 409);
        await m.ApplyAsync();
        Assert.Equal("markers remain", m.Error);
        w.On($"POST {root}/resolve", "{}");
        w.On("GET " + root, State(true, false, false));
        var resolved = 0;
        m.Resolved += () => resolved++;
        await m.ApplyAsync();
        var sent = w.Sent($"POST {root}/resolve")[^1];
        Assert.Equal(("custom", "mine"), (sent.GetProperty("choices")[0].GetString(), sent.GetProperty("custom").GetProperty("0").GetString()));
        Assert.Equal((1, "b.rs"), (resolved, m.Selected));
        w.On("GET " + root, State(true, true, true));
        await m.TakeSideAsync(ConflictChoice.Theirs);
        Assert.Equal("theirs", w.Sent($"POST {root}/resolve")[^1].GetProperty("side").GetString());
        w.On($"POST {root}/continue", """{"outcome":"done","message":"","state":{"operation":null,"ours_label":null,"theirs_label":null,"step":null,"total_steps":null,"files":[],"unresolved":0,"can_continue":false}}""");
        var finished = false;
        m.Finished += () => finished = true;
        await m.ContinueAsync();
        Assert.True(finished);
    }
}

public sealed class LinkedTests : IDisposable
{
    private readonly ForgeWorld w = new();
    private readonly LinkedModel linked;

    public LinkedTests()
    {
        w.On("GET /api/projects/p1/prs?thread_id=t1", new JsonArray(Summary(7, "feature"), Summary(8, "x")).ToJsonString());
        w.On("GET /api/projects/p1/issues", """[{"number":3,"title":"I","state":"OPEN","author":"a","url":"u","labels":[],"updated_at":"2026-03-01"}]""");
        foreach (var n in new ulong[] { 7, 8, 9 }) w.On($"GET /api/projects/p1/prs/{n}", new JsonObject { ["summary"] = Summary(n, n == 7 ? "feature" : "x"), ["body"] = "", ["checks"] = new JsonArray(), ["comments"] = new JsonArray(), ["head_sha"] = "abc" }.ToJsonString());
        linked = new LinkedModel(w.App.Model, w.Repo, w.Forge);
        linked.Appear();
    }

    public void Dispose() => w.Dispose();

    private static JsonObject Summary(ulong n, string head)
    {
        var p = ForgeWorld.Pull(n, head: head);
        foreach (var key in new[] { "project_id", "project_name", "labels", "checks", "review_requests" }) p.Remove(key);
        return p;
    }

    [Fact]
    public async Task The_panel_lists_links_and_watches()
    {
        await linked.LoadAsync();
        Assert.Equal((2, 7UL, 7UL), (linked.Panel.pullRequests.Count, linked.Current!.summary.number, linked.BranchPull!.Value));
        Assert.Equal("Use a pull request URL, 123, or #123.", await linked.LinkAsync("zzz"));
        Assert.Equal("Pull request #44 was not found in this repository.", await linked.LinkAsync("#44"));
        Assert.Equal("", await linked.LinkAsync("9"));
        Assert.Equal([9UL], w.Forge.LinkedPulls("t1"));
        Assert.Equal("3 open · 3 linked", linked.Panel.footer);
        linked.Watch(7, true);
        Assert.True(linked.Panel.pullRequests.Find(p => p.number == 7)!.watched);
        linked.Dismiss(8);
        Assert.Equal("1 dismissed · Restore", linked.Panel.restore);
        linked.Restore();
        Assert.Null(linked.Panel.restore);
        linked.Unlink(9);
        Assert.Empty(w.Forge.LinkedPulls("t1"));
        w.On("POST /api/projects/p1/prs/7/merge", "The pull request changed. Refresh before merging.", 409);
        Assert.Equal("The pull request changed. Refresh before merging.", await linked.MergeAsync());
        Assert.Equal("abc", w.Sent("POST /api/projects/p1/prs/7/merge")[0].GetProperty("expected_head_sha").GetString());
    }
}
