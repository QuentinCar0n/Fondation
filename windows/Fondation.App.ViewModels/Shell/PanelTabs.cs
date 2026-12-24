namespace Fondation.App.Shell;

/// <summary>
/// The tabs of the right panel (PanelTabsModel.swift). Closing the last tab closes the panel, unless the
/// blank tab stays. The close key closes the active tab, then the blank one, then the empty panel, never
/// the window.
/// </summary>
public sealed record PanelTabs
{
    public IReadOnlyList<string> Tabs { get; init; } = [];
    public string Active { get; init; } = Fallback;
    public bool BlankShown { get; init; }
    public bool BlankActive { get; init; }
    public IReadOnlyList<string> Closed { get; init; } = [];
    public bool Open { get; init; }
    public bool Maximized { get; init; }

    /// <summary>The active surface when no tab is left: so that a toggle does not take it for an open one.</summary>
    public const string Fallback = "diff";

    /// <summary>The panel lists the surfaces: no tab, or the blank one.</summary>
    public bool ShowsLauncher => Tabs.Count == 0 || BlankActive;

    /// <summary>The surface on screen, or null.</summary>
    public string? Shown => Open && !ShowsLauncher ? Active : null;

    public PanelTabs Show(bool open) => this with
    {
        Open = open,
        Maximized = open && Maximized,
        // Opened again after its last tab was closed: Diff, not an empty panel.
        Tabs = open && Tabs.Count == 0 && !BlankShown ? [Fallback] : Tabs,
        Active = open && Tabs.Count == 0 && !BlankShown ? Fallback : Active,
    };

    /// <summary>Opens a surface, in place of the blank tab when it is chosen there.</summary>
    public PanelTabs OpenTab(string id) => this with
    {
        Tabs = Tabs.Contains(id) ? Tabs : [.. Tabs, id],
        Active = id,
        BlankShown = BlankShown && !BlankActive,
        BlankActive = false,
        Open = true,
    };

    public PanelTabs Select(string id) => Tabs.Contains(id) ? this with { Active = id, BlankActive = false } : this;

    public PanelTabs OpenBlank() => this with { BlankShown = true, BlankActive = true, Open = true };

    public PanelTabs SelectBlank() => BlankShown ? this with { BlankActive = true } : this;

    // What a closing does is the core's rule.

    private uniffi.fondation_client_core.PanelTabs Core => new([.. Tabs], Active, BlankShown, BlankActive, [.. Closed], Open);

    private PanelTabs With(uniffi.fondation_client_core.PanelTabs p) =>
        new() { Tabs = p.tabs, Active = p.active, BlankShown = p.blankTabShown, BlankActive = p.blankTabActive, Closed = p.closed, Open = p.panelOpen, Maximized = p.panelOpen && Maximized };

    public PanelTabs CloseTab(string id) => Tabs.Contains(id) ? With(Rust.PanelCloseTab(Core, id, Fallback)) : this;

    /// <summary>Each closed tab can be opened again.</summary>
    public PanelTabs CloseOthers(string id) => Closing(Tabs.Where(t => t != id));

    public PanelTabs CloseToRight(string id) => Closing(Tabs.SkipWhile(t => t != id).Skip(1));

    public PanelTabs CloseAll() => Closing(Tabs);

    private PanelTabs Closing(IEnumerable<string> ids) => ids.ToList().Aggregate(this, (p, id) => p.CloseTab(id));

    public PanelTabs CloseBlank() => With(Rust.PanelCloseBlankTab(Core));

    /// <summary>The close key; null when the panel is closed: the key is not for it.</summary>
    public PanelTabs? CloseCurrent() => Rust.PanelPerformClose(Core, Fallback) is { } next ? With(next) : null;

    public PanelTabs Reopen() => Closed.Count == 0 ? this : (this with { Closed = [.. Closed.SkipLast(1)] }).OpenTab(Closed[^1]);

    /// <summary>A command such as Terminal: Toggle: closes the panel when the surface shows, else opens it.</summary>
    public PanelTabs Toggle(string id) => Shown == id ? Show(false) : OpenTab(id);

    // Records compare their lists by reference.
    public bool Equals(PanelTabs? other) => other is not null && Active == other.Active && BlankShown == other.BlankShown
        && BlankActive == other.BlankActive && Open == other.Open && Maximized == other.Maximized
        && Tabs.SequenceEqual(other.Tabs) && Closed.SequenceEqual(other.Closed);

    public override int GetHashCode() => HashCode.Combine(Active, Open, Maximized, Tabs.Count, Closed.Count);
}
