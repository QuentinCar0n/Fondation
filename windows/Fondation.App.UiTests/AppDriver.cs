using System.Diagnostics;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using FlaUI.Core.AutomationElements;
using FlaUI.Core.Capturing;
using FlaUI.Core.Input;
using FlaUI.UIA3;
using Xunit;
using Application = FlaUI.Core.Application;

namespace Fondation.App.UiTests;

/// <summary>Skipped unless <c>FONDATION_UI_APP</c> names the built app, as scripts/windows/ui-test.ps1 does.</summary>
public sealed class UiFactAttribute : FactAttribute
{
    public UiFactAttribute()
    {
        if (AppDriver.Program.Length == 0) Skip = "FONDATION_UI_APP is not set: scripts/windows/ui-test.ps1 runs this test in a desktop session";
    }
}

/// <summary>
/// The app under test and the daemon it starts, both in the default folders of the account: the
/// harness gives an account that is new and goes away after the run.
/// </summary>
public sealed class AppDriver : IDisposable
{
    public static readonly string Program = Environment.GetEnvironmentVariable("FONDATION_UI_APP") ?? "";
    private static readonly string Shots = Environment.GetEnvironmentVariable("FONDATION_UI_SHOTS") ?? Path.GetTempPath();
    public static readonly string Home =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Fondation");

    /// <summary>The data folder of the daemon the test talks to.</summary>
    public static string Data { get; set; } = Path.Combine(Home, "data");

    private readonly UIA3Automation automation = new();
    private readonly Application app;

    /// <summary>
    /// Every test starts like a first run: no daemon, no data. Only in the throwaway account of the harness, so
    /// that a run by hand never deletes the data of a person.
    /// </summary>
    public static void StartFresh()
    {
        if (!Environment.UserName.StartsWith("fdui-", StringComparison.Ordinal)) throw new InvalidOperationException("these tests run through scripts/windows/ui-test.ps1");
        foreach (var p in Ours("Fondation", "fondationd-launcher", "fondationd")) { p.Kill(); p.WaitForExit(5000); }
        Until("the data of the test before gone", () =>
        {
            try { if (Directory.Exists(Home)) Directory.Delete(Home, true); return true; }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
        }, 20);
    }

    /// <summary>The processes of these names in the session of this test: another one of the machine may run its own.</summary>
    public static List<Process> Ours(params string[] names)
    {
        using var self = Process.GetCurrentProcess();
        var session = self.SessionId;
        return [.. names.SelectMany(Process.GetProcessesByName).Where(p => p.SessionId == session)];
    }

    public AppDriver(string arguments = "")
    {
        app = Application.Launch(new ProcessStartInfo(Program, arguments) { UseShellExecute = false });
        Window = Until("the main window", () => app.HasExited
            ? throw new InvalidOperationException($"the app ended with {app.ExitCode} before it had a window")
            : app.GetAllTopLevelWindows(automation).FirstOrDefault(w => w.Title == "Fondation"));
        ToFront(Window);
    }

    public Window Window { get; }

    /// <summary>The daemon's own files say where it is and what its token is, as for the app.</summary>
    public static async Task<JsonElement> Api(HttpMethod method, string path, object? body = null)
    {
        // The daemon of the test before takes its file with it when it ends.
        for (var i = 0; i < 100 && !File.Exists(Path.Combine(Data, "daemon.json")); i++) await Task.Delay(200);
        using var sidecar = JsonDocument.Parse(await File.ReadAllTextAsync(Path.Combine(Data, "daemon.json")));
        using var http = new HttpClient(new HttpClientHandler { UseProxy = false });
        using var request = new HttpRequestMessage(method, $"http://127.0.0.1:{sidecar.RootElement.GetProperty("port").GetInt32()}{path}");
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", (await File.ReadAllTextAsync(Path.Combine(Data, "api-token"))).Trim());
        if (body is not null) request.Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json");
        using var answer = await http.SendAsync(request);
        var text = await answer.Content.ReadAsStringAsync();
        Assert.True(answer.IsSuccessStatusCode, $"{method} {path}: {(int)answer.StatusCode} {text}");
        return text.Length == 0 ? default : JsonDocument.Parse(text).RootElement.Clone();
    }

    public static Task Dispatch(object command) =>
        Api(HttpMethod.Post, "/api/dispatch", new { idempotency_key = "ui_" + Guid.NewGuid().ToString("N"), command });

    /// <summary>A message to a thread, as the composer sends it; a run that is just ending is waited for.</summary>
    public static async Task SendTurn(string thread, string text)
    {
        for (var tries = 0; ; tries++)
        {
            try
            {
                await Dispatch(new
                {
                    type = "send_turn", thread_id = thread, run_id = "run_" + Guid.NewGuid().ToString("N")[..8], text, attachments = Array.Empty<object>(), model_id = (string?)null, provider_instance_id = (string?)null,
                    runtime_mode = (string?)null, interaction_mode = (string?)null,
                });
                return;
            }
            catch (Exception e) when (tries < 20 && e.Message.Contains("thread is busy", StringComparison.Ordinal)) { await Task.Delay(300); }
        }
    }

    public static async Task CreateThread(string id, string project, string title, string provider) => await Dispatch(new
    {
        type = "create_thread",
        thread_id = id,
        project_id = project,
        title,
        provider_instance_id = provider,
        model_id = (string?)null,
        runtime_mode = "auto",
        interaction_mode = "default",
        use_worktree = false,
        base_branch = (string?)null,
    });

    /// <summary>Seconds a test waits for an element.</summary>
    public static int Patience { get; set; } = 60;

    public AutomationElement Find(string id, Window? inside = null) =>
        Until($"the element {id}", () => (inside ?? Window).FindFirstDescendant(id) is { IsOffscreen: false } e ? e : null, Patience);

    /// <summary>The same, brought into view when it is in a part that must be scrolled to.</summary>
    public AutomationElement Reach(string id)
    {
        var e = Until($"the element {id}", () => Window.FindFirstDescendant(id));
        if (e.IsOffscreen) e.Patterns.ScrollItem.PatternOrDefault?.ScrollIntoView();
        Thread.Sleep(200);
        return e;
    }

    public bool Shows(string id) => Window.FindFirstDescendant(id) is { IsOffscreen: false };

    public void Text(string text, Window? inside = null) =>
        Until($"the text \"{text}\"", () => (inside ?? Window).FindFirstDescendant(c => c.ByName(text)));

    /// <summary>A real click: UI Automation reaches a button the title bar would keep the mouse from.</summary>
    public void MouseClick(string id)
    {
        // What still travels to its place (the composer, from the home to a thread) is not where it says a moment later.
        System.Drawing.Point? before = null;
        Until($"{id} at rest", () =>
        {
            System.Drawing.Point? now = Find(id).TryGetClickablePoint(out var p) ? p : null;
            var still = now is not null && now == before;
            before = now;
            if (!still) Thread.Sleep(80);
            return still;
        });
        Mouse.Click(before!.Value);
        Thread.Sleep(300);
    }

    /// <summary>By UI Automation, as a screen reader: also when it must be scrolled to.</summary>
    public void Click(string id) => Until($"the element {id}", () => Window.FindFirstDescendant(id)).AsButton().Invoke();

    /// <summary>Closes the right panel, then the card "Thread details" that takes its place: the column has its full width.</summary>
    public void Wide()
    {
        MouseClick("fd.panel.hide");
        Until("the details", () => Shows("fd.envcard"), 15);
        Click("fd.details.toggle");
        Until("the details closed", () => !Shows("fd.envcard"), 15);
    }

    /// <summary>
    /// Presses at <paramref name="from"/>, goes right by <paramref name="by"/>, releases. With real mouse input:
    /// WinUI gets no pointer event from a cursor that is only placed (SetCursorPos, what FlaUI does).
    /// </summary>
    public static void Drag(System.Drawing.Point from, int by)
    {
        const uint move = 1, down = 2, up = 4;
        Mouse.Position = from;
        mouse_event(move, 1, 0, 0, 0);
        mouse_event(move, -1, 0, 0, 0);
        mouse_event(down, 0, 0, 0, 0);
        for (var x = 0; x < by; x += 2)
        {
            mouse_event(move, 2, 0, 0, 0);
            Thread.Sleep(10);
        }
        mouse_event(up, 0, 0, 0, 0);
    }

    /// <summary>A real move of the mouse: WinUI knows what is under the pointer after it.</summary>
    public static void MoveMouse(System.Drawing.Point to)
    {
        const uint move = 1, absolute = 0x8000;
        mouse_event(move | absolute, (int)Math.Ceiling(to.X * 65536.0 / GetSystemMetrics(0)), (int)Math.Ceiling(to.Y * 65536.0 / GetSystemMetrics(1)), 0, 0);
        Thread.Sleep(20);
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int index);

    /// <summary>Presses, goes to another point in small steps, releases.</summary>
    public static void DragTo(System.Drawing.Point from, System.Drawing.Point to)
    {
        const uint move = 1, down = 2, up = 4, absolute = 0x8000;
        int width = GetSystemMetrics(0), height = GetSystemMetrics(1);
        // Real input at a place of the screen, counted from 0 to 65535.
        void Go(double x, double y) => mouse_event(move | absolute, (int)Math.Round(x * 65535 / (width - 1)), (int)Math.Round(y * 65535 / (height - 1)), 0, 0);
        Go(from.X, from.Y);
        Thread.Sleep(50);
        mouse_event(down, 0, 0, 0, 0);
        const int steps = 30;
        for (var i = 1; i <= steps; i++)
        {
            Go(from.X + (to.X - from.X) * (double)i / steps, from.Y + (to.Y - from.Y) * (double)i / steps);
            Thread.Sleep(15);
        }
        mouse_event(up, 0, 0, 0, 0);
        Thread.Sleep(300);
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern void mouse_event(uint flags, int x, int y, uint data, nint extra);

    /// <summary>A shortcut, pressed for real: <c>Keys(VirtualKeyShort.CONTROL, VirtualKeyShort.KEY_K)</c>.</summary>
    public static void Keys(params FlaUI.Core.WindowsAPI.VirtualKeyShort[] keys)
    {
        Keyboard.TypeSimultaneously(keys);
        Thread.Sleep(250);
    }

    /// <summary>Opens the settings sheet on a place: general, agents, about...</summary>
    public void OpenSettings(string place)
    {
        if (!Shows("fd.settings.view")) Click("fd.sidebar.settings");
        Click("fd.settings.nav." + place);
        Until("the settings page " + place, () => Find("fd.settings.view").ItemStatus == place);
    }

    public void CloseSettings()
    {
        Click("fd.settings.close");
        Until("the settings closed", () => !Shows("fd.settings.view"));
    }

    /// <summary>Light or Dark, by the settings, as a user.</summary>
    public void SetMode(string mode)
    {
        OpenSettings("general");
        Click("fd.settings.scheme." + mode.ToLowerInvariant());
        Thread.Sleep(300);
        CloseSettings();
    }

    /// <summary>The simple interface or the advanced one, by the switch of Settings > About. The settings stay open there.</summary>
    public void SetAdvanced(bool on)
    {
        OpenSettings("about");
        var control = Find("fd.settings.advanced").AsToggleButton();
        if (control.ToggleState == FlaUI.Core.Definitions.ToggleState.On != on) control.Toggle();
        Until("the advanced interface: " + on, () => Shows("fd.settings.nav.data") == on);
    }

    /// <summary>Settings > General > Project grouping, which only the advanced interface shows.</summary>
    public void ToggleFolders()
    {
        OpenSettings("about");
        var before = Shows("fd.settings.nav.data");
        SetAdvanced(true);
        OpenSettings("general");
        Until("the switch of the folders", () => Window.FindFirstDescendant(c => c.ByClassName("ToggleSwitch").And(c.ByName("Project grouping")))).AsToggleButton().Toggle();
        SetAdvanced(before);
        OpenSettings("general");
    }

    /// <summary>Scrolls a view to a part of its height, 0 to 100.</summary>
    public void ScrollTo(string id, double percent)
    {
        var scroll = Find(id).Patterns.Scroll.Pattern;
        if (scroll.VerticallyScrollable) scroll.SetScrollPercent(-1, percent);
        Thread.Sleep(200);
    }

    public static void ToFront(Window window)
    {
        // A click on the empty part of the title bar, as a user: it also closes the Start menu, open at
        // the first logon of an account. SetForegroundWindow alone may be refused.
        window.SetForeground();
        var r = window.BoundingRectangle;
        Mouse.Click(new System.Drawing.Point(r.Left + r.Width / 2, r.Top + 14));
        Thread.Sleep(400);
    }

    /// <summary>What the screen shows of the window, once its colors and lists have settled.</summary>
    public static void Shot(string name, Window window)
    {
        Mouse.Position = new System.Drawing.Point(0, 0);
        Thread.Sleep(900);
        // UI Automation says now and then that it could not answer.
        using var image = Until("a picture of the window", () => Capture.Element(window), 10);
        Assert.True(image.Bitmap.Width > 300, "the window has no size");
        image.ToFile(Path.Combine(Shots, name + ".png"));
    }

    /// <summary>The same without moving the mouse away: what shows under the pointer.</summary>
    public static void ShotHere(string name, Window window)
    {
        using var image = Capture.Element(window);
        image.ToFile(Path.Combine(Shots, name + ".png"));
    }

    public static T Until<T>(string what, Func<T?> probe, int seconds = 60) where T : class
    {
        var clock = Stopwatch.StartNew();
        while (true)
        {
            try { if (probe() is { } found) return found; }
            // The tree changes while it is read.
            catch (Exception e) when (e is System.Runtime.InteropServices.COMException or FlaUI.Core.Exceptions.PropertyNotSupportedException or TimeoutException) { }
            if (clock.Elapsed.TotalSeconds > seconds) throw new TimeoutException($"waited {seconds} s for {what}");
            Thread.Sleep(150);
        }
    }

    public static void Until(string what, Func<bool> done, int seconds = 60) => Until<object>(what, () => done() ? new object() : null, seconds);

    /// <summary>Ctrl+Q twice, as a user, and waits for the end of the app.</summary>
    public void Quit()
    {
        ToFront(Window);
        Keys(FlaUI.Core.WindowsAPI.VirtualKeyShort.CONTROL, FlaUI.Core.WindowsAPI.VirtualKeyShort.KEY_Q);
        Keys(FlaUI.Core.WindowsAPI.VirtualKeyShort.CONTROL, FlaUI.Core.WindowsAPI.VirtualKeyShort.KEY_Q);
        Until("the end of the app", () => app.HasExited, 20);
        var log = Path.Combine(Home, "app", "app.log");
        if (File.Exists(log)) File.Copy(log, Path.Combine(Shots, $"app-{DateTime.Now:HHmmss}.log.png"), true);
        Assert.Equal(0, app.ExitCode);
    }

    public bool HasExited => app.HasExited;

    public Window[] Windows => app.GetAllTopLevelWindows(automation);

    public void Dispose()
    {
        if (!app.HasExited) app.Kill();
        app.Dispose();
        automation.Dispose();
    }
}
