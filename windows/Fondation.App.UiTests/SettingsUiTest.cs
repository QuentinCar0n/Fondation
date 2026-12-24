using System.Text.Json;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>The pages of the settings against a real fondationd: what is changed there is asked back from the daemon.</summary>
public sealed class SettingsUiTest(ITestOutputHelper output)
{
    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss} {text}");

    /// <summary>A switch by the name a screen reader says.</summary>
    private static ToggleButton Switch(AppDriver app, string name) =>
        AppDriver.Until("the switch " + name, () => app.Window.FindFirstDescendant(c => c.ByClassName("ToggleSwitch").And(c.ByName(name)))).AsToggleButton();

    private static async Task<JsonElement> Machine() => await AppDriver.Api(HttpMethod.Get, "/api/settings");

    private static async Task Told(string what, Func<Task<bool>> done)
    {
        for (var i = 0; i < 40; i++) { if (await done()) return; await Task.Delay(250); }
        throw new TimeoutException(what);
    }

    /// <summary>Every part of the open page, one picture for each height of the window.</summary>
    private static void Shots(AppDriver app, string name, int most = 9)
    {
        var scroll = app.Find("fd.settings.page").Patterns.Scroll.Pattern;
        if (!scroll.VerticallyScrollable) { AppDriver.Shot(name, app.Window); return; }
        var part = scroll.VerticalViewSize.Value;
        var count = (int)Math.Ceiling(100 / part);
        for (var i = 0; i < Math.Min(most, count); i++)
        {
            scroll.SetScrollPercent(-1, Math.Min(100, i * 100.0 / (count - 1)));
            AppDriver.Shot($"{name}-{i + 1}", app.Window);
        }
        scroll.SetScrollPercent(-1, 0);
    }

    /// <summary>No page failed while it was made: the app says so in its log.</summary>
    private void Pages()
    {
        using var log = new StreamReader(new FileStream(Path.Combine(AppDriver.Home, "app", "app.log"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite));
        var text = log.ReadToEnd();
        var at = text.IndexOf("settings page ", StringComparison.Ordinal);
        if (at >= 0) Note(text.Substring(at, Math.Min(4000, text.Length - at)));
        Assert.Equal(-1, at);
    }

    private static async Task Start(AppDriver app)
    {
        AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
        app.Text("No projects yet");
        foreach (var (id, name) in new[] { ("prj_set_1", "web-shop"), ("prj_set_2", "api-server") })
        {
            var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), name);
            Directory.CreateDirectory(folder);
            await AppDriver.Dispatch(new { type = "create_project", project_id = id, name, root_path = folder });
        }
    }

    [UiFact]
    public async Task General_pages()
    {
        AppDriver.StartFresh();
        using var app = new AppDriver();
        try
        {
            await Start(app);
            app.SetMode("Dark");
            app.OpenSettings("general");
            Shots(app, "simple-general-dark");
            app.OpenSettings("agents");
            Shots(app, "simple-agents-dark");
            app.Click("fd.settings.showAdvanced");
            AppDriver.Until("About", () => app.Find("fd.settings.view").ItemStatus == "about");
            AppDriver.Shot("simple-about-dark", app.Window);
            app.SetAdvanced(true);
            Shots(app, "about-dark");
            Note("the simple interface leads to the switch of the advanced one");

            app.OpenSettings("general");
            Assert.False(app.Shows("fd.settings.restore"));
            Switch(app, "Confirm thread unpinning").Toggle();
            app.Find("fd.settings.restore");
            Shots(app, "general-dark");
            app.OpenSettings("agents");
            Switch(app, "Auto-settle merged threads").Toggle();
            await Told("auto-settle in the daemon", async () => (await AppDriver.Api(HttpMethod.Get, "/api/kv/settings.autoSettleMerged")).ToString() == "False");
            app.Click("fd.settings.snooze.add");
            AppDriver.Until("the new choice", () => app.Window.FindFirstDescendant(c => c.ByName("Remove snooze option 6")));
            Shots(app, "agents-dark");
            Note("auto-settle is in the daemon, the snooze menu has its new line");

            app.OpenSettings("git-pull-requests");
            Shots(app, "git-dark");

            app.SetMode("Light");
            Assert.Equal("light", (await Machine()).GetProperty("theme").GetString());
            foreach (var place in new[] { "general", "agents", "about", "git-pull-requests" }) { app.OpenSettings(place); Shots(app, place + "-light"); }

            app.OpenSettings("general");
            app.Click("fd.settings.restore");
            app.Find("fd.settings.restore.both");
            AppDriver.Shot("restore-light", app.Window);
            app.Click("fd.settings.restore.device");
            AppDriver.Until("nothing to restore", () => !app.Shows("fd.settings.restore"));
            Assert.Equal(ToggleState.Off, Switch(app, "Confirm thread unpinning").ToggleState);
            Note("the defaults are back");
            app.CloseSettings();
            app.Quit();
        }
        catch { AppDriver.Shot("failure", app.Window); throw; }
        finally { Pages(); }
    }

    [UiFact]
    public async Task Projects_and_lists()
    {
        AppDriver.StartFresh();
        using var app = new AppDriver();
        try
        {
            await Start(app);
            var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "web-shop");
            File.WriteAllText(Path.Combine(folder, "fondation.json"), """{"scripts":{"dev":"npm run dev","test":"npm test"},"worktreeSubmodules":"none"}""");
            await AppDriver.CreateThread("thr_set_1", "prj_set_1", "An old plan", "claude");
            await AppDriver.CreateThread("thr_set_2", "prj_set_2", "Another one", "claude");
            app.Find("thr_set_2");
            await AppDriver.Api(HttpMethod.Post, "/api/threads/archive", new { thread_ids = new[] { "thr_set_1", "thr_set_2" }, archived = true });
            app.SetMode("Dark");
            app.OpenSettings("projects");
            Shots(app, "simple-projects-dark");
            app.SetAdvanced(true);

            app.OpenSettings("projects");
            app.Click("fd.settings.project.prj_set_1");
            app.Find("fd.settings.project.name");
            app.Click("fd.settings.actions.import");
            AppDriver.Until("the script of the file", () => app.Window.Automation.GetDesktop().FindFirstDescendant(c => c.ByName("dev  npm run dev"))).Patterns.Invoke.Pattern.Invoke();
            await Told("the action in the daemon", async () => (await AppDriver.Api(HttpMethod.Get, "/api/kv/project-actions.prj_set_1")).ToString().Contains("npm run dev"));
            Shots(app, "projects-dark");
            var name = app.Find("fd.settings.project.name").AsTextBox();
            name.Focus();
            name.Text = "Web shop";
            Keyboard.Type(VirtualKeyShort.RETURN);
            await Told("the new name in the daemon", async () => (await AppDriver.Api(HttpMethod.Get, "/api/shell")).ToString().Contains("Web shop"));
            Note("a project is renamed, and takes an action of its file");

            // The project stays picked: its own value of a setting of the machine.
            app.OpenSettings("git-pull-requests");
            Switch(app, "Start new worktrees from remote by default").Toggle();
            await Told("the value of the project", async () => (await AppDriver.Api(HttpMethod.Get, "/api/kv/settings.project.prj_set_1.worktreeFromRemote")).ToString() == "False");
            app.Click("fd.settings.inherit.reset.worktreeFromRemote");
            AppDriver.Until("the value of the machine again", () => Switch(app, "Start new worktrees from remote by default").ToggleState == ToggleState.On);
            app.ScrollTo("fd.settings.page", 100);
            AppDriver.Shot("worktrees-project-dark", app.Window);
            Note("a project replaces a value of the machine and gives it back");

            app.OpenSettings("projects");
            app.Click("fd.settings.project.prj_set_1");
            app.Click("fd.settings.archive.restore.thr_set_1");
            await Told("the thread back", async () => !(await AppDriver.Api(HttpMethod.Get, "/api/threads/archived")).ToString().Contains("thr_set_1"));
            app.ScrollTo("fd.settings.page", 100);
            AppDriver.Shot("archive-dark", app.Window);
            app.Click("fd.settings.archive.delete.thr_set_2");
            AppDriver.Until("the question", () => app.Window.FindFirstDescendant("PrimaryButton")).AsButton().Invoke();
            await Told("the thread gone", async () => !(await AppDriver.Api(HttpMethod.Get, "/api/threads/archived")).ToString().Contains("thr_set_2"));
            Note("an archived thread comes back, another one is deleted");

            app.OpenSettings("account");
            app.Click("fd.settings.secrets.add");
            app.Find("fd.settings.secrets.name").AsTextBox().Text = "Work";
            app.Find("fd.settings.secrets.account").AsTextBox().Text = "work.1password.com";
            AppDriver.Shot("secrets-sheet-dark", app.Window);
            app.Click("fd.settings.secrets.save");
            await Told("the account in the daemon", async () => (await AppDriver.Api(HttpMethod.Get, "/api/secret-providers")).ToString().Contains("work.1password.com"));
            app.Find("fd.settings.secrets.edit.work");
            app.ScrollTo("fd.settings.page", 100);
            AppDriver.Shot("secrets-dark", app.Window);

            app.OpenSettings("agents");
            app.Click("fd.settings.mcp.add");
            app.Find("fd.mcpEditor.name").AsTextBox().Text = "Files";
            app.Click("fd.mcpEditor.addVariable");
            AppDriver.Shot("mcp-editor-dark", app.Window);
            Assert.False(app.Find("fd.mcpEditor.save").IsEnabled);
            app.Find("fd.mcpEditor.name").AsTextBox().Text = "files";
            app.Find("fd.mcpEditor.command").AsTextBox().Text = "npx";
            app.Click("fd.mcpEditor.save");
            app.Text("Give it a name without spaces.");
            app.Window.FindFirstDescendant(c => c.ByName("Remove variable"))!.AsButton().Invoke();
            app.Click("fd.mcpEditor.save");
            await Told("the server in the daemon", async () => (await AppDriver.Api(HttpMethod.Get, "/api/mcp-servers")).ToString().Contains("files"));
            app.Find("fd.settings.mcp.more.files");
            Note("a secret account and an MCP server are in the daemon");

            app.OpenSettings("browser-and-devices");
            app.ScrollTo("fd.settings.page", 100);
            app.Click("fd.settings.snap.setup");
            AppDriver.Shot("snapshots-setup-dark", app.Window);
            app.Click("fd.settings.snap.go");
            app.Find("fd.settings.snap.record");
            AppDriver.Until("the step of the shortcut", () => app.Window.FindFirstDescendant(c => c.ByName("Done")));
            AppDriver.Shot("snapshots-shortcut-dark", app.Window);
            app.Click("fd.settings.snap.go");
            Thread.Sleep(500);
            AppDriver.Shot("snapshots-dark", app.Window);
            Note("the test capture works");

            app.SetMode("Light");
            foreach (var place in new[] { "projects", "account" }) { app.OpenSettings(place); Shots(app, place + "-light"); }
            app.CloseSettings();
            app.Quit();
        }
        catch { AppDriver.Shot("failure", app.Window); throw; }
        finally { Pages(); }
    }
}
