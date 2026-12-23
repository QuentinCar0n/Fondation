using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;

namespace Fondation.App.Palette;

/// <summary>A row of the palette. <see cref="Run"/>, or <see cref="Sections"/> of a submenu.</summary>
public sealed record PaletteEntry(string Id, string Title)
{
    /// <summary>In bold after the title: "New chat in <b>web-shop</b>".</summary>
    public string? Bold { get; init; }
    public string? Description { get; init; }

    /// <summary>The name of an <c>AppIcon</c>.</summary>
    public string Icon { get; init; } = "Command";

    /// <summary>A project row shows the icon of this project instead.</summary>
    public string? ProjectName { get; init; }
    public string? Shortcut { get; init; }
    public string? Badge { get; init; }

    /// <summary>Words that find the row and do not show.</summary>
    public IReadOnlyList<string> Terms { get; init; } = [];

    /// <summary>Left out in the simple interface.</summary>
    public bool Advanced { get; init; }
    public Action? Run { get; init; }
    public Func<IReadOnlyList<PaletteSection>>? Sections { get; init; }

    public string Label => Bold is null ? Title : $"{Title} {Bold}";
    public bool IsSubmenu => Sections is not null;

    internal string Haystack => string.Join(' ', [Title, Bold ?? "", Badge ?? "", .. Terms]);
}

public sealed record PaletteSection(string Label, IReadOnlyList<PaletteEntry> Items)
{
    /// <summary>The rows the query finds. The rule is the core's.</summary>
    public PaletteSection Matching(string query) =>
        this with { Items = [.. Rust.PaletteMatches(query, [.. Items.Select(i => i.Haystack)]).Select(i => Items[(int)i])] };
}

/// <summary>A line of the list on screen: the label of a section, or an entry.</summary>
public sealed partial class PaletteLine(PaletteEntry? entry, string? label) : ObservableObject
{
    public PaletteEntry? Entry { get; } = entry;
    public string? Label { get; } = label;
    [ObservableProperty] public partial bool Highlighted { get; set; }
}

/// <summary>
/// The command palette (Palette.swift): a query, sections of rows, submenus, a highlighted row that the
/// arrows move. <paramref name="root"/> gives the sections for a query, already filtered;
/// <paramref name="searchMessages"/> is asked at each change and tells when its answer is there.
/// </summary>
public sealed partial class PaletteViewModel(
    Func<string, IReadOnlyList<PaletteSection>> root, Func<string, Task>? searchMessages, Action close) : ObservableObject
{
    private readonly Stack<(string Title, Func<IReadOnlyList<PaletteSection>> Sections)> open = new();
    private int highlight;

    [ObservableProperty] public partial string Query { get; set; } = "";
    [ObservableProperty] public partial bool Searching { get; private set; }

    /// <summary>The title of the open submenu, or null at the root.</summary>
    [ObservableProperty] public partial string? Submenu { get; private set; }

    public ObservableCollection<PaletteLine> Lines { get; } = [];

    public PaletteEntry? Current => Rows.ElementAtOrDefault(highlight)?.Entry;
    public bool ShowsNothingFound => !Searching && Lines.Count == 0;

    private IEnumerable<PaletteLine> Rows => Lines.Where(l => l.Entry is not null);

    /// <summary>Raised when the highlighted row must be brought into view.</summary>
    public event Action<PaletteLine>? Moved;

    /// <summary>Starts empty at the root, or in a submenu.</summary>
    public void Start(string? title = null, Func<IReadOnlyList<PaletteSection>>? sections = null)
    {
        open.Clear();
        if (title is not null && sections is not null) open.Push((title, sections));
        Reset();
    }

    public void Move(int by)
    {
        var rows = Rows.ToList();
        if (rows.Count == 0) return;
        Highlight(rows[(highlight + by + rows.Count) % rows.Count]);
        Moved?.Invoke(rows[highlight]);
    }

    public void Highlight(PaletteLine line)
    {
        var rows = Rows.ToList();
        var at = rows.IndexOf(line);
        if (at < 0) return;
        highlight = at;
        for (var i = 0; i < rows.Count; i++) rows[i].Highlighted = i == at;
        OnPropertyChanged(nameof(Current));
    }

    public void RunCurrent()
    {
        if (Current is { } entry) Run(entry);
    }

    /// <summary>Closes the palette, then does it; a submenu opens in place.</summary>
    public void Run(PaletteEntry entry)
    {
        if (entry.Sections is { } sections)
        {
            open.Push((entry.Label, sections));
            Reset();
            return;
        }
        close();
        entry.Run?.Invoke();
    }

    /// <summary>Escape: out of the submenu, else closes.</summary>
    public void Escape()
    {
        if (!Pop()) close();
    }

    /// <summary>Backspace; false when the field must have it.</summary>
    public bool Backspace() => Query.Length == 0 && Pop();

    public bool Pop()
    {
        if (open.Count == 0) return false;
        open.Pop();
        Reset();
        return true;
    }

    private void Reset()
    {
        Submenu = open.Count > 0 ? open.Peek().Title : null;
        if (Query.Length > 0) Query = "";
        else Refresh(true);
    }

    async partial void OnQueryChanged(string value)
    {
        var asks = open.Count == 0 && searchMessages is not null && value.Trim().Length > 0;
        Searching = asks;
        Refresh(true);
        if (!asks) return;
        await searchMessages!(value);
        // An answer to an older query says nothing about this one.
        if (Query != value) return;
        Searching = false;
        Refresh(false);
    }

    private void Refresh(bool first)
    {
        var sections = open.Count > 0 ? open.Peek().Sections().Select(s => s.Matching(Query)) : root(Query);
        var lines = new List<PaletteLine>();
        foreach (var s in sections.Where(s => s.Items.Count > 0))
        {
            lines.Add(new PaletteLine(null, s.Label));
            lines.AddRange(s.Items.Select(i => new PaletteLine(i, null)));
        }
        Lines.Clear();
        foreach (var l in lines) Lines.Add(l);
        var rows = Rows.ToList();
        highlight = first ? 0 : Math.Clamp(highlight, 0, Math.Max(0, rows.Count - 1));
        if (rows.Count > 0) Highlight(rows[highlight]);
        OnPropertyChanged(nameof(Current));
        OnPropertyChanged(nameof(ShowsNothingFound));
    }
}
