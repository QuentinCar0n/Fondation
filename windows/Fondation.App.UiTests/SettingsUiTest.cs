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
            app.ScrollTo("fd.settings.page", 100);
            AppDriver.Shot("secrets-dark", app.Window);
            app.Reach("fd.settings.secrets.edit.work");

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
            app.Reach("fd.settings.mcp.more.files");
            AppDriver.Shot("mcp-dark", app.Window);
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

    [UiFact]
    public async Task Machine_pages()
    {
        AppDriver.StartFresh();
        using var app = new AppDriver();
        try
        {
            await Start(app);
            app.SetMode("Dark");
            app.SetAdvanced(true);
            app.OpenSettings("account");
            Shots(app, "account-dark");
            app.Click("fd.settings.share.create");
            app.Find("fd.settings.link.label").AsTextBox().Text = "Test tablet";
            app.Find("fd.settings.link.threads").AsCheckBox().Toggle();
            AppDriver.Shot("link-form-dark", app.Window);
            app.Click("fd.settings.link.create");
            app.Find("fd.settings.link.qr");
            app.Click("fd.settings.link.show");
            AppDriver.Shot("link-dark", app.Window);
            app.Click("fd.settings.sheet.done");
            app.Click("fd.settings.machines.add");
            app.Find("fd.settings.machines.link").AsTextBox().Text = "https://not.a.link";
            app.Click("fd.settings.machines.go");
            app.Text("Enter a backend host and pairing code.");
            AppDriver.Shot("add-machine-dark", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            Note("a link with chosen rights is made; what is no link is refused");

            app.OpenSettings("git-pull-requests");
            app.Click("fd.settings.sc.details.github");
            Shots(app, "source-control-dark", 3);
            app.Reach("fd.settings.sc.details.linear");
            app.Click("fd.settings.sc.details.linear");
            AppDriver.Shot("source-control-linear-dark", app.Window);

            app.OpenSettings("data");
            Shots(app, "maintenance-dark");
            Switch(app, "Delete old rotated logs").Toggle();
            app.Click("fd.settings.cleanup");
            AppDriver.Until("the question", () => app.Window.FindFirstDescendant("PrimaryButton")).AsButton().Invoke();
            AppDriver.Until("the last run", () => app.Window.FindFirstDescendant(c => c.ByName("Last run, 0 removed, 0 kept")));
            app.Click("fd.settings.import.preview");
            AppDriver.Until("the answer of the import", () => app.Window.FindFirstDescendant("fd.settings.import.go") is not null || app.Window.FindFirstDescendant(c => c.ByName("Last import, Found no settings to import on this environment.")) is not null);
            if (app.Shows("fd.settings.import.go")) { AppDriver.Shot("import-dark", app.Window); Keyboard.Type(VirtualKeyShort.ESCAPE); }
            Note("old logs are cleaned, the import answers");

            app.Click("fd.settings.diagnostics");
            var tabs = app.Find("fd.diagnostics.tabs");
            foreach (var (tab, name) in new[] { ("Processes", "processes"), ("Resource monitor", "monitor"), ("Resource History", "history"), ("Traces", "traces"), ("OpenTelemetry", "otel"), ("Crashes", "crashes") })
            {
                tabs.Patterns.Value.Pattern.SetValue(tab);
                Thread.Sleep(name == "history" ? 12000 : 2500);
                AppDriver.Shot($"diagnostics-{name}-dark", app.Window);
            }
            app.Click("fd.diagnostics.export");
            app.Find("fd.diagnostics.show");
            var zip = Assert.Single(Directory.GetFiles(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads"), "Fondation-diagnostics-*.zip"));
            using (var read = System.IO.Compression.ZipFile.OpenRead(zip))
            {
                Note(string.Join(", ", read.Entries.Select(e => e.FullName)));
                foreach (var e in read.Entries.Where(e => e.Length > 0))
                {
                    using var text = new StreamReader(e.Open());
                    Assert.DoesNotContain(Environment.UserName, text.ReadToEnd());
                }
            }
            app.Click("fd.settings.sheet.done");
            Note("the export is written and does not name the user");

            app.SetMode("Light");
            foreach (var place in new[] { "account", "data", "git-pull-requests" }) { app.OpenSettings(place); Shots(app, place + "-light", 5); }
            app.Click("fd.settings.nav.data");
            app.Click("fd.settings.diagnostics");
            Thread.Sleep(2500);
            AppDriver.Shot("diagnostics-light", app.Window);
            app.Click("fd.settings.sheet.done");
            app.CloseSettings();
            app.Quit();
        }
        catch { AppDriver.Shot("failure", app.Window); throw; }
        finally { Pages(); }
    }

    [UiFact]
    public async Task A_window_is_captured_with_the_shortcut()
    {
        AppDriver.StartFresh();
        using var app = new AppDriver();
        System.Diagnostics.Process? other = null;
        try
        {
            await Start(app);
            app.SetAdvanced(true);
            app.OpenSettings("browser-and-devices");
            app.Click("fd.settings.snap.setup");
            app.Click("fd.settings.snap.go");
            AppDriver.Until("the step of the shortcut", () => app.Window.FindFirstDescendant(c => c.ByName("Done")));
            app.Click("fd.settings.snap.go");
            app.CloseSettings();

            var file = Path.Combine(Path.GetTempPath(), "captured.txt");
            File.WriteAllText(file, "A line that another program shows");
            other = System.Diagnostics.Process.Start("notepad.exe", file);
            AppDriver.Until("the other program in front", () => GetForegroundWindow() is var w && w != app.Window.Properties.NativeWindowHandle.Value && w != 0, 30);
            Thread.Sleep(2500);
            Keyboard.Press(VirtualKeyShort.LSHIFT);
            Keyboard.Press(VirtualKeyShort.RSHIFT);
            Keyboard.Release(VirtualKeyShort.RSHIFT);
            Keyboard.Release(VirtualKeyShort.LSHIFT);
            var folder = Path.Combine(AppDriver.Home, "app", "SnapShots");
            var picture = AppDriver.Until("the picture", () => Directory.Exists(folder) ? Directory.GetFiles(folder, "*.png").OrderBy(f => f).FirstOrDefault(f => !Path.GetFileName(f).StartsWith("Fondation")) : null, 20);
            File.Copy(picture, Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS")!, "captured-window.png"), true);
            AppDriver.Until("our window in front", () => GetForegroundWindow() == app.Window.Properties.NativeWindowHandle.Value, 10);
            Thread.Sleep(1500);
            AppDriver.Shot("captured-in-the-draft", app.Window);
            AppDriver.Until("the picture in the draft", () => app.Window.FindAllDescendants().Any(e => e.Properties.Name.ValueOrDefault?.Contains(Path.GetFileName(picture)) == true), 10);
            Note(string.Join(", ", Directory.GetFiles(folder).Select(Path.GetFileName)));
            Assert.Contains("A line that another program shows", File.ReadAllText(Path.ChangeExtension(picture, ".txt")));
            app.Quit();
        }
        catch { AppDriver.Shot("failure", app.Window); throw; }
        finally { other?.Kill(); Pages(); }
    }

    [UiFact]
    public void The_pages_hold_with_a_contrast_theme_and_with_large_text()
    {
        AppDriver.StartFresh();
        SightUiTest.Each((app, name) =>
        {
            app.Text("No projects yet");
            app.SetAdvanced(true);
            foreach (var place in new[] { "general", "agents", "account", "data" }) { app.OpenSettings(place); Shots(app, $"{name}-{place}", 4); }
            app.CloseSettings();
        });
        Pages();
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")] private static extern nint GetForegroundWindow();
}
