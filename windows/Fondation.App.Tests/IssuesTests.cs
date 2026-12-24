using System.Text.Json.Nodes;
using Fondation.App.Git;
using Fondation.App.Issues;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>The issues and the map of the machines on a fake daemon.</summary>
public sealed class IssuesTests : IDisposable
{
    private readonly ForgeWorld w = new();
    private readonly List<ForgeAsk> asked = [];
    public void Dispose() => w.Dispose();

    private const string First = "GET /api/activity/issues?state=open&limit=30", Act = "POST /api/activity/projects/p1/issues/3/action", One = "GET /api/activity/projects/p1/issues/3";

    private static JsonObject Issue(ulong n, string project = "p1") => new()
    {
        ["project_id"] = project, ["project_name"] = "web-shop", ["number"] = n, ["title"] = $"Issue {n}", ["state"] = "OPEN", ["author"] = "ann", ["labels"] = new JsonArray("bug"), ["url"] = $"https://x/{n}", ["updated_at"] = "2026-03-01T00:00:00Z",
    };

    private static string Detail(Action<JsonObject>? with = null)
    {
        var d = new JsonObject
        {
            ["number"] = 3, ["title"] = "Issue 3", ["state"] = "OPEN", ["body"] = "", ["author"] = "ann", ["url"] = "https://x/3", ["labels"] = new JsonArray(new JsonObject { ["name"] = "bug", ["color"] = "" }), ["assignees"] = new JsonArray("bob"),
            ["created_at"] = "2026-03-01T00:00:00Z", ["updated_at"] = "2026-03-01T00:00:00Z", ["comments"] = new JsonArray(Comment("new")), ["older_comments"] = 2,
        };
        with?.Invoke(d);
        return d.ToJsonString();
    }

    private static JsonObject Comment(string body) => new() { ["author"] = "carl", ["body"] = body, ["created_at"] = "2026-03-01T00:00:00Z" };

    [Fact]
    public async Task Projects_can_be_hidden()
    {
        w.On(First, ForgeWorld.List(Issue(1), Issue(2, "p2")));
        var list = new IssueList(w.App.Model, w.Forge);
        await list.LoadAsync();
        Assert.Equal((ListFace.Rows, 2), (list.Face, list.Rows.Count));
        list.Hide("p1");
        for (var i = 0; i < 100 && list.Rows.Count > 1; i++) await Task.Delay(10);
        Assert.Equal(2UL, Assert.Single(list.Rows).number);
        list.Hide("p2");
        Assert.Equal((ListFace.AllHidden, "p1,p2"), (list.Face, list.Setting("hidden")));
        list.ShowAll();
        Assert.Equal("", list.Setting("hidden"));
        w.On(First, """{"items":[],"errors":[{"project_id":"p1","project_name":"P","message":"no remote"}],"projects_scanned":1,"gh_available":true}""");
        await list.ReloadAsync();
        Assert.Equal(ListFace.NoProject, list.Face);
        Assert.Contains("P: no remote", list.RefreshTip);
    }

    private async Task<IssuePage> Page(string detail)
    {
        w.On(One, detail);
        w.On("GET /api/activity/pull-requests?state=all&limit=50", ForgeWorld.List(ForgeWorld.Pull(7, head: "fix/3"), ForgeWorld.Pull(8)));
        var page = new IssuePage(w.App.Model, w.Forge, Rust.ActivityIssues(ForgeWorld.List(Issue(3))).items[0]);
        page.Asked += asked.Add;
        await page.LoadAsync();
        return page;
    }

    [Fact]
    public async Task The_page_reads_comments_people_and_links()
    {
        var page = await Page(Detail());
        Assert.Equal(("1 comment", true, 7UL), (page.Count, page.HasOlder, Assert.Single(page.Pulls).number));
        w.On(One[4..].Insert(0, "GET ") + "/comments?before=1", new JsonObject { ["comments"] = new JsonArray(Comment("old"), Comment("older")), ["older"] = 0 }.ToJsonString());
        await page.LoadOlderAsync();
        Assert.Equal(["old", "older", "new"], page.Comments.Select(c => c.body));
        Assert.False(page.HasOlder);
        Assert.Equal(["ann", "bob", "carl", "zoe"], page.Candidates(["zoe", "ann"]));
        Assert.Equal("t1", page.OpenThread);
        page.Link("t1", true);
        Assert.Null(page.OpenThread);
        Assert.Equal("t1", Assert.Single(page.Linked).id);
        Assert.Equal("[3]", w.App.Prefs.Text("fondation.linkedIssues.t1"));
        w.On("GET /api/activity/projects/p1/labels", """[{"name":"ui","color":"ff0000"}]""");
        Assert.Equal(["ui", "bug"], (await page.LabelsAsync()).Select(l => l.name));
    }

    [Fact]
    public async Task A_comment_may_close_the_issue_and_keeps_its_audience()
    {
        var page = await Page(Detail(d => d["comment_audiences"] = new JsonArray("internal", "public")));
        w.On(Act, "{}");
        Assert.False(page.CanComment);
        page.Text = " Done ";
        page.Internal = true;
        page.Closes = true;
        await page.SubmitAsync();
        Assert.Empty(w.Sent(Act));
        Assert.Equal("Comment and close #3?", asked[0].Title);
        await asked[0].Run("");
        var sent = w.Sent(Act);
        Assert.Equal(["issue_comment", "issue_close"], sent.Select(s => s.GetProperty("action").GetString()));
        Assert.True(sent[0].GetProperty("internal").GetBoolean());
        Assert.Equal("completed", sent[1].GetProperty("reason").GetString());
        Assert.Equal(("", false, "Commented and closed #3"), (page.Text, page.Closes, page.Banner!.Text));
        page.AskClose(false);
        Assert.Equal("Close #3 as not planned?", asked[^1].Title);
        await page.ChangeAssigneesAsync(["ann"]);
        Assert.Equal(("ann", "bob"), (w.Sent(Act)[^1].GetProperty("add")[0].GetString(), w.Sent(Act)[^1].GetProperty("remove")[0].GetString()));
        w.On(Act, "closed", 409);
        Assert.False(await page.SaveBodyAsync("x"));
        Assert.Equal(new ForgeBanner("closed", true), page.Banner);
    }

    [Fact]
    public async Task A_thread_starts_from_an_issue()
    {
        await IssueList.StartThreadAsync(w.App.Model, w.Forge, "p1", 3, "Issue 3", "https://x/3");
        Assert.Equal("#3 Issue 3", w.App.Core.Made[0].title);
        Assert.Equal("thr_new1", w.App.Model.Shell.ThreadId);
        Assert.Contains(w.App.Core.Requests, r => r.Contains("Fix issue #3 (https://x/3): Issue 3"));
        w.App.Core.MakeFailure = "No agent.";
        await IssueList.StartThreadAsync(w.App.Model, w.Forge, "p1", 3, "Issue 3", "https://x/3");
        Assert.Equal("No agent.", w.App.Model.Toasts.Toasts[^1].Description);
    }

    [Fact]
    public async Task The_map_links_and_forgets()
    {
        w.On("GET /api/peers", """[{"environment_id":"e1","name":"Studio","endpoint":"http://s:7433","host_pubkey_b64":"k","status":"connected","linked_at_ms":1},{"environment_id":"e2","name":"Mini","endpoint":"http://m:7433","host_pubkey_b64":"k","status":"offline","linked_at_ms":1}]""");
        w.On("GET /api/peers/e1/links", """{"links":[{"environment_id":"e9","name":"Far","endpoint":"http://f","status":"paired","linked_at_ms":1,"access":"auto"}]}""");
        w.On("GET /api/cloud/status", """{"relay":"online"}""");
        using var map = new LinkMapModel(w.App.Model);
        await map.LoadAsync();
        Assert.Equal("4 machines, 3 links", map.Map.summary);
        Assert.Equal("This device · Relay online", map.Me.subtitle);
        map.Find = "stu";
        map.Step(1);
        Assert.Equal("e1", map.Selected);
        Assert.Equal("Links to 1 machine", map.Details!.outgoingTitle);
        map.TogglePicked();
        Assert.Contains("e1", map.Picked);
        map.SetZoom(9);
        Assert.Equal(2.5, map.Zoom);
        w.On("POST /api/peers/e1/unlink", """{"error":"not_linked"}""", 404);
        await map.ForgetAsync(map.Map.edges.Find(e => e.from == "e1")!);
        Assert.Equal("This PC does not link to that machine.", map.Error);

        var sheet = new LinkSheetModel(w.App.Model, map, null, ["e1", "e2"]);
        w.On("POST /api/peers", "{}");
        w.On("POST /api/peers/e1/link-back", "{}");
        w.On("POST /api/peers/e2/link-back", """{"error":"unreachable"}""", 502);
        await sheet.LinkAsync();
        var s = sheet.Sheet;
        Assert.Equal(["Linked both ways", "Linked one way"], s.rows.Select(r => r.status));
        Assert.Equal("Linked 2 machines. 1 machine could not link back.", s.summary);
        Assert.Equal("Could not link Mini back to Desk", w.App.Model.Toasts.Toasts[^1].Title);
        Assert.Equal("auto", w.Sent("POST /api/peers")[0].GetProperty("access").GetString());
    }
}
