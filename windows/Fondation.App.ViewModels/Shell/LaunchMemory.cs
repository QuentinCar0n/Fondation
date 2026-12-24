using Fondation.App.Core;
using Fondation.App.Settings;
using uniffi.fondation_client_core;

namespace Fondation.App.Shell;

/// <summary>
/// After a crash the thread that was open opens again, once, on the same daemon (LaunchSession.swift). The
/// rules are the core's (<c>logic/settings/launch</c>).
/// </summary>
public sealed class LaunchMemory
{
    private readonly Prefs prefs;
    private readonly ShellViewModel shell;
    private readonly ICoreClient core;
    private readonly Action<string> log;
    private LaunchPlace? place;

    public LaunchMemory(AppModel app)
    {
        (prefs, shell, core, log) = (app.Prefs, app.Shell, app.Core, app.Log);
        Try(() => place = Rust.LaunchBegin(prefs.State).place);
        shell.ThreadChanged += (_, id) => Remember(id);
        shell.PropertyChanged += (_, e) => { if (e.PropertyName is nameof(ShellViewModel.Projects) or nameof(ShellViewModel.Link)) Restore(); };
        Restore();
    }

    /// <summary>The thread of a run that ended badly is about to open.</summary>
    public event Action<string>? Restoring;

    /// <summary>The app ends as the user asked.</summary>
    public void End() => Try(() => Rust.LaunchEndCleanly(prefs.State, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0));

    private void Remember(string? id)
    {
        // The user went somewhere: that is where they are.
        place = null;
        if (core.BaseUrl is { } url) Try(() => Rust.LaunchRemember(prefs.State, id, url.GetLeftPart(UriPartial.Authority)));
    }

    private void Restore()
    {
        if (place is not { } p || shell.Link.Phase != LinkPhase.Connected || core.BaseUrl is not { } url || core.Shell is not { } known) return;
        place = null;
        if (shell.HasThread || !Rust.LaunchCanRestore(p, url.GetLeftPart(UriPartial.Authority), [.. known.Threads.Select(t => t.Id)])) return;
        log("the last run did not end well: its thread opens again");
        Restoring?.Invoke(p.threadId);
        shell.Open(p.threadId);
    }

    private void Try(Action act)
    {
        try { act(); }
        catch (StateException e) { log($"launch state not kept: {e.GetType().Name}"); }
    }
}
