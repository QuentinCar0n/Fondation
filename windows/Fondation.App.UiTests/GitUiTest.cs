using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Nodes;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>
/// Pull requests, issues, changes and conflicts against a real fondationd, real repositories of git and a gh that
/// answers from a file (<see cref="FakeGh"/>). Pictures in light and dark.
/// </summary>
public sealed partial class GitUiTest(ITestOutputHelper output)
{
    private const VirtualKeyShort Ctrl = VirtualKeyShort.CONTROL, Enter = VirtualKeyShort.ENTER;
    private static readonly string Code = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "code");
    private static readonly string Shop = Path.Combine(Code, "web-shop");

    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss} {text}");

    private async Task Run(string name, Func<AppDriver, Task> steps)
    {
        AppDriver.StartFresh();
        FakeClaude.Install();
        FakeGh.Install(FakeGh.State());
        Repositories();
        using var app = new AppDriver();
        try
        {
            await Start(app);
            await steps(app);
        }
        catch (Exception why)
        {
            output.WriteLine(why.ToString());
            // Without its window there is no picture: the app is gone, and the reason is above.
            try { AppDriver.Shot(name + "-failure", app.Window); } catch (Exception) { }
            output.WriteLine(FakeGh.Calls);
            throw;
        }
        app.Quit();
    }

    // The machine

    private static string Git(string folder, params string[] arguments)
    {
        using var p = Process.Start(new ProcessStartInfo("git", arguments) { WorkingDirectory = folder, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true })!;
        var said = p.StandardOutput.ReadToEnd() + p.StandardError.ReadToEnd();
        p.WaitForExit();
        return said;
    }

    private static void Write(string folder, string file, string text)
    {
        var path = Path.Combine(folder, file.Replace('/', Path.DirectorySeparatorChar));
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, text.ReplaceLineEndings("\n"));
    }

    private static void Repositories()
    {
        if (Directory.Exists(Code)) foreach (var f in Directory.GetFiles(Code, "*", SearchOption.AllDirectories)) File.SetAttributes(f, FileAttributes.Normal);
        if (Directory.Exists(Code)) Directory.Delete(Code, true);
        foreach (var name in new[] { "web-shop", "api-server" })
        {
            var (folder, far) = (Path.Combine(Code, name), Path.Combine(Code, "remotes", name + ".git"));
            Directory.CreateDirectory(folder);
            Directory.CreateDirectory(far);
            Git(far, "init", "--bare", "-b", "main");
            Git(folder, "init", "-b", "main");
            foreach (var (key, value) in new[] { ("user.name", "Test"), ("user.email", "test@example.com"), ("core.autocrlf", "false"), ("commit.gpgsign", "false") }) Git(folder, "config", key, value);
            Write(folder, "src/checkout.ts", "export async function submit(form) {\n  const result = await charge(form.card);\n  if (!result.ok) {\n    form.reset();\n    return result.reason;\n  }\n  return null;\n}\n");
            Write(folder, "src/prices.ts", "export const tax = 0.2;\n");
            Write(folder, "tests/checkout.test.ts", "test(\"a refused card\", () => {});\n");
            Write(folder, "README.md", $"# {name}\n");
            Git(folder, "add", ".");
            Git(folder, "commit", "-m", "First version");
            Git(folder, "remote", "add", "origin", far);
            Git(folder, "push", "-u", "origin", "main");
        }
        Git(Shop, "switch", "-c", "fix-address");
        Write(Shop, "src/draft.ts", "export class Draft {\n  address = \"\";\n}\n");
        Git(Shop, "add", ".");
        Git(Shop, "commit", "-m", "Keep a draft of the form");
        Git(Shop, "push", "-u", "origin", "fix-address");
        Write(Shop, "src/checkout.ts", "export async function submit(form, draft) {\n  draft.save(form.address);\n  const result = await charge(form.card);\n  if (!result.ok) {\n    form.card = \"\";\n    return result.reason;\n  }\n  return null;\n}\n");
        Write(Shop, "tests/checkout.test.ts", "test(\"a refused card\", () => {\n  expect(form.address).toBe(\"1 Main Street\");\n});\n");
        Write(Shop, "src/notes/new.ts", "export const note = \"new\";\n");
    }

    private static async Task Start(AppDriver app)
    {
        AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
        app.Find("fd.sidebar.addProject");
        foreach (var (id, name) in new[] { ("prj_1", "web-shop"), ("prj_2", "api-server") }) await AppDriver.Dispatch(new { type = "create_project", project_id = id, name, root_path = Path.Combine(Code, name) });
        await AppDriver.CreateThread("thr_shop", "prj_1", "Keep the address of the form", "claude-default");
        app.Window.Patterns.Window.Pattern.SetWindowVisualState(WindowVisualState.Maximized);
        app.SetAdvanced(true);
        app.CloseSettings();
        app.SetMode("Dark");
        AppDriver.ToFront(app.Window);
        app.Click("thr_shop");
        AppDriver.Until("the thread", () => app.Find("thr_shop").ItemStatus == "selected");
    }

    // Small gestures

    private static AutomationElement Desktop(AppDriver app) => app.Window.Automation.GetDesktop();

    /// <summary>In the window, or in a menu or a panel that Windows gives a window of its own.</summary>
    private static AutomationElement Any(AppDriver app, string id, int seconds = 20) => AppDriver.Until("the element " + id, () => app.Window.FindFirstDescendant(id) ?? Desktop(app).FindFirstDescendant(id), seconds);

    private static void Press(AppDriver app, string id)
    {
        var e = Any(app, id);
        if (e.Patterns.Invoke.IsSupported) e.Patterns.Invoke.Pattern.Invoke(); else if (e.Patterns.Toggle.IsSupported) e.Patterns.Toggle.Pattern.Toggle(); else e.Click();
        Thread.Sleep(250);
    }

    private static void Choose(AppDriver app, string button, params string[] items)
    {
        Press(app, button);
        foreach (var name in items)
        {
            var item = AppDriver.Until("the menu item " + name, () => Desktop(app).FindFirstDescendant(c => c.ByName(name).And(c.ByControlType(ControlType.MenuItem))) ?? app.Window.FindFirstDescendant(c => c.ByName(name).And(c.ByControlType(ControlType.MenuItem))), 20);
            if (item.Patterns.ExpandCollapse.IsSupported) item.Patterns.ExpandCollapse.Pattern.Expand(); else if (item.Patterns.Toggle.IsSupported) item.Patterns.Toggle.Pattern.Toggle(); else item.Patterns.Invoke.Pattern.Invoke();
            Thread.Sleep(350);
        }
    }

    private static void Type(AppDriver app, string id, string text)
    {
        var box = Any(app, id);
        box.Focus();
        Thread.Sleep(100);
        box.AsTextBox().Text = text;
        Thread.Sleep(200);
    }

    /// <summary>The button of a dialog of WinUI.</summary>
    private static void Answer(AppDriver app, string title, string button)
    {
        AppDriver.Until("the question " + title, () => app.Window.FindFirstDescendant(c => c.ByName(title)), 30);
        Thread.Sleep(300);
        AppDriver.Until("the button " + button, () => app.Window.FindAllDescendants(c => c.ByName(button).And(c.ByControlType(ControlType.Button))).LastOrDefault(b => b.AutomationId is "PrimaryButton" or "SecondaryButton" or "CloseButton"), 20).AsButton().Invoke();
        Thread.Sleep(400);
    }

    private static void Says(AppDriver app, string text, int seconds = 40) => AppDriver.Until("the words " + text, () => app.Window.FindFirstDescendant(c => c.ByName(text)), seconds);
    private static void Banner(AppDriver app, string text) => AppDriver.Until("the banner " + text, () => app.Window.FindFirstDescendant("fd.forge.banner") is { } b && b.Name == text, 40);
    private static bool Gone(AppDriver app, string id) => app.Window.FindFirstDescendant(id) is null;
    private static void Escape() => AppDriver.Keys(VirtualKeyShort.ESCAPE);

    private static string[] Rows(AppDriver app, string list) => [.. app.Find(list).FindAllDescendants().Select(e => e.Properties.AutomationId.ValueOrDefault ?? "").Where(i => i.Contains(".row."))];

    private void Both(AppDriver app, string name)
    {
        AppDriver.Shot(name + "-dark", app.Window);
        Note(name);
    }

    // Pull requests

    [UiFact]
    public Task Pull_requests_are_found_filtered_and_closed() => Run("pulls", async app =>
    {
        app.Click("fd.sidebar.activity");
        app.Find("fd.pulls.row.prj_1#101");
        var first = Rows(app, "fd.pulls.list");
        // Ready first: approved, then those that wait, the draft and the changes asked for at the end.
        Assert.Equal("fd.pulls.row.prj_1#102", first[0]);
        Both(app, "pulls-01-list");

        // The rest comes when the end is near.
        for (var i = 0; i < 12 && Rows(app, "fd.pulls.list").Length < 40; i++) { app.Find("fd.pulls.list").Focus(); for (var k = 0; k < 10; k++) Keyboard.Type(VirtualKeyShort.DOWN); Thread.Sleep(700); }
        AppDriver.Until("the next page", () => Rows(app, "fd.pulls.list").Length >= 40, 30);
        app.Find("fd.pulls.scope");
        AppDriver.Shot("pulls-02-scrolled-dark", app.Window);
        for (var k = 0; k < 60; k++) Keyboard.Type(VirtualKeyShort.UP);
        Note("pages, arrows, the short scope");

        Type(app, "fd.pulls.search", "label:checkout address");
        AppDriver.Until("one row", () => Rows(app, "fd.pulls.list").Length == 1);
        Type(app, "fd.pulls.search", "nothing like this");
        app.Find("fd.list.empty");
        AppDriver.Shot("pulls-03-nothing-dark", app.Window);
        Type(app, "fd.pulls.search", "");
        app.Find("fd.pulls.row.prj_1#101");

        Press(app, "fd.list.filters");
        Thread.Sleep(500);
        AppDriver.Shot("pulls-04-filters-dark", app.Window);
        Escape();
        Choose(app, "fd.list.filters", "State   Open", "Merged");
        app.Find("fd.pulls.row.prj_1#106");
        Assert.Equal("On", Any(app, "fd.list.filters").ItemStatus);
        Choose(app, "fd.list.views", "Save current view…");
        Type(app, "fd.ask.field", "Merged ones");
        Answer(app, "Save current view", "Save");
        Choose(app, "fd.list.filters", "Clear filters");
        app.Find("fd.pulls.row.prj_1#101");
        Choose(app, "fd.list.views", "Merged ones");
        app.Find("fd.pulls.row.prj_1#106");
        Choose(app, "fd.list.filters", "Clear filters");
        Choose(app, "fd.list.sort", "Newest shown");
        AppDriver.Until("the newest first", () => Rows(app, "fd.pulls.list").FirstOrDefault() == "fd.pulls.row.prj_2#201");
        Note("filters, views, sort");

        // Under the pointer a row has its actions.
        Type(app, "fd.pulls.search", "Small change number 3");
        var row = app.Find("fd.pulls.row.prj_1#34");
        AppDriver.MoveMouse(new(row.BoundingRectangle.Left + 300, row.BoundingRectangle.Top + 20));
        Thread.Sleep(600);
        AppDriver.ShotHere("pulls-05-hover-dark", app.Window);
        AppDriver.Until("the button Close", () => row.FindFirstDescendant(c => c.ByName("Close #34"))).AsButton().Invoke();
        Answer(app, "Close #34?", "Close #34");
        Banner(app, "Closed #34");
        Assert.Equal("CLOSED", FakeGh.Item("prs", 34)["state"]!.GetValue<string>());

        // Close, held and moved over the rows below: all of them.
        AppDriver.Until("the row is gone", () => Gone(app, "fd.pulls.row.prj_1#34"));
        var from = app.Find("fd.pulls.row.prj_1#33");
        AppDriver.MoveMouse(new(from.BoundingRectangle.Left + 300, from.BoundingRectangle.Top + 20));
        Thread.Sleep(600);
        var close = AppDriver.Until("the button Close", () => from.FindFirstDescendant(c => c.ByName("Close #33")));
        var to = app.Find("fd.pulls.row.prj_1#31").BoundingRectangle;
        AppDriver.DragTo(close.GetClickablePoint(), new(close.GetClickablePoint().X, to.Top + to.Height / 2));
        Banner(app, "Closed #33, #32, #31");
        Note("quick actions and the sweep");

        // A host that does not answer: the list stays.
        Type(app, "fd.pulls.search", "");
        FakeGh.Set("fail", new JsonObject { ["pr list"] = "HTTP 502: Bad gateway" });
        AppDriver.Until("the list is an old one", () =>
        {
            // A list that is being read is not asked again.
            Press(app, "fd.pulls.refresh");
            Thread.Sleep(1500);
            return app.Window.FindAllDescendants(c => c.ByControlType(ControlType.Text)).Any(t => t.Name.StartsWith("Showing the last list.", StringComparison.Ordinal));
        });
        await Task.Delay(300);
        AppDriver.Shot("pulls-06-failed-dark", app.Window);
        FakeGh.Set("fail", null);
        Press(app, "fd.pulls.refresh");
        app.Find("fd.pulls.row.prj_1#101");
        app.SetMode("Light");
        AppDriver.Shot("pulls-01-list-light", app.Window);
        app.Window.Patterns.Window.Pattern.SetWindowVisualState(WindowVisualState.Normal);
        app.Window.Patterns.Transform.Pattern.Resize(900, 700);
        Thread.Sleep(500);
        AppDriver.Shot("pulls-07-narrow-light", app.Window);
        Choose(app, "fd.pulls.more", "Issues");
        app.Find("fd.issues.list");
    });

    [UiFact]
    public Task A_pull_request_is_read_discussed_and_merged() => Run("pull", async app =>
    {
        app.Click("fd.sidebar.activity");
        app.Click("fd.pulls.row.prj_1#101");
        app.Find("fd.pull.mergeability");
        AppDriver.Until("the stack", () => !Gone(app, "fd.pull.stack"));
        Assert.Equal("Open pull request", app.Find("fd.pull.state").Name);
        Both(app, "pull-01-summary");
        foreach (var (button, shot) in new[] { ("fd.pull.checks", "checks"), ("fd.pull.stack", "stack"), ("fd.pull.lines", "lines"), ("fd.pull.more", "more"), ("fd.pull.checkout", "checkout") })
        {
            Press(app, button);
            Thread.Sleep(500);
            AppDriver.Shot("pull-02-" + shot + "-dark", app.Window);
            Escape();
            Thread.Sleep(300);
        }

        // A comment, with a suggestion on the way.
        Type(app, "fd.pull.composer", "Ask @ca");
        app.Window.FindFirstDescendant(c => c.ByName("@carl"))!.AsButton().Invoke();
        AppDriver.Until("the name", () => app.Find("fd.pull.composer").AsTextBox().Text == "Ask @carl ");
        Type(app, "fd.pull.composer", "Ask @carl about it");
        Press(app, "fd.pull.comment");
        Banner(app, "Comment posted");
        Assert.Equal("Ask @carl about it", FakeGh.Item("prs", 101)["comments"]!.AsArray()[^1]!["body"]!.GetValue<string>());
        Choose(app, "fd.pull.commentFilter", "Resolved or dismissed");
        Choose(app, "fd.pull.commentFilter", "Bot comments");

        Press(app, "fd.pull.editTitle");
        Type(app, "fd.pull.title.field", "Checkout keeps the address");
        Press(app, "fd.pull.title.save");
        Banner(app, "Title updated");
        AppDriver.Until("the new title", () => app.Find("fd.pull.title").Name == "Checkout keeps the address");
        Press(app, "fd.pull.editBody");
        Assert.Contains("draft", Any(app, "fd.pull.body.field").AsTextBox().Text);
        Type(app, "fd.pull.body.field", "A shorter text.");
        Press(app, "fd.pull.body.save");
        Banner(app, "Description updated");
        Press(app, "fd.pull.changeLabels");
        AppDriver.Until("the labels", () => Desktop(app).FindFirstDescendant(c => c.ByName("later").And(c.ByControlType(ControlType.CheckBox))) ?? app.Window.FindFirstDescendant(c => c.ByName("later").And(c.ByControlType(ControlType.CheckBox)))).Patterns.Toggle.Pattern.Toggle();
        AppDriver.Shot("pull-03-labels-dark", app.Window);
        Press(app, "fd.labels.ok");
        Banner(app, "Labels updated");
        Press(app, "fd.pull.requestReview");
        Type(app, "fd.pull.reviewer.field", "zoe");
        AppDriver.Shot("pull-04-reviewer-dark", app.Window);
        Press(app, "fd.pull.reviewer.ok");
        Banner(app, "Review requested from zoe");
        Choose(app, "fd.forge.linkThread", "Keep the address of the form");
        AppDriver.Until("the linked thread", () => app.Window.FindFirstDescendant(c => c.ByName("Unlink from this thread, Keep the address of the form")));
        AppDriver.Shot("pull-05-changed-dark", app.Window);
        Note("comment, title, text, labels, reviewers, threads");

        Press(app, "fd.pull.tab.timeline");
        app.Find("fd.pull.timeline");
        Both(app, "pull-06-timeline");
        Press(app, "fd.pull.timeline.order");

        // The merge goes with the head that was on screen: a push in between refuses it.
        FakeGh.Change("prs", 101, p => p["headRefOid"] = "ffffffff00000000");
        Choose(app, "fd.pull.merge", "Rebase and merge");
        Answer(app, "Merge #101?", "Merge now");
        Banner(app, "The pull request changed. Refresh before merging.");
        AppDriver.Shot("pull-07-moved-dark", app.Window);
        Choose(app, "fd.pull.more", "Refresh");
        Thread.Sleep(2500);
        Choose(app, "fd.pull.merge", "Rebase and merge");
        Answer(app, "Merge #101?", "Merge now");
        Banner(app, "Pull request merged");
        AppDriver.Until("merged", () => app.Find("fd.pull.state").Name == "Merged pull request");
        Assert.Contains("pr merge 101 --rebase --match-head-commit ffffffff00000000", FakeGh.Calls);
        Press(app, "fd.pull.tab.summary");
        app.SetMode("Light");
        AppDriver.Shot("pull-08-merged-light", app.Window);
        Press(app, "fd.crumb.back");

        // One in trouble: conflicts, failed checks, workflows that wait.
        app.Click("fd.pulls.row.prj_1#104");
        app.Find("fd.pull.conflicts");
        app.Find("fd.pull.auto");
        AppDriver.Shot("pull-09-trouble-light", app.Window);
        Press(app, "fd.pull.conflicts");
        Banner(app, "Conflict resolution handed to a new thread");
        await Task.CompletedTask;
    });

    [UiFact]
    public Task A_diff_is_reviewed_and_a_guide_is_followed() => Run("code", async app =>
    {
        Guide();
        app.Click("fd.sidebar.activity");
        app.Click("fd.pulls.row.prj_1#101");
        Press(app, "fd.pull.tab.code");
        app.Find("fd.pull.file.src/checkout.ts");
        Says(app, "Conversation on src/checkout.ts line 4");
        Both(app, "code-01-stacked");
        Press(app, "fd.pull.split");
        Thread.Sleep(600);
        AppDriver.Shot("code-02-split-dark", app.Window);
        Press(app, "fd.pull.stacked");

        // A comment on a line starts a review.
        Press(app, "fd.diff.line.src/checkout.ts#0#5");
        Type(app, "fd.pull.draft", "Save it later.");
        AppDriver.Shot("code-03-draft-dark", app.Window);
        Press(app, "fd.pull.draft.add");
        Says(app, "Pending. Sent when you submit the review");
        Press(app, "fd.review.reply");
        Type(app, "fd.review.reply.field", "It is.");
        Press(app, "fd.review.reply.post");
        Banner(app, "Reply posted");
        AppDriver.Shot("code-04-pending-dark", app.Window);
        Choose(app, "fd.pull.options", "Hide test files");
        AppDriver.Until("no test", () => Gone(app, "fd.pull.file.tests/checkout.test.ts"));
        Choose(app, "fd.pull.options", "Show test files");
        Choose(app, "fd.pull.options", "Enable line wrapping");
        AppDriver.Shot("code-05-wrap-dark", app.Window);
        Choose(app, "fd.pull.options", "Disable line wrapping");

        // The review goes with its line comment and the head it started on.
        Press(app, "fd.pull.finish");
        Type(app, "fd.pull.composer", "Two remarks.");
        app.Find("fd.pull.composer.mode");
        AppDriver.Shot("code-06-review-dark", app.Window);
        Press(app, "fd.pull.submitReview");
        Banner(app, "Review submitted");
        Assert.Contains("comments[][line]=5", FakeGh.Calls);
        Assert.Contains("event=COMMENT", FakeGh.Calls);

        // One commit only.
        Press(app, "fd.pull.tab.code");
        Press(app, "fd.pull.scope");
        AppDriver.Shot("code-07-commits-dark", app.Window);
        Escape();
        Press(app, "fd.pull.tab.timeline");
        AppDriver.Until("the commit", () => app.Window.FindFirstDescendant(c => c.ByName("View commit a1b2c3d"))).AsButton().Invoke();
        AppDriver.Until("the diff of the commit", () => app.Window.FindFirstDescendant(c => c.ByName("+ 2 const only = \"this commit\";")));
        AppDriver.Shot("code-08-commit-dark", app.Window);
        Note("the diff");

        Press(app, "fd.pull.tab.guide");
        app.Find("fd.guide.stop.1");
        Thread.Sleep(1200);
        AppDriver.Shot("guide-01-dark", app.Window);
        app.Find("fd.guide").Focus();
        Keyboard.Type(VirtualKeyShort.KEY_J);
        AppDriver.Until("the second stop", () => app.Find("fd.guide.title").Name == "The test");
        AppDriver.Shot("guide-02-last-dark", app.Window);
        app.SetMode("Light");
        Press(app, "fd.guide.previous");
        AppDriver.Shot("guide-01-light", app.Window);
        Press(app, "fd.pull.tab.code");
        AppDriver.Shot("code-01-stacked-light", app.Window);
        Note("the guide");

        // Many files: by pages, from a host that refuses the whole diff.
        Press(app, "fd.crumb.back");
        app.Click("fd.pulls.row.prj_1#107");
        Press(app, "fd.pull.tab.code");
        Press(app, "fd.pull.moreFiles");
        AppDriver.Until("the second page", () => Gone(app, "fd.pull.moreFiles"));
        AppDriver.Shot("code-09-pages-light", app.Window);
        await Task.CompletedTask;
    });

    /// <summary>A guide as the daemon keeps it once an agent wrote it.</summary>
    private static void Guide()
    {
        var folder = Path.Combine(AppDriver.Data, "review-guides");
        Directory.CreateDirectory(folder);
        var head = FakeGh.Item("prs", 101)["headRefOid"]!.GetValue<string>();
        File.WriteAllText(Path.Combine(folder, "prj_1-101.json"), JsonSerializer.Serialize(new
        {
            guide = new
            {
                head_sha = head, generated_at = "2026-03-01T00:00:00Z", model_selection = new { instance_id = "claude-default", model = "test" },
                stops = new object[]
                {
                    new
                    {
                        title = "The form keeps a draft", summary = "The address goes to a **draft** before the card is charged.", attention = new { kind = "tradeoff", note = "The draft lives in memory only." },
                        excerpts = new[] { new { path = "src/checkout.ts", side = "new", start = 3, end = 9, caption = "What `submit` does now." } }, files = new[] { new { path = "src/draft.ts", note = "The draft itself" } },
                        notes = new[] { new { path = "src/checkout.ts", line = 4, title = "Saved first", body = "Before anything can fail." } }, questions = new[] { "Should the draft survive a reload?" },
                    },
                    new { title = "The test", summary = "One line.", attention = (object?)null, excerpts = new[] { new { path = "tests/none.ts", side = "new", start = 1, end = 2, caption = "" } }, files = Array.Empty<object>(), notes = Array.Empty<object>(), questions = Array.Empty<string>() },
                },
            },
            failed = (object?)null,
        }));
    }
}
