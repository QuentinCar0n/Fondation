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

    public AppDriver()
    {
        app = Application.Launch(new ProcessStartInfo(Program) { UseShellExecute = false });
        Window = Until("the main window", () => app.GetAllTopLevelWindows(automation).FirstOrDefault(w => w.Title == "Fondation"));
        ToFront(Window);
    }

    public Window Window { get; }

    /// <summary>The daemon's own files say where it is and what its token is, as for the app.</summary>
    public static async Task<JsonElement> Api(HttpMethod method, string path, object? body = null)
    {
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

    public AutomationElement Find(string id, Window? inside = null) =>
        Until($"the element {id}", () => (inside ?? Window).FindFirstDescendant(id) is { IsOffscreen: false } e ? e : null);

    public bool Shows(string id) => Window.FindFirstDescendant(id) is { IsOffscreen: false };

    public void Text(string text, Window? inside = null) =>
        Until($"the text \"{text}\"", () => (inside ?? Window).FindFirstDescendant(c => c.ByName(text)));

    /// <summary>A real click: UI Automation reaches a button the title bar would keep the mouse from.</summary>
    public void MouseClick(string id)
    {
        Mouse.Click(Find(id).GetClickablePoint());
        Thread.Sleep(300);
    }

    public void Click(string id, Window? inside = null) => Find(id, inside).AsButton().Invoke();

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

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern void mouse_event(uint flags, int x, int y, uint data, nint extra);

    public Window Settings() => Until("the settings window",
        () => app.GetAllTopLevelWindows(automation).FirstOrDefault(w => w.Title == "Fondation settings"));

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
        using var image = Capture.Element(window);
        Assert.True(image.Bitmap.Width > 300, "the window has no size");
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

    /// <summary>Closes the window as the user does, and waits for the end of the app.</summary>
    public void Close()
    {
        Window.Close();
        Until("the end of the app", () => app.HasExited, 20);
    }

    public void Dispose()
    {
        if (!app.HasExited) app.Kill();
        app.Dispose();
        automation.Dispose();
    }
}
