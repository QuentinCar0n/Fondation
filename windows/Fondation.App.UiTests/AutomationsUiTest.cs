using System.Diagnostics;
using System.Text;
using System.Text.Json;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;
using static Fondation.App.UiTests.Steps;

namespace Fondation.App.UiTests;

/// <summary>
/// The automations, the scheduled tasks and the workflows on a real fondationd. The nights are written in its database:
/// no agent works and nothing goes to GitHub. The workflows run for real. Pictures in light and dark.
/// </summary>
public sealed class AutomationsUiTest(ITestOutputHelper output)
{
    private static readonly string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "web-shop");
    private static string Report => Path.Combine(AppDriver.Home, "data", "automations", "web-shop-212.pdf");

    private void Guard(AppDriver app, Action run) => Steps.Guard(output, app, run);

    /// <summary>A page with one line, by hand.</summary>
    private static byte[] Pdf(string text)
    {
        string[] objects =
        [
            "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
            $"<< /Length {text.Length + 30} >>\nstream\nBT /F1 22 Tf 60 760 Td ({text}) Tj ET\nendstream", "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ];
        var pdf = new StringBuilder("%PDF-1.4\n");
        var places = new List<int>();
        for (var i = 0; i < objects.Length; i++)
        {
            places.Add(pdf.Length);
            pdf.Append($"{i + 1} 0 obj\n{objects[i]}\nendobj\n");
        }
        var table = pdf.Length;
        pdf.Append($"xref\n0 {objects.Length + 1}\n0000000000 65535 f \n");
        foreach (var p in places) pdf.Append($"{p:D10} 00000 n \n");
        pdf.Append($"trailer << /Size {objects.Length + 1} /Root 1 0 R >>\nstartxref\n{table}\n%%EOF\n");
        return Encoding.ASCII.GetBytes(pdf.ToString());
    }

    private static async Task<AppDriver> StartAsync()
    {
        Environment.SetEnvironmentVariable("FONDATION_ENABLE_REPLAY", "1");
        AppDriver.Patience = 20;
        AppDriver.StartFresh();
        Directory.CreateDirectory(Folder);
        // A project without a remote has no issue: the daemon would empty the queue that the test writes. GitHub is never asked: gh has no account here.
        foreach (var arguments in new[] { "init -q", "remote add origin https://github.com/example/web-shop.git" })
        {
            using var git = Process.Start(new ProcessStartInfo("git", arguments) { WorkingDirectory = Folder, UseShellExecute = false, RedirectStandardError = true, CreateNoWindow = true })!;
            git.WaitForExit(10_000);
        }
        var app = Open();
        AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
        app.Text("No projects yet");
        await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_shop", name = "web-shop", root_path = Folder });
        await AppDriver.CreateThread("thr_main", "prj_shop", "Read the cart", "replay");
        await AppDriver.Api(HttpMethod.Put, "/api/settings", new { default_provider_instance_id = "replay" });
        return app;
    }

    [UiFact]
    public async Task A_night_its_queue_and_its_reports()
    {
        var app = await StartAsync();
        try
        {
            var id = "";
            Guard(app, () =>
            {
                app.Find("fd.automations");
                app.Click("fd.automations.new");
                app.Find("fd.automations.gallery");
                AppDriver.Shot("gallery", app.Window);
                app.Click("fd.automations.template.nightly_issue_fixer");
                app.Find("fd.automation.page");
                app.Text("Nothing to review. Fixed issues show up here in the morning with their PDF report and draft PR.");
                AppDriver.Shot("automation-empty", app.Window);
            });
            id = (await AppDriver.Api(HttpMethod.Get, "/api/automations")).GetProperty("automations")[0].GetProperty("id").GetString()!;
            EndDaemon(app);
            SeedNights(id);
            app = Open();
            Guard(app, () =>
            {
                AppDriver.Until("the row", () => app.Shows("fd.automation." + id), 60);
                Assert.Contains("3 to review", app.Find("fd.automation." + id).Name);
                app.Click("fd.automation." + id);
                app.Find("fd.automation.item.212");
                Both(app, "overview");
                app.Find("fd.automation.item.213").RightClick();
                Thread.Sleep(500);
                AppDriver.ShotHere("review-menu", app.Window);
                Keyboard.Type(VirtualKeyShort.ESCAPE);
                Thread.Sleep(300);

                // The report, over the window.
                app.Click("fd.automation.report.212");
                app.Find("fd.automation.report.close");
                Thread.Sleep(1500);
                AppDriver.Shot("report", app.Window);
                app.Click("fd.automation.report.close");
                app.Click("fd.automation.reviewed.212");
                AppDriver.Until("the row gone", () => !app.Shows("fd.automation.item.212"), 15);

                // The queue by the mouse, then by the keyboard.
                app.Click("fd.automation.tab.queue");
                app.Find("fd.automation.queue.301");
                Both(app, "queue");
                var (first, last) = (app.Find("fd.automation.queue.301").BoundingRectangle, app.Find("fd.automation.queue.303").BoundingRectangle);
                AppDriver.DragTo(new(first.Left + 20, first.Top + first.Height / 2), new(last.Left + 60, last.Bottom - 4));
                AppDriver.Until("301 is not the first", () => app.Find("fd.automation.queue.301").BoundingRectangle.Top > app.Find("fd.automation.queue.302").BoundingRectangle.Top, 15);
                AppDriver.Shot("queue-dragged", app.Window);
                app.Click("fd.automation.queue.more.303");
                Thread.Sleep(400);
                AppDriver.ShotHere("queue-menu", app.Window);
                Keyboard.Type(VirtualKeyShort.ESCAPE);

                app.Click("fd.automation.tab.runs");
                AppDriver.Until("the issues of the night", () => app.Window.FindFirstDescendant("fd.automation.requeue.213") is not null, 15);
                Both(app, "runs");
                app.Click("fd.automation.tab.reports");
                app.Find("fd.automation.reports.212");
                Both(app, "reports");
                app.Click("fd.automation.tab.settings");
                app.Find("fd.automation.field.name").AsTextBox().Text = "Night shift";
                app.Click("fd.automation.day.0");
                Both(app, "settings");
                app.Click("fd.automation.save");
                app.Text("Saved.");
                AppDriver.Until("the new name", () => app.Find("fd.automation.name").Name == "Night shift", 15);
                app.Click("fd.automation.stopAll");
                app.Find("fd.automation.resume");
                AppDriver.Shot("stopped", app.Window);
                app.Click("fd.automation.resume");
                AppDriver.Until("resumed", () => !app.Shows("fd.automation.resume"), 15);
            });
            var order = (await AppDriver.Api(HttpMethod.Get, "/api/automations/" + id)).GetProperty("queue").EnumerateArray().Select(q => q.GetProperty("number").GetInt32()).ToArray();
            Assert.Equal([302, 303, 301], order);
            Guard(app, () =>
            {
                app.Click("fd.automation.delete");
                Named(app, "Delete “Night shift”?");
                AppDriver.Shot("delete", app.Window);
                Press(app, "PrimaryButton");
                AppDriver.Until("the page closed", () => !app.Shows("fd.automation.page"), 15);
            });
            app.Quit();
        }
        finally { app.Dispose(); }
    }

    private static void SeedNights(string id)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(Report)!);
        File.WriteAllBytes(Report, Pdf("Fix report of issue 212"));
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        using var db = new Seed(Path.Combine(AppDriver.Home, "data"));
        db.Run("UPDATE automations SET enabled = 1 WHERE id = ?1", id);
        foreach (var (n, title, tried) in new[] { (301, "The cart forgets its discount", 0), (302, "Search returns archived items", 1), (303, "The footer covers the last row on a small window", 0) })
            db.Run("INSERT INTO automation_queue VALUES (?1, 'prj_shop', 'web-shop', ?2, ?3, ?4, ?5, 'queued', ?6, ?7)", id, n, title, $"https://github.com/example/web-shop/issues/{n}", n - 300, tried, now);
        void Night(string run, long hours, string reason, int manual) => db.Run("INSERT INTO automation_runs VALUES (?1, ?2, ?3, ?4, 'done', ?5, ?6, 3.4, 1)", run, id, now - hours * 3_600_000, now - hours * 3_600_000 + 7_200_000, reason, manual);
        Night("arun_1", 8, "queue_empty", 0);
        Night("arun_0", 32, "budget", 1);
        void Item(string run, int n, string title, string status, string? report, string? pr, string summary, string log) => db.Run(
            "INSERT INTO automation_run_items (id, run_id, automation_id, project_id, project_name, number, title, url, status, tries, started_at, ended_at, duration_ms, cost_usd, pr_url, report_path, summary_json, log) VALUES (?1, ?2, ?3, 'prj_shop', 'web-shop', ?4, ?5, ?6, ?7, 2, ?8, ?8, 1320000, 1.25, NULLIF(?9, ''), NULLIF(?10, ''), ?11, ?12)",
            "aitem_" + n, run, id, n, title, $"https://github.com/example/web-shop/issues/{n}", status, now - 25_000_000, pr ?? "", report ?? "", summary, log);
        static string Summary(string status, string blocked = "") => JsonSerializer.Serialize(new { status, cause = "c", changes = Array.Empty<string>(), tests = new { command = "npm test", passed = 312, failed = 0, total = 312, notes = "" }, risk = "low", risk_notes = "", flow = Array.Empty<string>(), blocked_reason = blocked, preview_url = "", pr_title = "t" });
        Item("arun_1", 212, "Usage ring shows 0%", "fixed", Report, "https://github.com/example/web-shop/pull/231", Summary("fixed"), "Try 1 of 2.\nTests passed.");
        Item("arun_1", 213, "Checkout fails with an empty address", "failed", null, null, Summary("failed"), "Try 2 of 2.\nThe test of the address still fails");
        Item("arun_1", 214, "Rename the shop", "blocked", null, null, Summary("blocked", "Which name?"), "");
        Item("arun_0", 198, "Prices are rounded twice", "fixed", null, null, Summary("fixed"), "");
        db.Run("UPDATE automation_run_items SET reviewed = 1 WHERE number = 198");
    }

    /// <summary>Text at 150 percent, then a contrast theme: a night, its settings, the form of a task, the browser and its settings.</summary>
    [UiFact]
    public async Task The_pages_hold_with_large_text_and_a_contrast_theme()
    {
        var id = "";
        var first = await StartAsync();
        Guard(first, () =>
        {
            first.SetAdvanced(true);
            first.CloseSettings();
            first.Click("fd.automations.new");
            first.Click("fd.automations.template.nightly_issue_fixer");
            first.Find("fd.automation.page");
        });
        id = (await AppDriver.Api(HttpMethod.Get, "/api/automations")).GetProperty("automations")[0].GetProperty("id").GetString()!;
        EndDaemon(first);
        SeedNights(id);
        SightUiTest.Each((app, name) => Guard(app, () =>
        {
            app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
            AppDriver.Until("the row", () => app.Shows("fd.automation." + id), 60);
            app.Click("fd.automation." + id);
            app.Find("fd.automation.item.212");
            AppDriver.Shot(name + "-overview", app.Window);
            app.Click("fd.automation.tab.settings");
            app.Find("fd.automation.field.name");
            AppDriver.Shot(name + "-automation-settings", app.Window);
            app.Click("thr_main");
            app.Click("fd.panel.newTab");
            app.Click("fd.panel.launcher.browser");
            app.Find("fd.browser.address").AsTextBox().Text = "localhost:9";
            app.Find("fd.browser.address").Focus();
            Keyboard.Type(VirtualKeyShort.ENTER);
            app.Find("fd.browser.failure.reload");
            AppDriver.Shot(name + "-browser", app.Window);
            app.OpenSettings("browser-and-devices");
            AppDriver.Shot(name + "-browser-settings", app.Window);
            app.OpenSettings("automations");
            app.Click("fd.settings.schedules.new");
            app.Find("fd.schedule.sheet");
            AppDriver.Shot(name + "-schedule", app.Window);
            Named(app, "Cancel").AsButton().Invoke();
            Thread.Sleep(500);
            app.CloseSettings();
        }));
    }

    [UiFact]
    public async Task Scheduled_tasks_and_their_form()
    {
        using var app = await StartAsync();
        Guard(app, () =>
        {
            app.SetAdvanced(true);
            app.OpenSettings("automations");
            app.Click("fd.settings.schedules.new");
            app.Find("fd.schedule.sheet");
            app.Find("fd.schedule.name");
            AppDriver.Shot("schedule-new", app.Window);
            app.Click("fd.schedule.save");
            Named(app, "Add a title, prompt, project, and model.");
            AppDriver.ShotHere("schedule-incomplete", app.Window);
            Press(app, "CloseButton");
            Thread.Sleep(500);
            app.Find("fd.schedule.name").AsTextBox().Text = "Check for new issues";
            app.Reach("fd.schedule.prompt").AsTextBox().Text = "Read the issues and sum them up.";
            app.Reach("fd.schedule.day.0").AsButton().Invoke();
            app.Reach("fd.schedule.day.6").AsButton().Invoke();
            Assert.NotEqual("selected", app.Reach("fd.schedule.day.0").Properties.ItemStatus.ValueOrDefault);
            AppDriver.Shot("schedule-days", app.Window);
            app.Click("fd.schedule.save");
            AppDriver.Until("the task", () => app.Window.FindFirstDescendant(c => c.ByName("Enable Check for new issues")) is not null, 20);
        });
        var task = (await AppDriver.Api(HttpMethod.Get, "/api/schedules"))[0];
        var id = task.GetProperty("id").GetString()!;
        var options = await AppDriver.Api(HttpMethod.Get, $"/api/kv/schedule.{id}.options");
        Assert.Equal("[1,2,3,4,5]", options.GetProperty("weekdays").GetRawText().Replace(" ", ""));
        Guard(app, () =>
        {
            app.Click("fd.settings.schedule.more." + id);
            Thread.Sleep(400);
            AppDriver.ShotHere("schedule-menu", app.Window);
            Menu(app, "Edit");
            app.Find("fd.schedule.sheet");
            Named(app, "On webhook").AsButton().Invoke();
            app.Reach("fd.schedule.url");
            app.Reach("fd.schedule.addFilter").AsButton().Invoke();
            app.Reach("fd.schedule.filter.0.path").AsTextBox().Text = "body.action";
            app.Reach("fd.schedule.filter.0.value").AsTextBox().Text = "opened";
            AppDriver.Shot("schedule-webhook", app.Window);
            app.Reach("fd.schedule.generate").AsButton().Invoke();
            AppDriver.Until("the secret", () => app.Window.FindFirstDescendant("fd.schedule.secret") is not null, 15);
            app.Reach("fd.schedule.typedSecret");
            AppDriver.Shot("schedule-signature", app.Window);
            app.Click("fd.schedule.save");
            AppDriver.Until("the form closed", () => !app.Shows("fd.schedule.sheet"), 20);
        });
        // Two requests: one without its signature, which is refused.
        var token = (await AppDriver.Api(HttpMethod.Get, "/api/schedules"))[0].GetProperty("webhook_token").GetString();
        using (var sidecar = JsonDocument.Parse(await File.ReadAllTextAsync(Path.Combine(AppDriver.Data, "daemon.json"))))
        using (var http = new HttpClient(new HttpClientHandler { UseProxy = false }))
        {
            // The daemon of this test asks its own key of every request from this PC, those of a webhook too.
            http.DefaultRequestHeaders.Authorization = new("Bearer", (await File.ReadAllTextAsync(Path.Combine(AppDriver.Data, "api-token"))).Trim());
            using var said = await http.PostAsync($"http://127.0.0.1:{sidecar.RootElement.GetProperty("port").GetInt32()}/api/hooks/{token}", new StringContent("{\"action\":\"opened\"}", Encoding.UTF8, "application/json"));
            Assert.Equal(System.Net.HttpStatusCode.Unauthorized, said.StatusCode);
        }
        Guard(app, () =>
        {
            AppDriver.Until("the row says webhook", () => app.Window.FindAllDescendants().Any(e => e.Properties.Name.ValueOrDefault?.StartsWith("On webhook · Listening", StringComparison.Ordinal) == true), 20);
            app.Click("fd.settings.schedule.more." + id);
            Menu(app, "Deliveries");
            app.Find("fd.schedule.deliveries");
            var row = AppDriver.Until("the request", () => app.Window.FindAllDescendants().FirstOrDefault(e => e.Properties.AutomationId.ValueOrDefault?.StartsWith("fd.schedule.delivery.", StringComparison.Ordinal) == true), 15);
            Assert.StartsWith("Bad signature, POST", row.Name);
            AppDriver.Shot("deliveries", app.Window);
            row.AsButton().Invoke();
            Named(app, "Body");
            AppDriver.Shot("delivery", app.Window);
            app.Click("fd.schedule.deliveries.close");
            app.CloseSettings();
            Both(app, "schedules", () => app.OpenSettings("automations"));
            app.Click("fd.settings.schedule.more." + id);
            Menu(app, "Delete");
            Named(app, "Delete \"Check for new issues\"?");
            AppDriver.ShotHere("schedule-delete", app.Window);
            Press(app, "PrimaryButton");
            app.Text("No scheduled tasks");
            app.CloseSettings();
        });
        app.Quit();
    }

    [UiFact]
    public async Task Workflows_run_ask_and_are_written()
    {
        using var app = await StartAsync();
        await AppDriver.Api(HttpMethod.Put, "/api/labs/workflows/definitions/release.json", new
        {
            content = """{"name":"Release","steps":[{"kind":"note","text":"Read the version"},{"kind":"question","title":"Publish 1.4?","kind_of_question":"approval","choices":["Yes","No"]},{"kind":"note","text":"Done"}]}""",
        });
        Guard(app, () =>
        {
            app.SetAdvanced(true);
            app.CloseSettings();
            void Go()
            {
                AppDriver.ToFront(app.Window);
                AppDriver.Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_K);
                app.Find("fd.palette.search").AsTextBox().Text = "workflows";
                Thread.Sleep(500);
                app.Click("fd.palette.workflows");
                app.Find("fd.workflows");
            }
            void Switch()
            {
                app.OpenSettings("about");
                AppDriver.Until("the switch of the workflows", () => app.Window.FindFirstDescendant(c => c.ByClassName("ToggleSwitch").And(c.ByName("Workflows")))).AsToggleButton().Toggle();
                app.CloseSettings();
            }
            // The palette names the page once it is on.
            Switch();
            Go();
            app.Text("No workflow runs yet");
            Switch();
            app.Text("Workflows are off");
            AppDriver.Shot("workflows-off", app.Window);
            Switch();
            app.Text("No workflow runs yet");

            app.Find("fd.workflows.view").Patterns.Value.Pattern.SetValue("Definitions");
            app.Click("fd.workflows.file.release.json");
            app.Text("Has not run yet.");
            var editor = app.Find("fd.workflows.editor").AsTextBox();
            editor.Text = editor.Text.Replace("1.4", "1.5");
            app.Find("fd.workflows.unsaved");
            AppDriver.Shot("workflows-editor", app.Window);
            app.Click("fd.workflows.newFile");
            Named(app, "Leave without saving? Your changes to this file are lost.");
            Press(app, "CloseButton");
            Thread.Sleep(400);
            app.Click("fd.workflows.save");
            AppDriver.Until("saved", () => !app.Shows("fd.workflows.unsaved") && app.Shows("fd.workflows.status"), 15);
            app.Click("fd.workflows.run");
            app.Text("1 run");
            app.Click("fd.workflows.run");
            app.Text("2 runs");
            Both(app, "workflows-definitions");

            app.Find("fd.workflows.view").Patterns.Value.Pattern.SetValue("Questions");
            app.Text("Publish 1.5?");
            Both(app, "workflows-questions");
            // The keys: a reason, then the answer of the first one.
            app.Find("fd.workflows.view");
            FocusPage(app);
            Keyboard.Type(VirtualKeyShort.KEY_R);
            Thread.Sleep(300);
            Keyboard.Type("ready");
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            Thread.Sleep(300);
            Keyboard.Type(VirtualKeyShort.KEY_1);
            app.Text("Answered Yes");
            Keyboard.Type(VirtualKeyShort.KEY_O);
            app.Find("fd.workflows.backToQuestion");
            AppDriver.Shot("workflows-from-question", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            AppDriver.Until("back to the question", () => !app.Shows("fd.workflows.backToQuestion"), 10);
            app.Find("fd.workflows.view").Patterns.Value.Pattern.SetValue("Runs");
            app.Text("Status Completed");
            app.Window.FindAllDescendants(c => c.ByAutomationId("fd.workflows.open")).Last().AsButton().Invoke();
            Thread.Sleep(500);
            Both(app, "workflows-runs");
            app.Find("fd.workflows.scope").Patterns.Value.Pattern.SetValue("Needs you");
            AppDriver.Until("one run", () => app.Window.FindAllDescendants(c => c.ByAutomationId("fd.workflows.own")).Length == 1, 10);
            app.Click("fd.workflows.own");
            app.Find("fd.workflows.backToList");
            AppDriver.Shot("workflows-one", app.Window);
            app.Click("fd.workflows.skip");
            app.Text("Status Completed");
        });
        app.Quit();
    }

    /// <summary>The keyboard on the page, not in a field.</summary>
    private static void FocusPage(AppDriver app)
    {
        app.Find("fd.workflows").Focus();
        Thread.Sleep(200);
    }
}
