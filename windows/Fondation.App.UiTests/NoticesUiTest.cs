using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>
/// The notices on a real fondationd: a thread that ends elsewhere, a device that wants to connect, the bell, the
/// history, the page of the settings, a notification of Windows. Pictures in light and dark.
/// </summary>
public sealed class NoticesUiTest(ITestOutputHelper output)
{
    private const string First = "thr_first", Second = "thr_second";

    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss} {text}");

    private static Task Send(string thread, string text) => AppDriver.SendTurn(thread, text);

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

    [UiFact]
    public async Task What_happens_elsewhere_is_told_and_kept()
    {
        Environment.SetEnvironmentVariable("FONDATION_ENABLE_REPLAY", "1");
        AppDriver.Patience = 20;
        AppDriver.StartFresh();
        var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "web-shop");
        Directory.CreateDirectory(folder);
        using var app = new AppDriver();
        try
        {
            AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
            app.Text("No projects yet");
            app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
            await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_shop", name = "web-shop", root_path = folder });
            await AppDriver.CreateThread(First, "prj_shop", "Read the cart", "replay");
            await AppDriver.CreateThread(Second, "prj_shop", "Write the tests", "replay");
            app.Click(First);
            app.MouseClick("fd.panel.hide");
            Thread.Sleep(1500);

            // Another thread waits, another one ends: the most important one shows.
            await Send(Second, "hello");
            app.Find("fd.notice.banner");
            Note("a turn that ended elsewhere");
            AppDriver.Shot("banner-finished", app.Window);
            app.Click("fd.notice.dismiss");
            AppDriver.Until("the banner closed", () => !app.Shows("fd.notice.banner"));
            await Send(Second, "/approve");
            app.Find("fd.notice.banner");
            AppDriver.Until("the bell counts it", () => app.Find("fd.bell").Properties.ItemStatus.ValueOrDefault == "1 waiting");
            Both(app, "banner-approval");

            // A device asks: at the top of the window, then in the inbox.
            await AppDriver.Api(HttpMethod.Post, "/api/pair/requests", new { device = "Pixel 9" });
            app.Find("fd.notice.request.banner");
            AppDriver.Until("the bell counts both", () => app.Find("fd.bell").Properties.ItemStatus.ValueOrDefault == "2 waiting");
            Both(app, "request-banner");
            app.Click("fd.notice.later");
            AppDriver.Until("the banner at the top closed", () => !app.Shows("fd.notice.request.banner"));
            app.MouseClick("fd.bell");
            app.Find("fd.inbox");
            AppDriver.Shot("inbox-light", app.Window);
            app.Find("fd.notice.request").FindFirstDescendant("fd.notice.action.deny")!.AsButton().Invoke();
            AppDriver.Until("the device declined", () => app.Window.FindFirstDescendant("fd.notice.outcome")?.Name == "Declined");
            AppDriver.Shot("inbox-declined-light", app.Window);
            Keyboard.Type(VirtualKeyShort.ESCAPE);
            AppDriver.Until("the inbox closed", () => !app.Shows("fd.inbox"));
            app.SetMode("Dark");
            app.MouseClick("fd.bell");
            app.Find("fd.inbox");
            AppDriver.Shot("inbox-dark", app.Window);

            // A row opens its thread, and answering there empties the bell.
            app.Find("fd.inbox").FindFirstDescendant("fd.notice.row")!.AsButton().Invoke();
            app.Find("fd.approval.approve");
            app.Click("fd.approval.approve");
            AppDriver.Until("the bell empty", () => app.Find("fd.bell").Properties.ItemStatus.ValueOrDefault is null or "");
            Note("bell and inbox");

            app.OpenSettings("notifications");
            app.Find("fd.settings.notify.mode");
            AppDriver.Shot("settings-dark", app.Window);
            app.CloseSettings();
            app.SetMode("Light");
            app.OpenSettings("notifications");
            app.Find("fd.settings.notify.mode").AsButton().Invoke();
            AppDriver.Until("the choices", () => app.Window.FindFirstDescendant(c => c.ByName("Notifications with sound"))).Click();
            Thread.Sleep(600);
            AppDriver.Shot("settings-light", app.Window);
            app.CloseSettings();

            // Behind another window, Windows tells it.
            app.Click(First);
            app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Minimized);
            Thread.Sleep(1500);
            await Send(Second, "/question");
            Thread.Sleep(2500);
            using (var screen = FlaUI.Core.Capturing.Capture.Screen()) screen.ToFile(Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath(), "windows-notification.png"));
            Thread.Sleep(500);
            app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
            app.OpenSettings("notifications");
            app.ScrollTo("fd.settings.page", 100);
            AppDriver.Shot("settings-history-light", app.Window);
            app.CloseSettings();
        }
        catch
        {
            AppDriver.Shot("failure", app.Window);
            foreach (var e in app.Window.FindAllDescendants())
            {
                try { if (e.Properties.AutomationId.ValueOrDefault is { Length: > 0 } id) output.WriteLine($"  {id} | {e.Properties.Name.ValueOrDefault?.ReplaceLineEndings(" ")} | {e.Properties.ItemStatus.ValueOrDefault} | off={e.Properties.IsOffscreen.ValueOrDefault}"); }
                catch (System.Runtime.InteropServices.COMException) { }
            }
            var log = Path.Combine(AppDriver.Home, "app", "app.log");
            if (File.Exists(log)) File.Copy(log, Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath(), "app.log.png"), true);
            throw;
        }
        app.Quit();
    }
}
