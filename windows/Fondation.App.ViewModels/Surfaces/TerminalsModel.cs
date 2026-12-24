using System.Text;
using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Surfaces;

/// <summary>
/// One terminal: what the daemon says is on its screen, and what is typed in it. What is typed goes in order, together
/// when it comes faster than the daemon takes it.
/// </summary>
public sealed class TerminalSession
{
    private readonly ICoreClient core;
    private readonly StringBuilder typed = new();
    private bool writing;

    internal TerminalSession(ICoreClient core, string id) => (this.core, Id) = (core, id);

    public string Id { get; }
    internal TerminalScreen Screen { get; } = new();

    /// <summary>The grid the daemon was last told, or is about to be.</summary>
    internal TerminalGrid? Grid { get; set; }

    /// <summary>Once the daemon opened it: before, nothing can be typed in it.</summary>
    internal Task Opened { get; set; } = Task.CompletedTask;

    public event Action? Changed;

    internal void Tell() => Changed?.Invoke();

    internal string Route(string what) => $"/api/terminals/{Uri.EscapeDataString(Id)}/{what}";

    public void Write(string input)
    {
        if (input.Length == 0) return;
        typed.Append(input);
        if (!writing) _ = PumpAsync();
    }

    private async Task PumpAsync()
    {
        writing = true;
        try
        {
            await Opened;
            while (typed.Length > 0)
            {
                var input = typed.ToString();
                typed.Clear();
                await core.PostAsync(Route("write"), new { input });
            }
        }
        finally { writing = false; }
    }
}

/// <summary>
/// The terminals of the panel, up to four for each project (LiveTerminalView). They run in the daemon, which sends their
/// screens as text; the rules are the core's (<c>logic/terminal</c>). Lives on the UI thread.
/// </summary>
public sealed class TerminalsModel
{
    public const string ConfirmKey = "pref.confirmTerminalClose", LinksKey = "pref.browser.openLinksIn";
    private const string DiffEvent = "terminal_grid_diff";
    private static readonly TerminalGrid First = new(92, 26);
    private readonly AppModel app;
    private readonly Dictionary<string, TerminalGroup> groups = [];
    private readonly Dictionary<string, TerminalSession> sessions = [];
    private readonly HashSet<string> dirty = [];
    private int waiting;

    public TerminalsModel(AppModel app)
    {
        this.app = app;
        ((ITimelineSource)app.Core).Listen(DiffEvent);
        app.Core.Event += Take;
        app.Shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.ActiveProject)) Changed?.Invoke(); };
    }

    /// <summary>The group, or which of its terminals is active.</summary>
    public event Action? Changed;

    /// <summary>The active terminal takes the keyboard.</summary>
    public event Action? FocusAsked;

    /// <summary>How long the panel keeps its new size before the daemon hears of it.</summary>
    internal TimeSpan ResizeDelay { get; set; } = TimeSpan.FromMilliseconds(160);

    /// <summary>A shell that has just started does not read yet.</summary>
    internal TimeSpan RunDelay { get; set; } = TimeSpan.FromMilliseconds(600);

    private ProjectInfo? Project => app.Shell.ActiveProject is { Id: not ProjectInfo.NoProjectId } p ? p : null;

    internal TerminalGroup Group => Project is { } p && groups.TryGetValue(p.Id, out var g) ? g : new([], null, false);

    internal TerminalGroupView View => Rust.TerminalGroupView(Group);

    public TerminalSession? Active => Group.active is { } id ? sessions.GetValueOrDefault(id) : null;

    internal TerminalSession? Of(string id) => sessions.GetValueOrDefault(id);

    /// <summary>The surface shows: the first terminal of a project comes by itself, once.</summary>
    public void Show()
    {
        if (Project is { } p && !groups.ContainsKey(p.Id)) Apply(TerminalCommand.New);
    }

    internal void Apply(TerminalCommand command)
    {
        if (Project is not { } p) return;
        var before = Group;
        var change = Rust.TerminalGroupApply(before, command, p.Id);
        groups[p.Id] = change.group;
        if (change.opened is { } opened)
        {
            var session = sessions[opened] = new TerminalSession(app.Core, opened);
            session.Opened = OpenAsync(session, p.RootPath);
        }
        if (change.closed is { } closed)
        {
            sessions.Remove(closed);
            _ = app.Core.RequestAsync("DELETE", "/api/terminals/" + Uri.EscapeDataString(closed));
        }
        Changed?.Invoke();
        if (change.group.active is not null) FocusAsked?.Invoke();
    }

    public bool AsksBeforeClosing => app.Prefs.Bool(ConfirmKey);

    internal void Activate(string id)
    {
        if (Project is not { } p || Group.active == id || !Group.ids.Contains(id)) return;
        groups[p.Id] = Group with { active = id };
        Changed?.Invoke();
        FocusAsked?.Invoke();
    }

    private async Task OpenAsync(TerminalSession session, string folder)
    {
        var grid = session.Grid ?? First;
        var answer = await app.Core.PostAsync("/api/terminals", new { terminal_id = session.Id, cwd = folder, cols = grid.cols, rows = grid.rows });
        if (answer.Ok) session.Screen.ApplySnapshot(answer.Body);
        else app.Toasts.Show(ToastKind.Error, Texts.Terminal_OpenFailed, answer.Failure);
        session.Tell();
        // The panel was measured meanwhile.
        if (session.Grid is { } now && now != grid) await app.Core.PostAsync(session.Route("resize"), new { now.cols, now.rows });
    }

    /// <summary>The panel of a terminal has this grid now.</summary>
    internal async Task ResizeAsync(TerminalSession session, TerminalGrid grid)
    {
        if (session.Grid == grid) return;
        session.Grid = grid;
        await Task.Delay(ResizeDelay);
        // A window that is being resized: only the last size counts.
        if (session.Grid != grid || !session.Opened.IsCompleted) return;
        await app.Core.PostAsync(session.Route("resize"), new { grid.cols, grid.rows });
    }

    public Task ClearAsync(TerminalSession session) => app.Core.PostAsync(session.Route("clear"));

    /// <summary>"Run in terminal": the command is typed in the active terminal; one is opened when there is none.</summary>
    public async Task RunAsync(string command)
    {
        app.Shell.Panel = app.Shell.Panel.OpenTab("terminal");
        var fresh = Active is null;
        if (fresh) Apply(TerminalCommand.New);
        if (Active is not { } session) return;
        if (fresh)
        {
            await session.Opened;
            await Task.Delay(RunDelay);
        }
        session.Write(Rust.TerminalRunInput(command));
    }

    // The daemon

    /// <summary>On a thread of the core: the screens are brought up to date there, and drawn 30 times a second at most.</summary>
    private void Take(CoreEvent e)
    {
        if (e is CoreEvent.Stream { Name: "" } or CoreEvent.ConnectionChanged { State: CoreConnection.Online }) { app.Post(() => _ = ReadAgainAsync()); return; }
        if (e is not CoreEvent.Stream { Name: DiffEvent } s) return;
        string? id;
        try
        {
            using var json = JsonDocument.Parse(s.Json);
            id = json.RootElement.TryGetProperty("terminal_id", out var t) ? t.GetString() : null;
        }
        catch (JsonException) { return; }
        if (id is null) return;
        app.Post(() =>
        {
            if (!sessions.TryGetValue(id, out var session) || !session.Screen.ApplyDiff(s.Json)) return;
            dirty.Add(id);
            if (Interlocked.Exchange(ref waiting, 1) == 1) return;
            _ = FlushAsync();
        });
    }

    private async Task FlushAsync()
    {
        await Task.Delay(33);
        waiting = 0;
        var now = dirty.ToList();
        dirty.Clear();
        try { foreach (var id in now) sessions.GetValueOrDefault(id)?.Tell(); }
        catch (Exception e) when (e is not OutOfMemoryException) { app.Log($"terminal not drawn: {e}"); }
    }

    /// <summary>Events were missed: the screens are read whole. One the daemon no longer has is opened again.</summary>
    internal async Task ReadAgainAsync()
    {
        foreach (var session in sessions.Values.ToList())
        {
            if (!session.Opened.IsCompleted) continue;
            var answer = await app.Core.GetAsync(session.Route("snapshot"));
            if (answer.Ok && session.Screen.ApplySnapshot(answer.Body)) session.Tell();
            else if (answer.Status == 404 && groups.FirstOrDefault(g => g.Value.ids.Contains(session.Id)).Key is { } project
                && app.Core.Shell?.Projects.FirstOrDefault(p => p.Id == project) is { } p) session.Opened = OpenAsync(session, p.RootPath);
        }
    }
}
