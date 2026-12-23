using System.Diagnostics;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Input;
using FlaUI.Core.WindowsAPI;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.App.UiTests;

/// <summary>
/// The shell against a real fondationd: the app starts it, shows what other clients create, survives
/// its crash, and takes it down when it quits. Pictures of each state in light and dark.
/// </summary>
public sealed class ShellUiTest(ITestOutputHelper output)
{
    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss} {text}");

    [UiFact]
    public async Task The_shell_shows_opens_and_survives()
    {
        System.Drawing.Rectangle place;
        int width;
        using (var app = new AppDriver())
        {
            try
            {
                await First(app);
            }
            catch
            {
                AppDriver.Shot("failure", app.Window);
                throw;
            }
            place = app.Window.BoundingRectangle;
            width = app.Find("thr_ui_1").BoundingRectangle.Width;
            app.Close();
        }
        AppDriver.Until("the end of the daemon the app started",
            () => Process.GetProcessesByName("fondationd").Length + Process.GetProcessesByName("fondationd-launcher").Length == 0, 15);
        Note("the app closed and took its daemon with it");

        using (var app = new AppDriver())
        {
            // The same place, mode and layout; the threads come from the daemon again.
            Assert.Equal(place, app.Window.BoundingRectangle);
            Assert.Equal(width, app.Find("thr_ui_1").BoundingRectangle.Width);
            Assert.True(app.Shows("prj_ui_1"), "the folders are not remembered");
            var settings = OpenSettings(app);
            Nav(app, settings, "appearance");
            AppDriver.Shot("14-second-start-settings", settings);
            settings.Close();
            Note("a second start has the window, the mode and the threads of the first");
            app.Close();
        }
    }

    [UiFact]
    public async Task The_logon_task_owns_the_daemon()
    {
        var before = AppDriver.Data;
        AppDriver.Data = Path.Combine(AppDriver.Home, "données de la tâche");
        var fondationd = Path.Combine(Path.GetDirectoryName(AppDriver.Program)!, "fondationd.exe");
        try
        {
            Note(Run(fondationd, "service", "install", "--port", "7466", "--data-dir", AppDriver.Data));
            await AppDriver.Dispatch(new { type = "create_project", project_id = "prj_task", name = "Of the task", root_path = AppDriver.Home });
            await AppDriver.CreateThread("thr_task", "prj_task", "Made before the app", "claude");
            using (var app = new AppDriver())
            {
                app.Find("thr_task");
                app.Close();
            }
            await AppDriver.Api(HttpMethod.Get, "/api/health");
            Note("the app used the daemon of the task, in its own folder, and left it running");

            Run("schtasks.exe", "/End", "/TN", @"Fondation\fondationd");
            AppDriver.Until("the end of the daemon", () => Process.GetProcessesByName("fondationd").Length == 0);
            using (var app = new AppDriver())
            {
                AppDriver.Until("the task started by the app", () => Try(() => AppDriver.CreateThread("thr_task_2", "prj_task", "After the task ended", "claude")));
                app.Find("thr_task_2");
                app.Close();
            }
            Assert.NotEmpty(Process.GetProcessesByName("fondationd"));
            Note("the task had ended: the app started it again, not a daemon of its own");
        }
        finally
        {
            Note(Run(fondationd, "service", "uninstall"));
            AppDriver.Data = before;
        }
        AppDriver.Until("the end of the daemon of the task", () => Process.GetProcessesByName("fondationd").Length == 0);
    }

    private static string Run(string program, params string[] arguments)
    {
        var info = new ProcessStartInfo(program) { RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
        foreach (var a in arguments) info.ArgumentList.Add(a);
        using var p = Process.Start(info)!;
        var error = p.StandardError.ReadToEndAsync();
        var text = p.StandardOutput.ReadToEnd().Trim();
        p.WaitForExit();
        Assert.True(p.ExitCode == 0, $"{Path.GetFileName(program)} {string.Join(' ', arguments)}: {p.ExitCode} {text} {error.Result}");
        return text;
    }

    private async Task First(AppDriver app)
    {
        AppDriver.Until("the daemon the app starts", () => File.Exists(Path.Combine(AppDriver.Home, "data", "daemon.json")), 90);
        app.Text("No projects yet");
        Note("the app started its daemon and attached without pairing");
        AppDriver.Shot("01-empty", app.Window);

        // Another client makes a project and threads: they appear without anything done here.
        var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Projet été");
        Directory.CreateDirectory(folder);
        foreach (var (id, name) in new[] { ("prj_ui_1", "web-shop"), ("prj_ui_2", "Fondation"), ("prj_ui_3", "api-server") })
        {
            await AppDriver.Dispatch(new { type = "create_project", project_id = id, name, root_path = folder });
        }
        var providers = await AppDriver.Api(HttpMethod.Get, "/api/providers");
        var claude = providers.EnumerateArray().First(p => p.GetProperty("driver_kind").GetString() == "claude")
            .GetProperty("instance_id").GetString()!;
        await AppDriver.CreateThread("thr_ui_5", "prj_ui_1", "Older idea", claude);
        await AppDriver.CreateThread("thr_ui_4", "prj_ui_1", "Checkout form loses the address when the card is refused", claude);
        await AppDriver.CreateThread("thr_ui_3", "prj_ui_3", "Rate limits", claude);
        await AppDriver.CreateThread("thr_ui_2", "prj_ui_2", "Windows shell", claude);
        await AppDriver.CreateThread("thr_ui_1", "prj_ui_1", "Panier vidé à la connexion", claude);
        app.Find("thr_ui_1");
        Assert.Equal("Panier vidé à la connexion, web-shop", app.Find("thr_ui_1").Name);
        Note("the sidebar shows the threads made by another client");

        // A real turn. No Claude Code for this account: the message is there, and the run fails.
        await AppDriver.Dispatch(new
        {
            type = "send_turn", thread_id = "thr_ui_1", run_id = "run_ui_1",
            text = "The cart is empty after signing in. Find why.", attachments = Array.Empty<object>(),
            model_id = (string?)null, provider_instance_id = (string?)null, runtime_mode = (string?)null, interaction_mode = (string?)null,
        });
        app.Click("thr_ui_1");
        AppDriver.Until("the title of the open thread", () => app.Find("fd.thread.title").Name == "Panier vidé à la connexion");
        Assert.Equal("web-shop", app.Find("fd.thread.project").Name);
        app.Text("The cart is empty after signing in. Find why.");
        AppDriver.Until("the failed run in the sidebar", () => app.Find("thr_ui_1").HelpText == "Failed");
        Note("the thread is open, with its message and its status");

        SetMode(app, "Light");
        AppDriver.Shot("02-thread-light", app.Window);
        app.MouseClick("fd.panel.show");
        Assert.Equal(folder, app.Find("fd.details.folder").Name);
        AppDriver.Shot("03-panel-light", app.Window);
        SetMode(app, "Dark", "04-settings-light", "05-settings-dark");
        AppDriver.Shot("06-panel-dark", app.Window);
        app.MouseClick("fd.panel.hide");
        AppDriver.Shot("07-thread-dark", app.Window);

        var settings = OpenSettings(app);
        Nav(app, settings, "general");
        app.Find("fd.settings.group", settings).AsToggleButton().Toggle();
        AppDriver.Shot("08-settings-general-dark", settings);
        settings.Close();
        app.Find("prj_ui_1");
        AppDriver.Shot("09-folders-dark", app.Window);

        AppDriver.ToFront(app.Window);
        app.MouseClick("fd.sidebar.toggle");
        AppDriver.Until("the sidebar gone", () => !app.Shows("thr_ui_1"));
        AppDriver.Shot("10-no-sidebar-dark", app.Window);
        app.MouseClick("fd.sidebar.show");
        app.Find("thr_ui_1");

        // The edge of the sidebar, dragged by 60 or less: Windows may slow a small move down.
        var edge = app.Find("thr_ui_1").BoundingRectangle.Right + 8;
        var y = app.Window.BoundingRectangle.Top + 500;
        AppDriver.Drag(new System.Drawing.Point(edge, y), 60);
        AppDriver.Until("a wider sidebar", () => app.Find("thr_ui_1").BoundingRectangle.Right + 8 > edge + 20, 10);

        // Real keys: the shortcut, then the search.
        AppDriver.ToFront(app.Window);
        Keyboard.TypeSimultaneously(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_F);
        app.Find("fd.sidebar.searchField");
        Keyboard.Type("rate");
        AppDriver.Until("one thread found", () => app.Shows("thr_ui_3") && !app.Shows("thr_ui_1"));
        AppDriver.Shot("11-search-dark", app.Window);
        Keyboard.Type(VirtualKeyShort.ENTER);
        AppDriver.Until("the thread found, open", () => app.Find("fd.thread.title").Name == "Rate limits");
        Keyboard.Type(VirtualKeyShort.ESCAPE);
        app.Find("thr_ui_1");
        Note("light, dark, panel, folders and search work");

        // The daemon dies: the launcher starts it again, and the app follows.
        foreach (var p in Process.GetProcessesByName("fondationd")) p.Kill();
        var clock = Stopwatch.StartNew();
        AppDriver.Until("the daemon back", () => Try(() => AppDriver.CreateThread("thr_ui_6", "prj_ui_2", "After the crash", claude)));
        app.Find("thr_ui_6");
        Note($"the daemon was killed; the app shows a new thread {clock.ElapsedMilliseconds} ms later");
        SetMode(app, "Light");
        AppDriver.Shot("12-folders-light", app.Window);

        var last = OpenSettings(app);
        Nav(app, last, "appearance");
        AppDriver.Until("the accent Rose", () => app.Find("fd.settings.accent", last).FindFirstDescendant(c => c.ByName("Rose"))).Patterns.SelectionItem.Pattern.Select();
        last.Close();
        AppDriver.ToFront(app.Window);
        AppDriver.Shot("13-rose-light", app.Window);
    }

    private static bool Try(Func<Task> call)
    {
        try { call().GetAwaiter().GetResult(); return true; }
        catch (Exception e) when (e is HttpRequestException or IOException or Xunit.Sdk.TrueException) { return false; }
    }

    private static Window OpenSettings(AppDriver app)
    {
        app.Click("fd.sidebar.settings");
        return app.Settings();
    }

    private static void Nav(AppDriver app, Window settings, string page) =>
        app.Find("fd.settings.nav." + page, settings).Patterns.SelectionItem.Pattern.Select();

    private static void SetMode(AppDriver app, string mode, string? before = null, string? after = null)
    {
        var settings = OpenSettings(app);
        Nav(app, settings, "appearance");
        if (before is not null) AppDriver.Shot(before, settings);
        app.Find("fd.settings.mode", settings).AsComboBox().Select(mode);
        if (after is not null) AppDriver.Shot(after, settings);
        settings.Close();
        AppDriver.ToFront(app.Window);
    }
}
