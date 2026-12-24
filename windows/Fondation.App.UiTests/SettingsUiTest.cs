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
}
