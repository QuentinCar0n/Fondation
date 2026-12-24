using System.Text.Json.Nodes;
using Fondation.App.Automations;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>The automations, the scheduled tasks and the workflows on a fake daemon.</summary>
public sealed class AutomationsTests : IDisposable
{
    private readonly TestApp t = new(online: true);
    public void Dispose() => t.Dispose();

    private void On(string route, string body, int status = 200) => t.Core.Routes[route] = _ => new(status, body);
    private string[] Asked(string start) { lock (t.Core.Requests) return [.. t.Core.Requests.Where(r => r.StartsWith(start, StringComparison.Ordinal))]; }

    private static JsonObject Automation(string name = "Nightly", bool digest = false) => new()
    {
        ["id"] = "aut_1", ["template"] = "nightly_issue_fixer", ["name"] = name, ["enabled"] = true, ["scope"] = new JsonObject { ["kind"] = "all" },
        ["trigger"] = new JsonObject { ["timeOfDay"] = "01:00", ["endTime"] = "06:00", ["weekdays"] = new JsonArray(1, 2) },
        ["settings"] = new JsonObject { ["label"] = "auto", ["budget_usd"] = 10.0, ["provider"] = null, ["model"] = null, ["max_tries"] = 2, ["draft_pr"] = true, ["issue_timeout_minutes"] = 90 },
        ["created_at"] = 1, ["updated_at"] = 5, ["glyph"] = "x", ["tint"] = new JsonArray(), ["queued"] = 2, ["needs_review"] = 0, ["next_run_at"] = null, ["window_open"] = false, ["running"] = false, ["active_run_id"] = null, ["last_run"] = null,
        ["unseen_digest"] = !digest ? null : new JsonObject { ["run_id"] = "r1", ["automation_id"] = "aut_1", ["automation_name"] = name, ["fixed"] = 2, ["failed"] = 0, ["blocked"] = 1, ["skipped"] = 0, ["spent_usd"] = 3.4, ["stop_reason"] = null },
    };

    private static JsonObject Issue(int n) => new()
    {
        ["automation_id"] = "aut_1", ["project_id"] = "p1", ["project_name"] = "web-shop", ["number"] = n, ["title"] = $"Issue {n}", ["url"] = $"https://x/{n}", ["position"] = n, ["state"] = "queued", ["attempts"] = 0, ["added_at"] = 1,
    };

    private static string Detail() => new JsonObject
    {
        ["automation"] = Automation(), ["queue"] = new JsonArray(Issue(1), Issue(2), Issue(3)), ["review"] = new JsonArray(), ["last_run"] = null, ["last_run_items"] = new JsonArray(),
        ["stats"] = new JsonObject { ["fixed_this_week"] = 0, ["success_rate"] = null, ["avg_minutes"] = null, ["cost_last_night"] = null }, ["projects"] = new JsonArray(), ["stopped"] = false,
    }.ToJsonString();

    private void List(bool digest = false) => On("GET /api/automations", new JsonObject { ["automations"] = new JsonArray(Automation(digest: digest)), ["stopped"] = false }.ToJsonString());

    [Fact]
    public async Task The_section_hides_without_automations_and_a_night_is_told_once()
    {
        var told = new List<(string Id, string Title, string Body, Action Open)>();
        var model = new AutomationsModel(t.Model, (id, title, body, open) => told.Add((id, title, body, open)));
        await model.LoadAsync();
        Assert.False(model.Shown);
        List(digest: true);
        await model.LoadAsync();
        await model.LoadAsync();
        Assert.True(model.Shown);
        var one = Assert.Single(told);
        Assert.Equal(("automation-r1", "Nightly: night finished"), (one.Id, one.Title));
        one.Open();
        Assert.Equal((PageIds.Automation, "aut_1"), (t.Model.Shell.Page, t.Model.Shell.PageArgument));
        On("GET /api/extensions", """{"extensions":[{"id":"dev.fondation.automations","name":"Automations","version":"1","summary":"","tier":"builtin","enabled":false,"permissions":[],"contributes":{},"state":"stopped"}]}""");
        await model.LoadAsync();
        Assert.False(model.Shown);
    }

    [Fact]
    public async Task The_queue_changes_before_the_machine_answers()
    {
        List();
        On("GET /api/automations/aut_1", Detail());
        var model = new AutomationsModel(t.Model);
        await model.LoadAsync();
        Assert.True(await model.LoadDetailAsync("aut_1"));
        On("POST /api/automations/aut_1/queue/reorder", "refused", 409);
        var orders = new List<string>();
        void Told() => orders.Add(string.Join(',', model.Detail("aut_1")!.queue.Select(q => q.number)));
        model.Changed += Told;
        await model.ReorderAsync("aut_1", 0, 3);
        Assert.Equal("2,3,1", orders[0]);
        model.Changed -= Told;
        // The machine said no: its order comes back, and the reason shows.
        Assert.Equal("1,2,3", orders[^1]);
        Assert.Equal("refused", Assert.Single(t.Model.Toasts.Toasts).Description);
        Assert.Contains("""{"order":["p1:2","p1:3","p1:1"]}""", Assert.Single(Asked("POST /api/automations/aut_1/queue/reorder")));
        On("GET /api/automations/aut_1", "", 404);
        On("GET /api/automations", """{"automations":[],"stopped":false}""");
        await model.LoadAsync();
        Assert.False(await model.LoadDetailAsync("aut_1"));
    }

    [Fact]
    public void Edits_of_the_settings_are_not_written_over()
    {
        var a = Rust.AutomationUsualTemplates();
        Assert.Equal(6, a.Count);
        List();
        var model = new AutomationsModel(t.Model);
        model.LoadAsync().Wait();
        var form = new AutomationForm();
        Assert.True(form.Load(model.View.automations[0], true));
        Assert.Equal(("Nightly", "auto", 10.0, true), (form.Name, form.Label, form.Budget, form.AllProjects));
        form.Budget = 12;
        Assert.False(form.Load(model.View.automations[0]));
        Assert.Equal(12, form.Budget);
        form.Saved();
        Assert.True(form.Load(model.View.automations[0]));
    }

    private const string Task1 = """{"id":"sch_1","project_id":"p1","title":"Check","prompt":"Look","provider_instance_id":"claude","runtime_mode":"auto","interval_secs":300,"cron_expr":null,"enabled":true,"webhook_token":"whk_1","run_count":0}""";

    [Fact]
    public async Task Tasks_follow_the_project_of_the_settings()
    {
        t.Give();
        On("GET /api/schedules", $"[{Task1},{Task1.Replace("sch_1", "sch_2").Replace("\"p1\"", "\"p2\"")}]");
        On("GET /api/kv/schedule.sch_1.options", """{"mode":"webhook"}""");
        var model = new SchedulesModel(t.Model);
        await model.LoadAsync();
        Assert.Equal(["On webhook · Listening · web-shop", "Every 5 min · Next run in 5 min · api"], model.Shown.Select(model.Line));
        t.Model.Scope.Set("p2");
        Assert.Equal("sch_2", Assert.Single(model.Shown).id);
        t.Model.Scope.Set("");
        On("POST /api/schedules", "too fast", 400);
        await model.SetEnabledAsync(model.Shown[0], false);
        Assert.Equal("too fast", model.UpdateError);
        Assert.Contains("\"enabled\":false", Assert.Single(Asked("POST /api/schedules")));
    }

    [Fact]
    public async Task A_task_is_saved_options_first()
    {
        t.Give();
        ScheduleProblem? problem = null;
        var editor = new ScheduleEditor(t.Model, null, "p1", "claude");
        editor.Problem += p => problem = p;
        await editor.LoadAsync();
        Assert.False(await editor.SaveAsync());
        Assert.Equal("Scheduled task is incomplete", problem?.title);
        editor.Draft = editor.Draft with { title = "Check", prompt = "Look" };
        editor.SetMode("webhook");
        editor.SetDestination("continue");
        editor.Options = editor.Options with { threadId = "a" };
        editor.SetProject("p2");
        Assert.Null(editor.Options.threadId);
        editor.Draft = editor.Draft with { requireSignature = true, signatureSecret = "s" };
        Assert.False(await editor.SaveAsync());
        Assert.Equal(("Could not save scheduled task", "The environment did not answer."), (problem?.title, problem?.detail));
        lock (t.Core.Requests) t.Core.Requests.Clear();
        var made = "";
        t.Core.Routes["POST /api/schedules"] = json => { made = JsonNode.Parse(json!)!["id"]!.GetValue<string>(); return new(200, "{}"); };
        await editor.SaveAsync();
        var order = Asked("P").Select(r => r.Split(' ')[0] + " " + r.Split(' ')[1].Split('/')[2]).ToArray();
        Assert.Equal(["PUT kv", "POST schedules"], order);
        Assert.StartsWith("sch_", made);
    }

    [Fact]
    public async Task The_last_day_stays_and_a_deleted_task_cannot_be_saved()
    {
        t.Give();
        On("GET /api/kv/schedule.sch_1.options", """{"mode":"fixed_time","weekdays":[1,2]}""");
        var task = Rust.ScheduledTasks($"[{Task1}]")![0];
        var editor = new ScheduleEditor(t.Model, task, "p1", "claude");
        await editor.LoadAsync();
        editor.ToggleDay(1);
        editor.ToggleDay(2);
        Assert.Equal([2L], editor.Options.weekdays);
        Assert.True(editor.CanSave);
        editor.Look([]);
        Assert.True(editor.Missing);
        Assert.False(editor.CanSave);
        editor.Look([task]);
        Assert.True(editor.CanSave);
        On("POST /api/schedules/sch_1/webhook-secret", """{"secret":"abc"}""");
        await editor.GenerateSecretAsync();
        Assert.Equal(("abc", "x-fondation-signature", true), (editor.NewSecret, editor.Draft.signatureHeader, editor.Draft.requireSignature));
        t.Core.Go(CoreConnection.Offline);
        Assert.False(editor.CanSave);
    }

    private static string Runs(string status = "waiting") => $$"""
        [{"id":"r1","workflow":"Release","file":"release.json","status":"{{status}}","step":0,"started_ms":10,"updated_ms":0,"transcript":[],
        "questions":[{"step":0,"title":"Publish?","kind":"choice","choices":["Yes","No"],"answer":null,"skipped":false,"thread_id":"thr"}]}]
        """;

    private async Task<WorkflowsModel> Workflows()
    {
        t.Prefs.Set(WorkflowsModel.EnabledKey, true);
        On("GET /api/labs/workflows/definitions", """{"dir":"C:\\w","files":[{"file":"release.json","path":"C:\\w\\release.json","content":"{}","modified_ms":0,"error":null,"workflows":["Release"]}]}""");
        On("GET /api/labs/workflows/runs", Runs());
        var model = new WorkflowsModel(t.Model);
        await model.LoadAsync();
        return model;
    }

    [Fact]
    public async Task Keys_answer_the_first_question()
    {
        var model = await Workflows();
        Assert.False(model.Key('1', false));
        model.View = "questions";
        model.Reasons["r1"] = "ready";
        On("POST /api/labs/workflows/runs/r1/answer", "{}");
        Assert.False(model.Key('3', false));
        Assert.True(model.Key('2', false));
        Assert.True(model.Key('2', true));
        Assert.Equal("""POST /api/labs/workflows/runs/r1/answer {"choice":"No","reason":"ready"}""", Assert.Single(Asked("POST")));
        Assert.True(model.Key('l', false));
        Assert.Equal("r1#0", model.LinkedItem);
        Assert.True(model.Key('o', false));
        Assert.Equal(("runs", "r1", true), (model.View, model.OpenRun, model.FromQuestion));
        model.BackToQuestion();
        Assert.Equal("questions", model.View);
    }

    [Fact]
    public async Task A_thread_leads_to_its_run()
    {
        var model = await Workflows();
        model.View = "definitions";
        model.OpenThreadRun("thr");
        Assert.Equal((PageIds.Workflows, "runs", "r1", false), (t.Model.Shell.Page, model.View, model.FocusedRun, model.LinkProblem));
        model.OpenThreadRun("other");
        Assert.True(model.LinkProblem);
    }

    [Fact]
    public async Task A_draft_is_kept_until_it_is_saved()
    {
        var model = await Workflows();
        model.Pick("release.json");
        Assert.Equal(("{}", false, "1 run"), (model.Draft, model.Dirty, model.RunsText));
        model.Draft = "{ }";
        await model.LoadAsync();
        Assert.Equal(("{ }", true), (model.Draft, model.Dirty));
        On("PUT /api/labs/workflows/definitions/release.json", "no name", 400);
        await model.SaveAsync();
        Assert.Equal("Not saved. Nothing changed on the server. no name", model.Status);
        Assert.True(model.Dirty);
        On("DELETE /api/labs/workflows/definitions/release.json", "", 204);
        await model.DeleteAsync();
        // The fake still lists it.
        Assert.Equal("Deleted, but what runs has not caught up yet.", model.Status);
        model.Pick(null);
        Assert.Contains("New workflow", model.Draft);
    }
}
