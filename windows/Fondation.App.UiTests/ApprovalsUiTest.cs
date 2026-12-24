using System.Diagnostics;
using System.Text.Json;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>
/// The requests of an agent on a real fondationd, whose scripted agent ("replay") really waits for the answers:
/// approvals, questions, forms, plans, secrets, reports, and those of the sub-agents. Pictures in light and dark.
/// </summary>
public sealed class ApprovalsUiTest(ITestOutputHelper output)
{
    private const string Ask = "thr_ask", Form = "thr_form", Cards = "thr_cards", Parent = "thr_parent", Child = "thr_child", Child2 = "thr_child2";
    private static readonly string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "web-shop");

    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss} {text}");

    private static Task Send(string thread, string text) => AppDriver.SendTurn(thread, text);

    private static async Task PrepareAsync()
    {
        Environment.SetEnvironmentVariable("FONDATION_ENABLE_REPLAY", "1");
        AppDriver.Patience = 20;
        AppDriver.StartFresh();
        Directory.CreateDirectory(Folder);
        using (var app = new AppDriver())
        {
            AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
            app.Text("No projects yet");
            await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_shop", name = "web-shop", root_path = Folder });
            foreach (var (id, title) in new[] { (Ask, "Push the cart"), (Form, "Choose the platforms"), (Cards, "Other requests"), (Parent, "Coordinate the release") }) await AppDriver.CreateThread(id, "prj_shop", title, "replay");
            foreach (var (id, title) in new[] { (Child, "[tester] Run the suite"), (Child2, "Fix the login tests") })
            {
                await AppDriver.Dispatch(new
                {
                    type = "create_thread", thread_id = id, project_id = "prj_shop", title, provider_instance_id = "replay", model_id = (string?)null, runtime_mode = "auto", interaction_mode = "default",
                    use_worktree = false, base_branch = (string?)null, parent_thread_id = Parent, link_origin = "subagent",
                });
            }
            app.Quit();
        }
        AppDriver.Until("the end of the daemon", () => Process.GetProcessesByName("fondationd").Length + Process.GetProcessesByName("fondationd-launcher").Length == 0, 15);
        using var seed = new Seed(AppDriver.Data);
        SeedCards(seed);
    }

    private static void SeedCards(Seed seed)
    {
        var at = DateTimeOffset.UtcNow.AddMinutes(-20).ToUnixTimeMilliseconds();
        long Next() => at += 4_000;
        seed.Add(Cards, "r1", Next(), new { type = "user_message", text = "Deploy the shop.", attachments = Array.Empty<object>(), is_steer = false });
        seed.Add(Cards, "r1", Next(), new { type = "approval_request", request_id = "old_1", title = "Bash", command = "rm -rf dist\nnpm run build", hook_digest = (string?)null, subagent_name = (string?)null, decision = "approve_session" });
        seed.Add(Cards, "r1", Next(), new { type = "approval_request", request_id = "old_2", title = "Bash", command = "git push --force", decision = new { deny = new { feedback = "no" } } });
        seed.Add(Cards, "r1", Next(), new { type = "approval_request", request_id = "old_3", title = "Edit file", command = (string?)null, decision = new { deny = new { feedback = "timeout" } } });
        seed.Add(Cards, "r1", Next(), new
        {
            type = "user_input_request", request_id = "old_q", prompt = "", options = Array.Empty<string>(), answer = "done", multi_select = false, dismissible = true,
            questions = new object[] { new { id = "color", header = "Color", question = "Which color?", options = new object[] { new { label = "Blue" } } }, new { id = "sizes", header = "", question = "Which sizes?", options = Array.Empty<object>() } },
            answers = new { color = "Blue", sizes = new[] { "S", "L" } },
        });
        seed.Add(Cards, "r1", Next(), new
        {
            type = "proposed_plan", title = "Move the cart to the account", approved = (bool?)null,
            markdown = string.Join('\n', Enumerable.Range(1, 18).Select(i => $"{i}. Step {i} of the plan, with `store_{i}.ts` and a sentence that says what it changes")),
        });
        seed.Add(Cards, "r1", Next(), new { type = "feedback_request", request_id = "fbr_1", prompt = "The file search tool ignores .gitignore.", response = (string?)null });
        seed.Add(Cards, "r1", Next(), new
        {
            type = "secret_request", request_id = "sec_1", label = "Sign in to the registry", reason = "The deployment needs an account of the registry.", url = "https://registry.example.com/keys", status = "pending", answered = false, delivery = "vault",
            fields = new object[] { new { name = "user", label = "User name", placeholder = "you@example.com", secret = false }, new { name = "token", label = "Token", placeholder = "Paste the token", secret = true } },
        });
    }

    private void Guard(AppDriver app, Action run)
    {
        try { run(); }
        catch
        {
            AppDriver.Shot("failure", app.Window);
            foreach (var e in app.Window.FindAllDescendants())
            {
                try { if (e.Properties.AutomationId.ValueOrDefault is { Length: > 0 } id) output.WriteLine($"  {id} | {e.Properties.Name.ValueOrDefault?.ReplaceLineEndings(" ")} | off={e.Properties.IsOffscreen.ValueOrDefault}"); }
                catch (System.Runtime.InteropServices.COMException) { }
            }
            var log = Path.Combine(AppDriver.Home, "app", "app.log");
            if (File.Exists(log)) File.Copy(log, Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath(), "app.log.png"), true);
            throw;
        }
    }

    private static void Both(AppDriver app, string name, Action? back = null)
    {
        foreach (var mode in new[] { "Dark", "Light" })
        {
            app.SetMode(mode);
            back?.Invoke();
            Thread.Sleep(600);
            AppDriver.Shot($"{name}-{mode.ToLowerInvariant()}", app.Window);
        }
    }

    private static void Maximize(AppDriver app) => app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);

    private static bool Says(AppDriver app, string id, string words) => app.Window.FindFirstDescendant(id)?.Name.Contains(words, StringComparison.Ordinal) == true;

    [UiFact]
    public async Task An_approval_and_a_question_are_answered()
    {
        await PrepareAsync();
        using var app = new AppDriver();
        Maximize(app);
        AppDriver.Until("the daemon", () => app.Shows("fd.composer.field") || app.Window.FindFirstDescendant(Ask) is not null, 60);
        await Send(Ask, "/approve");
        Guard(app, () =>
        {
            app.Click(Ask);
            app.MouseClick("fd.panel.hide");
            app.Find("fd.approval.card");
            Both(app, "approval-open");

            // The rarer answers, then the one with a note.
            app.MouseClick("fd.approval.more");
            Thread.Sleep(400);
            AppDriver.ShotHere("approval-menu", app.Window);
            app.Click("fd.approval.verb.DeclineWithNote");
            app.Find("fd.approval.note");
            Keyboard.Type("use the staging branch");
            Thread.Sleep(300);
            AppDriver.ShotHere("approval-note", app.Window);
            Keyboard.Type(VirtualKeyShort.ENTER);
            AppDriver.Until("the gray line of the answer", () => app.Find("fd.approval.decision").Properties.ItemStatus.ValueOrDefault == "decline" && Says(app, "fd.approval.decision", "Declined"));
            Note("declined with a note");
        });
        await Send(Ask, "/approve long");
        Guard(app, () =>
        {
            app.Find("fd.approval.card");
            app.Click("fd.approval.showAll");
            Thread.Sleep(600);
            AppDriver.Shot("approval-long", app.Window);
            app.Click("fd.approval.approve");
            AppDriver.Until("the second answer", () => app.Window.FindAllDescendants(c => c.ByAutomationId("fd.approval.decision")).Any(d => d.Properties.ItemStatus.ValueOrDefault == "approve_once"));
            Note("allowed");
        });

        // A choice by its digit, typed in the empty composer.
        await Send(Ask, "/question");
        Guard(app, () =>
        {
            app.Find("fd.question.card");
            Both(app, "question-single");
            app.Click("fd.question.fold");
            Thread.Sleep(300);
            AppDriver.Shot("question-folded", app.Window);
            app.Click("fd.question.fold");
            app.Find("fd.composer.field").Focus();
            Keyboard.Type(VirtualKeyShort.KEY_2);
            AppDriver.Until("the question answered", () => !app.Shows("fd.question.card"));
            Assert.Equal("", app.Find("fd.composer.field").AsTextBox().Text.Trim());
            app.Text("Answered questions · Quel transport privilégier sur réseau mobile ?, WebSocket binaire zstd");
            Note("answered by a digit");
        });
        await Send(Ask, "/question multi");
        Guard(app, () =>
        {
            app.Find("fd.question.card");
            Assert.False(app.Find("fd.composer.send").IsEnabled);
            Keyboard.Type(VirtualKeyShort.KEY_1);
            Keyboard.Type(VirtualKeyShort.KEY_3);
            AppDriver.Until("two boxes checked", () => app.Window.FindAllDescendants(c => c.ByAutomationId("fd.question.option")).Count(o => o.Properties.ItemStatus.ValueOrDefault == "checked") == 2);
            AppDriver.Shot("question-several", app.Window);
            app.Click("fd.composer.send");
            AppDriver.Until("the answer", () => !app.Shows("fd.question.card"));
            app.Text("Answered questions · Quelles plateformes livrer dans cette version ?, iOS, Web");
            Note("checked and submitted");
        });
        app.Quit();
    }

    [UiFact]
    public async Task A_form_is_filled_with_the_keyboard()
    {
        await PrepareAsync();
        using var app = new AppDriver();
        Maximize(app);
        AppDriver.Until("the threads", () => app.Window.FindFirstDescendant(Form) is not null, 60);
        await Send(Form, "/question form");
        Guard(app, () =>
        {
            app.Click(Form);
            app.MouseClick("fd.panel.hide");
            app.Find("fd.question.section");
            Both(app, "form-open");
            app.Find("fd.composer.field").Focus();
            Assert.False(app.Find("fd.question.submit").IsEnabled);
            var sections = app.Window.FindAllDescendants(c => c.ByAutomationId("fd.question.section")).Length;
            for (var i = 0; i < sections; i++)
            {
                Keyboard.Type(VirtualKeyShort.KEY_1);
                // The first question wants two answers at least.
                if (i == 0) Keyboard.Type(VirtualKeyShort.KEY_2);
                Thread.Sleep(250);
                AppDriver.ShotHere($"form-step-{i + 1}", app.Window);
                // A question with several answers stays until Tab.
                if (app.Window.FindAllDescendants(c => c.ByAutomationId("fd.question.section"))[i].Properties.ItemStatus.ValueOrDefault == "selected") Keyboard.Type(VirtualKeyShort.TAB);
                Thread.Sleep(150);
            }
            if (!app.Find("fd.question.submit").IsEnabled)
            {
                foreach (var other in app.Window.FindAllDescendants(c => c.ByAutomationId("fd.question.other"))) Note($"free answer {other.Name}: {other.AsTextBox().Text}");
            }
            AppDriver.Shot("form-filled", app.Window);
            AppDriver.Until("the form complete", () => app.Find("fd.question.submit").IsEnabled, 10);
            app.Click("fd.question.submit");
            AppDriver.Until("the form gone", () => !app.Shows("fd.question.card"));
            app.Find("fd.question.summary");
            AppDriver.Shot("form-answered", app.Window);
        });
        app.Quit();
    }

    [UiFact]
    public async Task Plans_secrets_reports_and_the_sub_agents()
    {
        await PrepareAsync();
        using var app = new AppDriver();
        Maximize(app);
        AppDriver.Until("the threads", () => app.Window.FindFirstDescendant(Cards) is not null, 60);
        await Send(Child, "/approve");
        await Send(Child2, "/question");
        Guard(app, () =>
        {
            app.Click(Cards);
            app.MouseClick("fd.panel.hide");
            app.Find("fd.secret.card");
            Thread.Sleep(800);
            Both(app, "cards-end");
            foreach (var part in new[] { 50.0, 0 })
            {
                app.ScrollTo("fd.thread.scroll", part);
                Thread.Sleep(500);
                AppDriver.Shot($"cards-{part}", app.Window);
            }
            app.ScrollTo("fd.thread.scroll", 100);

            AppDriver.Shot("feedback-open", app.Window);
            Assert.True(app.Find("fd.feedback.decline").IsEnabled);

            // Both fields, or nothing leaves.
            var save = app.Find("secretRequestSave");
            Assert.False(save.IsEnabled);
            app.Find("secretField_user").AsTextBox().Text = "me@example.com";
            app.Find("secretField_token").Focus();
            Keyboard.Type("a-fake-token");
            AppDriver.Until("Save securely", () => app.Find("secretRequestSave").IsEnabled);
            AppDriver.Shot("secret-filled", app.Window);

            app.Click("fd.plan.expand");
            Thread.Sleep(400);
            app.ScrollTo("fd.thread.scroll", 45);
            Thread.Sleep(500);
            AppDriver.Shot("plan-open", app.Window);
            app.ScrollTo("fd.thread.scroll", 100);
            app.Click("fd.plan.expand");
            app.Click("fd.plan.actions");
            Thread.Sleep(400);
            AppDriver.ShotHere("plan-menu", app.Window);
            AppDriver.Until("Save to workspace", () => app.Window.FindFirstDescendant(c => c.ByName("Save to workspace"))).AsMenuItem().Invoke();
            var write = AppDriver.Until("the dialog", () => app.Window.FindFirstDescendant(c => c.ByName("Save").And(c.ByControlType(FlaUI.Core.Definitions.ControlType.Button))));
            Thread.Sleep(500);
            AppDriver.ShotHere("plan-save", app.Window);
            write.AsButton().Invoke();
            AppDriver.Until("the plan in the project", () => Directory.EnumerateFiles(Folder, "*.md", SearchOption.AllDirectories).Any(f => File.ReadAllText(f).Contains("Step 18 of the plan")), 20);
            Note("the plan saved");
        });
        bool On(string id) => app.Window.FindAllDescendants(c => c.ByAutomationId(id)).Any(e => !e.Properties.IsOffscreen.ValueOrDefault);
        await Send(Cards, "/feedbackrequest /todo");
        Guard(app, () =>
        {
            app.ScrollTo("fd.thread.scroll", 100);
            Thread.Sleep(1500);
            app.ScrollTo("fd.thread.scroll", 100);
            // An earlier card of the same kind may be kept out of the screen.
            AppDriver.Until("the report", () => On("fd.feedback.card"));
            AppDriver.Until("the steps", () => On("fd.plan.card"));
            Thread.Sleep(1500);
            Both(app, "feedback-and-steps");
            // The run ended without an answer: the daemon closes the request.
            AppDriver.Until("the report closed", () => app.Window.FindAllDescendants(c => c.ByAutomationId("fd.feedback.status")).Any(t => t.Name == "Not sent"));

            // What the sub-agents ask, above the composer of their parent.
            app.Click(Parent);
            app.Find("fd.child.approval");
            app.Find("fd.child.question");
            Both(app, "children");
            app.Find("fd.child.approval").FindFirstDescendant("fd.approval.approve")!.AsButton().Invoke();
            AppDriver.Until("the approval of the sub-agent gone", () => app.Window.FindFirstDescendant("fd.child.approval") is null);
            app.Find("fd.child.question.field").AsTextBox().Text = "Edge first";
            app.Click("fd.child.question.send");
            AppDriver.Until("the question of the sub-agent gone", () => app.Window.FindFirstDescendant("fd.child.question") is null);
            Note("sub-agents answered");
        });
        var page = await AppDriver.Api(HttpMethod.Get, "/api/threads/" + Child2);
        Assert.Contains("Edge first", JsonSerializer.Serialize(page));
        app.Quit();
    }
}
