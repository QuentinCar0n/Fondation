using System.Diagnostics;
using FlaUI.Core.AutomationElements;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>What the tests of several pages do the same way.</summary>
internal static class Steps
{
    /// <summary>Runs these steps; when one fails, a picture, what the window has and the log of the app stay.</summary>
    public static void Guard(ITestOutputHelper output, AppDriver app, Action run)
    {
        try { run(); }
        catch
        {
            AppDriver.Shot("failure-" + DateTime.Now.ToString("HHmmss"), app.Window);
            foreach (var e in app.Window.FindAllDescendants())
            {
                try { if (e.Properties.AutomationId.ValueOrDefault is { Length: > 0 } id) output.WriteLine($"  {id} | {e.Properties.Name.ValueOrDefault?.ReplaceLineEndings(" ")} | {e.Properties.ItemStatus.ValueOrDefault} | off={e.Properties.IsOffscreen.ValueOrDefault}"); }
                catch (System.Runtime.InteropServices.COMException) { }
            }
            var log = Path.Combine(AppDriver.Home, "app", "app.log");
            if (File.Exists(log)) File.Copy(log, Path.Combine(Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath(), "app.log.png"), true);
            throw;
        }
    }

    /// <summary>Light, then dark, which stays.</summary>
    public static void Both(AppDriver app, string name, Action? before = null)
    {
        foreach (var mode in new[] { "Light", "Dark" })
        {
            app.SetMode(mode);
            before?.Invoke();
            Thread.Sleep(700);
            AppDriver.Shot($"{name}-{mode.ToLowerInvariant()}", app.Window);
        }
    }

    public static AutomationElement Named(AppDriver app, string name) => AppDriver.Until($"\"{name}\"", () => app.Window.FindFirstDescendant(c => c.ByName(name)), 20);
    public static void Menu(AppDriver app, string name) { Named(app, name).AsMenuItem().Invoke(); Thread.Sleep(400); }

    /// <summary>A button of a question over the window.</summary>
    public static void Press(AppDriver app, string id) { app.Click(id); Thread.Sleep(400); }

    public static void EndDaemon(AppDriver app)
    {
        app.Quit();
        AppDriver.Until("the end of the daemon", () => Process.GetProcessesByName("fondationd").Length + Process.GetProcessesByName("fondationd-launcher").Length == 0, 20);
        app.Dispose();
    }

    public static AppDriver Open()
    {
        var app = new AppDriver();
        app.Window.Patterns.Window.Pattern.SetWindowVisualState(FlaUI.Core.Definitions.WindowVisualState.Maximized);
        return app;
    }
}
