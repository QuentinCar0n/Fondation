using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Surfaces;

/// <summary>Which surfaces the right panel offers, in which order, and why one cannot be opened now (PanelSurfaceAvailability).</summary>
public sealed class SurfaceOffer
{
    private readonly AppModel app;
    private readonly ProjectFacts facts;

    public SurfaceOffer(AppModel app, ProjectFacts facts)
    {
        (this.app, this.facts) = (app, facts);
        facts.Changed += () => Changed?.Invoke();
        app.Shell.PropertyChanged += (_, e) => { if (e.PropertyName is nameof(ShellViewModel.ActiveProject) or nameof(ShellViewModel.Current) or nameof(ShellViewModel.ThreadId)) Changed?.Invoke(); };
    }

    /// <summary>What can be opened may be another.</summary>
    public event Action? Changed;

    /// <summary>"Mute tab": the page of the preview makes no sound.</summary>
    public bool BrowserMuted
    {
        get;
        set { field = value; Changed?.Invoke(); }
    }

    public const string DevicesKey = "pref.devices.hub", DeviceId = "mdevice", DeviceNameKey = "panel.deviceTabName";

    /// <summary>The order of the Mac; those of the extensions come after.</summary>
    private static readonly string[] Order = ["diff", "files", "terminal", "browser", "pr", "linked", DeviceId, "sidechat", "agents"];

    /// <summary>The list of the blank tab, which is that of the keys too.</summary>
    public IReadOnlyList<string> Offered(IEnumerable<(string Id, bool Advanced)> surfaces)
    {
        static int Place(string id) => Array.IndexOf(Order, id) is >= 0 and var i ? i : Order.Length;
        return Rust.OfferedSurfaces([.. surfaces.OrderBy(s => Place(s.Id)).Select(s => new PanelSurface(s.Id, s.Advanced, s.Id == DeviceId))], Rust.IsAdvancedMode(app.Prefs.State), app.Prefs.Bool(DevicesKey));
    }

    /// <summary>The pull requests and issues that two of the surfaces wait for: the card of the details may never have been open.</summary>
    public Task ReadAsync() => facts.ReadListsAsync();

    /// <summary>Null: it can be opened.</summary>
    public string? Reason(string id)
    {
        var shell = app.Shell;
        var project = shell.ActiveProject is { Id: not Core.ProjectInfo.NoProjectId };
        return id switch
        {
            "terminal" or "files" => project ? null : Texts.Panel_NeedsProject,
            // While git has not answered, the changes are not held back.
            "diff" => project && facts.Git?.IsRepository != false ? null : Texts.Panel_NeedsGit,
            "pr" => facts.PullRequests.Any(p => p.HeadRef == (shell.Current?.Full.branch ?? facts.Git?.Branch)) ? null : Texts.Panel_NoPullRequest,
            "linked" => facts.PullRequests.Count + facts.Issues.Count > 0 ? null : Texts.Panel_NoLinked,
            "sidechat" => shell.Current?.Full.lastSeq > 0 ? null : Texts.Panel_NeedsMessage,
            DeviceId => app.Core.Shell?.Machine is { Capabilities: { Count: > 0 } known } && !known.Contains(Devices.DevicesModel.Feature) ? Texts.Device_Unavailable : null,
            "agents" => shell.HasThread ? null : Texts.Panel_NeedsThread,
            _ => null,
        };
    }

    /// <summary>The name of a page on its tab: 18 characters at most.</summary>
    public static string Short(string title)
    {
        var letters = new System.Globalization.StringInfo(title);
        return letters.LengthInTextElements > 18 ? letters.SubstringByTextElements(0, 17) + "…" : title;
    }
}
