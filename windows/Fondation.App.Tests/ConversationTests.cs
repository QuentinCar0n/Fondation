using System.Collections.Specialized;
using System.Text.Json.Nodes;
using Fondation.App.Conversation;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

public sealed class ConversationTests : IDisposable
{
    private readonly TestApp app = new(online: true);

    public void Dispose() => app.Dispose();

    private static JsonObject Item(string id, ulong n, string type, string text = "", string run = "r1", params (string, JsonNode?)[] more)
    {
        var kind = new JsonObject { ["type"] = type, ["text"] = text };
        foreach (var (k, v) in more) kind[k] = v;
        return FakeCore.Item("t1", id, n, kind, run);
    }

    private void Give(string state, params JsonObject[] items) => app.Core.Pages["t1"] = FakeCore.Page("t1", items, state, state == "running" ? "r1" : null);

    private ThreadPageViewModel Open(params ThreadInfo[] others)
    {
        app.Give([TestApp.T("t1"), .. others]);
        app.Model.Shell.Open("t1");
        return app.Model.Shell.Thread;
    }

    private static JsonObject[] Turn() =>
    [
        Item("u", 1, "user_message", "fix it"), Item("c", 2, "command_execution", more: [("command", "cargo test"), ("command_id", "cmd1"), ("exit_code", 0)]),
        Item("a", 3, "assistant_message", "Done."),
    ];

    [Fact]
    public void A_turn_is_a_message_a_fold_and_a_reply()
    {
        app.Prefs.Set("fondation.ui.mode", "advanced");
        Give("idle", Turn());
        var page = Open();
        Assert.Equal(["user_message", "work", "assistant_message"], page.Rows.Select(r => r.Shape));
        var fold = page.Rows[1];
        Assert.Empty(fold.Steps);
        page.OpenWork(fold.Work!, true);
        Assert.Same(fold, page.Rows[1]);
        Assert.Equal("cargo test", Assert.Single(fold.Steps).Text);
        Assert.Same(fold, page.RowOf("c"));
        page.OpenWork(fold.Work!, false);
        Assert.Empty(fold.Steps);
        // Also closed: the fold is where a step is.
        Assert.Same(fold, page.RowOf("c"));
    }

    [Fact]
    public void Only_the_row_that_grows_changes()
    {
        Give("running", [.. Turn()[..1], Item("a", 3, "assistant_message", "Do", more: ("streaming", true))]);
        var page = Open();
        var changed = new List<string>();
        var moved = 0;
        foreach (var r in page.Rows) r.PropertyChanged += (s, _) => changed.Add(((ConversationRow)s!).Shape);
        page.Rows.CollectionChanged += (_, _) => moved++;
        Assert.True(page.Model.AppendText("a", 2, "ne", 4_000));
        page.Refresh("t1");
        Assert.Equal(0, moved);
        Assert.Equal(["assistant_message"], changed);
        Assert.Equal("Done", page.Rows[^1].Item?.Text ?? page.Rows[^1].Steps[^1].Text);
    }

    [Fact]
    public void Older_rows_come_in_one_change_and_the_others_stay()
    {
        Give("idle", Item("u5", 5, "user_message", "five"), Item("u6", 6, "user_message", "six"));
        var page = Open();
        var five = page.Rows[0];
        var changes = new List<(NotifyCollectionChangedAction, int, int)>();
        page.Rows.CollectionChanged += (_, e) => changes.Add((e.Action, e.NewStartingIndex, e.NewItems?.Count ?? 0));
        Give("idle", [.. Enumerable.Range(1, 6).Select(i => Item("u" + i, (ulong)i, "user_message", "m" + i))]);
        page.Refresh("t1");
        Assert.Equal([(NotifyCollectionChangedAction.Add, 0, 4)], changes);
        Assert.Same(five, page.Rows[4]);
        Assert.Equal("m5", five.Text);
    }

    [Fact]
    public void Find_goes_around_the_matches()
    {
        Give("idle", Item("u1", 1, "user_message", "Red apple"), Item("u2", 2, "user_message", "pear"), Item("u3", 3, "user_message", "an APPLE"));
        var page = Open();
        var find = new FindViewModel(page);
        var jumps = new List<(string, bool)>();
        page.JumpAsked += (id, top, _) => jumps.Add((id, top));
        find.Show();
        find.Search(" apple ");
        Assert.Equal("1/2", find.Counter);
        find.Next();
        find.Next();
        find.Next(-1);
        Assert.Equal("2/2", find.Counter);
        Assert.Equal([("u1", false), ("u3", false), ("u1", false), ("u3", false)], jumps);
        find.Search("zebra");
        Assert.Equal("0/0", find.Counter);
        find.Next();
        find.Close();
        Assert.False(find.Open);
        Assert.Equal(4, jumps.Count);
    }

    [Fact]
    public async Task A_message_far_above_is_loaded_before_the_jump()
    {
        Give("idle", Item("u9", 900, "user_message", "late"));
        var page = Open();
        string? jumped = null;
        page.JumpAsked += (id, _, _) => jumped = id;
        await page.JumpAsync("gone");
        Assert.Null(jumped);
        Give("idle", Item("u1", 10, "user_message", "early"), Item("u9", 900, "user_message", "late"));
        await page.JumpAsync("u1", ordinal: 10);
        Assert.Contains("around t1 10", app.Core.Asked);
        Assert.Equal("u1", jumped);
        // The hole between the two is on the row after it.
        Assert.Null(page.Rows[0].Gap);
        Assert.NotNull(page.Rows[1].Gap);
        await page.LoadGapAsync(page.Rows[1]);
        Assert.Contains("gap t1 u9", app.Core.Asked);
    }

    [Fact]
    public async Task Fork_opens_the_new_chat_and_a_refusal_shows_a_toast()
    {
        Give("idle", Turn());
        var page = Open();
        var reply = page.Rows[^1].Item!;
        await app.Model.Conversation.ForkAsync(reply);
        var sent = JsonNode.Parse(app.Core.Requests.Last(r => r.Contains("fork_thread")).Split(' ', 3)[2])!["command"]!;
        Assert.Equal(("t1", 3), ((string?)sent["source_thread_id"], (int)sent["up_to_ordinal"]!));
        Assert.Equal((string?)sent["new_thread_id"], app.Model.Shell.ThreadId);

        app.Core.Routes["POST /api/dispatch"] = _ => new(409, "a turn runs");
        app.Model.Shell.Open("t1");
        await app.Model.Conversation.ForkAsync(reply);
        Assert.Equal("t1", app.Model.Shell.ThreadId);
        Assert.Equal("Couldn't fork the chat", app.Model.Toasts.Toasts[^1].Title);
    }

    private sealed class Door : IComposerDoor
    {
        public List<string> Got { get; } = [];
        public void Reply(string text) => Got.Add("reply " + text);
        public void Quote(string text, string? itemId) => Got.Add($"quote {itemId} {text}");
        public void Put(string text, string attachmentsJson) => Got.Add($"put {text} {attachmentsJson}");
        public void Append(string text) => Got.Add("append " + text);
        public void Attach(string path) => Got.Add("attach " + path);
    }

    [Fact]
    public async Task Edit_from_here_cuts_the_thread_and_fills_the_field()
    {
        Give("idle", [.. Turn(), Item("u2", 4, "user_message", "and this", "r2")]);
        var page = Open();
        var door = new Door();
        app.Model.Conversation.Composer = door;
        app.Core.Routes["POST /api/threads/t1/edit-from-here"] = body =>
        {
            Assert.Equal("""{"ordinal":4,"revert_files":true}""", body);
            Give("idle", Turn());
            return new(200, """{"text":"and this","attachments":[],"reverted":true,"truncated":true,"removed_items":1}""");
        };
        await app.Model.Conversation.EditFromHereAsync(page.Rows[^1].Item!, true);
        Assert.Equal(["put and this []"], door.Got);
        Assert.Equal("a", page.Rows[^1].Id);
    }

    [Fact]
    public async Task Retry_runs_the_turn_again_or_sends_the_message_to_an_old_daemon()
    {
        Give("failed", Item("u", 1, "user_message", "go"), Item("e", 2, "error", more: [("code", "overloaded"), ("message", "busy")]));
        var page = Open();
        var retry = Assert.IsType<TimelineCard.Failure>(page.Rows[^1].Item!.Card).failure.retry!;
        app.Core.Routes["POST /api/threads/t1/retry-turn"] = _ => new(200, "{}");
        await app.Model.Conversation.RetryAsync(retry);
        Assert.DoesNotContain(app.Core.Requests, r => r.Contains("send_turn"));
        app.Core.Routes.Remove("POST /api/threads/t1/retry-turn");
        await app.Model.Conversation.RetryAsync(retry);
        Assert.Contains(app.Core.Requests, r => r.Contains("send_turn") && r.Contains("\"go\""));
    }

    [Fact]
    public void Output_comes_while_a_command_runs()
    {
        Assert.Contains("command_output_chunk", app.Core.Asked);
        var told = new TaskCompletionSource<string>();
        app.Model.Conversation.Outputs.Changed += id => told.TrySetResult(id);
        app.Core.Say("command_output_chunk", """{"command_id":"cmd1","seq":1,"data":[104,105]}""");
        Assert.True(told.Task.Wait(TimeSpan.FromSeconds(5)));
        Assert.Equal(("cmd1", "hi"), (told.Task.Result, app.Model.Conversation.Outputs.Of("cmd1")));
    }

    private static ThreadInfo Child(string id, string status, string? group = null, bool side = false) =>
        TestApp.T(id) with { Full = new ThreadView(id, "p1", "[explorer] " + id, status, 0, parentThreadId: "t1", groupName: group, isSideChat: side) };

    [Fact]
    public void Sub_agents_are_grouped_stopped_and_opened_in_the_panel()
    {
        Give("idle", Turn());
        app.Core.Pages["s1"] = FakeCore.Page("s1", [FakeCore.Item("s1", "x", 1, new() { ["type"] = "user_message", ["text"] = "look" })]);
        Open(Child("s1", "running", "Review"), Child("s2", "failed", "Review"), Child("s3", "completed"), Child("s4", "running", side: true));
        var agents = app.Model.Conversation.Agents;
        Assert.Equal(["Review", ""], agents.Groups.Select(g => g.Name));
        Assert.Equal((1, "Running", "Failed", "Done"), (agents.Running, agents.Groups[0].Members[0].Status, agents.Groups[0].Members[1].Status, agents.Groups[1].Members[0].Status));
        Assert.Equal("s1", agents.Groups[0].Members[0].Title);

        app.Model.Conversation.OpenThread("s1");
        Assert.Equal(("agents", "s1", "t1"), (app.Model.Shell.Panel.Shown, agents.Opened?.Id, app.Model.Shell.ThreadId));
        Assert.Equal("look", Assert.Single(agents.Page.Rows).Text);
        Assert.True(agents.WorkflowRuns);
        agents.StopWorkflow("Review");
        Assert.Contains(app.Core.Requests, r => r.Contains("cancel_run") && r.Contains("s1"));
        Assert.Equal("Stopped", agents.Opened!.Status);
        agents.Close();
        Assert.Null(agents.Opened);
        // With Ctrl, and for a thread that is not a child: the main view.
        app.Model.Conversation.OpenThread("s1", main: true);
        Assert.Equal("s1", app.Model.Shell.ThreadId);
    }

    [Fact]
    public async Task A_goal_resumes_and_a_fork_merges_back()
    {
        app.Core.Routes["GET /api/threads/t1/goal"] = _ => new(200, """{"goal":{"objective":"Ship","status":"paused"},"title":"Goal paused","usage":"3m","can_clear":true,"can_resume":true}""");
        app.Core.Routes["POST /api/threads/t1/goal"] = _ => new(500, "no");
        app.Core.Routes["GET /api/threads/t1/merge-back"] = _ => new(200, """{"available":true,"target_thread_id":"t2","target_title":"Source","run_id":"r1"}""");
        app.Core.Routes["POST /api/threads/t1/merge-back"] = _ => new(200, "{}");
        app.Core.Routes["GET /api/threads/t1/workspace"] = _ => new(200, """{"path":"C:\\gone","exists":false,"change_project":true}""");
        Give("idle", Turn());
        app.Give(TestApp.T("t1") with { Full = new ThreadView("t1", "p1", "Fork", "completed", 0, parentThreadId: "t2", linkOrigin: "fork") }, TestApp.T("t2"));
        app.Model.Shell.Open("t1");
        var head = app.Model.Conversation.Head;
        Assert.Equal(new ThreadGoal("Goal paused · 3m", "Ship", true, true), head.Goal);
        Assert.Equal(new ThreadFolder(@"C:\gone", false, true), head.Folder);
        await head.GoalAsync(true);
        Assert.Equal("Failed to resume goal.", app.Model.Toasts.Toasts[^1].Title);
        Assert.Equal("Thread t2", head.ParentTitle);
        await head.MergeAsync();
        Assert.Contains(app.Core.Requests, r => r == """POST /api/threads/t1/merge-back {"run_id":"r1"}""");
        Assert.Equal("t2", app.Model.Shell.ThreadId);
        Assert.Null(head.Goal);
    }

    [Fact]
    public void Links_open_where_they_belong()
    {
        app.Give(TestApp.T("t1"), TestApp.T("t2"));
        app.Model.Shell.Open("t1");
        var c = app.Model.Conversation;
        c.OpenLink(new("https://example.com/a", new MarkdownLinkTarget.Web(false)));
        Assert.Equal(["https://example.com/a"], app.Platform.Links);
        c.PullRequestAsked = url => url.Contains("/pull/");
        c.OpenLink(new("https://github.com/o/r/pull/7", new MarkdownLinkTarget.Web(false)));
        c.OpenLink(new("fondation://pair", new MarkdownLinkTarget.Refused()));
        Assert.Single(app.Platform.Links);
        c.OpenFile("C:/web/src/main.ts");
        Assert.Equal("src/main.ts", app.Model.FileToShow?.Path);
        c.OpenLink(new("fondation://thread/t2", new MarkdownLinkTarget.Thread("t2")));
        Assert.Equal("t2", app.Model.Shell.ThreadId);
    }

    [Fact]
    public async Task After_a_crash_the_reader_finds_the_same_row()
    {
        using var temp = new TempFolder();
        Give("idle", Item("u1", 1, "user_message", "one"), Item("u2", 2, "user_message", "two"));
        var page = Open();
        var jumps = new List<string>();
        page.JumpAsked += (id, _, _) => jumps.Add(id);
        app.Model.Conversation.Place!.Note(page.Rows[1], 12, false);
        // Nothing is asked for in a run that did not begin after a crash.
        await app.Model.Conversation.Place.RestoreAsync("t1");
        Assert.Empty(jumps);
        for (var i = 0; i < 40 && !app.Prefs.Text("fondation.threadScroll").Contains("u2"); i++) await Task.Delay(50);
        Assert.Contains("u2", app.Prefs.Text("fondation.threadScroll"));
    }

    [Fact]
    public void The_column_leaves_room_for_the_details()
    {
        Assert.Equal((432, 736), ColumnWidths.Of(1600, "comfortable"));
        Assert.Equal((24, 552), ColumnWidths.Of(600, "wide"));
        Assert.Equal((48, 1504), ColumnWidths.Of(1600, "full"));
        // Clear of a card 280 wide, 12 from the edge and 32 away.
        var (left, width) = ColumnWidths.Of(1200, "comfortable", card: true);
        Assert.Equal((1200 - width) / 2, left);
        Assert.True(left + width <= 1200 - 12 - 280 - 32);
        Assert.True(ColumnWidths.Of(900, "comfortable", card: true) is { Left: 48, Width: 480 or 528 });
    }

    [Fact]
    public async Task A_server_is_muted_turned_off_or_signed_in()
    {
        var mcp = app.Model.Conversation.Mcp;
        Assert.Equal(McpNoticeState.Asks, mcp.Of("linear", null).state);
        app.Core.Routes["GET /api/mcp-servers"] = _ => new(200, """[{"name":"linear","enabled":true,"url":"https://x"}]""");
        app.Core.Routes["POST /api/mcp-servers"] = body => { Assert.Contains("\"enabled\":false", body); return new(200, "{}"); };
        await mcp.TurnOffAsync("linear");
        Assert.Equal(McpNoticeState.TurnedOff, mcp.Of("linear", null).state);
        mcp.Mute("other");
        Assert.Equal(McpNoticeState.Muted, mcp.Of("other", null).state);

        app.Core.Routes["POST /api/mcp-oauth/sign-in/start"] = _ => new(200, """{"authorization_url":"https://auth.example/ok"}""");
        app.Core.Routes["POST /api/mcp-oauth/sign-in/complete"] = body => body!.Contains("code=1") ? new(200, "{}") : new(400, """{"detail":"No code in that address."}""");
        var sheet = new McpSignInSheet("jira");
        await mcp.StartAsync(sheet);
        Assert.Equal("https://auth.example/ok", sheet.View().pageUrl);
        Assert.False(await mcp.FinishAsync(sheet, "jira", "http://localhost/none"));
        Assert.Equal("No code in that address.", sheet.View().error);
        Assert.True(await mcp.FinishAsync(sheet, "jira", "http://localhost/?code=1"));
        Assert.Equal(McpNoticeState.SignedIn, mcp.Of("jira", null).state);
    }

    [Fact]
    public async Task Images_are_read_once_from_the_host_and_kept()
    {
        using var temp = new TempFolder();
        var media = new MediaStore(app.Core, app.Core, temp.File("media"));
        app.Core.Routes["GET /api/media/meta?path=a.png&thread=t1"] = _ => new(200, """{"name":"a.png","width":640,"height":400,"bytes":3,"version":"7"}""");
        var asked = 0;
        var image = app.Core.Files;
        image["/api/media?path=a.png&w=1024&v=7&thread=t1"] = (200, [1, 2, 3], "image/png");
        var first = await media.LoadAsync("a.png", "t1", 840, _ => asked++);
        Assert.Equal((640, 400), (first.Width, first.Height));
        Assert.Equal([1, 2, 3], first.Data!);
        image.Clear();
        Assert.Same(first.Data, media.Known("a.png", "t1", 840)!.Data);
        // Another run finds it on the disk, by its version.
        Assert.Equal([1, 2, 3], (await new MediaStore(app.Core, app.Core, temp.File("media")).LoadAsync("a.png", "t1", 840)).Data!);
        var gone = await media.LoadAsync("b.png", "t1", 840);
        Assert.Equal("The image file is not on the host.", gone.Error!.message);
        Assert.Equal([104, 105], (await media.LoadAsync("data:image/png;base64,aGk=", null)).Data!);
    }

    [Theory]
    [InlineData("24h", "15:45")]
    [InlineData("12h", "3:45 PM")]
    public void Times_follow_the_setting(string setting, string expected)
    {
        var before = System.Globalization.CultureInfo.CurrentCulture;
        System.Globalization.CultureInfo.CurrentCulture = System.Globalization.CultureInfo.GetCultureInfo("en-US");
        try
        {
            app.Prefs.Set(Clock.Key, setting);
            var at = new DateTimeOffset(new DateTime(2025, 12, 13, 15, 45, 12)).ToUnixTimeMilliseconds();
            Assert.Equal(expected, app.Model.Clock.Time(at));
            Assert.Equal("Dec 13, " + expected, app.Model.Clock.DayTime(at));
            Assert.StartsWith("Saturday, December 13, 2025, ", app.Model.Clock.Full(at));
        }
        finally { System.Globalization.CultureInfo.CurrentCulture = before; }
    }
}
