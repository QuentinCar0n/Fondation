using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;

namespace Fondation.App.Settings;

/// <summary>A line of the list of the settings: a place, a result of the search under it, or the word Advanced.</summary>
public sealed partial class SettingsNavLine : ObservableObject
{
    public required string Title { get; init; }
    public SettingsPlace? Place { get; init; }

    /// <summary>A result: the group it is in, and the row when it is a setting.</summary>
    public SettingsGroup? Group { get; init; }
    public string? Row { get; init; }

    /// <summary>A result the simple interface hides: it opens the switch that shows it.</summary>
    public bool IsAdvancedResult { get; init; }
    public string Hint { get; init; } = "";
    public bool IsPlace => Group is null && Place is not null;
    public bool IsResult => Group is not null;
    public bool IsHeader => Place is null;
    [ObservableProperty] public partial bool IsSelected { get; set; }

    public string AccessibleName => !IsResult ? Title
        : IsAdvancedResult ? Texts.Settings_AdvancedResult.Fill(("name", Title))
        : Texts.Settings_ResultIn.Fill(("name", Title), ("page", Place!.Title));
}

/// <summary>Where the settings sheet is, and its search (SettingsRootView). Lives on the UI thread.</summary>
public sealed partial class SettingsNavViewModel : ObservableObject
{
    public const string ModeKey = "fondation.ui.mode";
    private readonly Prefs prefs;

    public SettingsNavViewModel(Prefs prefs)
    {
        this.prefs = prefs;
        Current = SettingsMap.Places[1];
        Refresh();
        prefs.Changed += key => { if (key == ModeKey) { OnPropertyChanged(nameof(Advanced)); OnPropertyChanged(nameof(Groups)); Refresh(); } };
    }

    public bool Advanced => Rust.IsAdvancedMode(prefs.State);

    [ObservableProperty] public partial string Search { get; set; } = "";
    [ObservableProperty, NotifyPropertyChangedFor(nameof(Groups))] public partial SettingsPlace Current { get; private set; }

    public ObservableCollection<SettingsNavLine> Lines { get; } = [];
    public bool NothingFound => Lines.Count == 0;

    /// <summary>The groups of the open place, in order.</summary>
    public IReadOnlyList<SettingsGroup> Groups
    {
        get
        {
            var shown = Current.Members(Advanced);
            return [.. (shown.Length > 0 ? shown : Current.Full).Select(s => SettingsMap.Group(s)!)];
        }
    }

    /// <summary>Raised with the group and the row to bring into view.</summary>
    public event Action<SettingsGroup?, string?>? Target;

    /// <summary>A page by its link; false for an unknown one.</summary>
    public bool Open(string slug)
    {
        if (SettingsMap.Find(slug, Advanced) is not { } found) return false;
        Go(found.Place, found.Group);
        return true;
    }

    public void Go(SettingsPlace place, SettingsGroup? group = null, string? row = null)
    {
        Current = place;
        foreach (var l in Lines) l.IsSelected = l.IsPlace && l.Place == place;
        Target?.Invoke(group, row);
    }

    public void Go(SettingsNavLine line)
    {
        if (line.IsAdvancedResult) Go(SettingsMap.Places.First(p => p.Slug == "about"), SettingsMap.Group("about"), Texts.Settings_ShowAdvanced);
        else if (line.Place is { } place) Go(place, line.Group, line.Row);
    }

    /// <summary>Enter in the search field.</summary>
    public void GoFirst()
    {
        if (Lines.FirstOrDefault(l => l.IsPlace) is { } first) Go(first);
    }

    partial void OnSearchChanged(string value) => Refresh();

    private void Refresh()
    {
        Lines.Clear();
        foreach (var l in Search.Trim() is { Length: > 0 } q ? Find(q) : All()) Lines.Add(l);
        foreach (var l in Lines) l.IsSelected = l.IsPlace && l.Place == Current;
        OnPropertyChanged(nameof(NothingFound));
    }

    private IEnumerable<SettingsNavLine> All()
    {
        foreach (var p in SettingsMap.Places.Where(p => !p.Advanced)) yield return new() { Title = p.Title, Place = p };
        if (!Advanced) yield break;
        yield return new() { Title = Texts.Settings_Advanced };
        foreach (var p in SettingsMap.Places.Where(p => p.Advanced)) yield return new() { Title = p.Title, Place = p };
    }

    private IEnumerable<SettingsNavLine> Find(string q)
    {
        bool Has(string text) => text.Contains(q, StringComparison.CurrentCultureIgnoreCase);
        var advanced = Advanced;
        foreach (var place in SettingsMap.Places)
        {
            var results = new List<SettingsNavLine>();
            var first = true;
            foreach (var g in place.Full.Select(s => SettingsMap.Group(s)!))
            {
                var title = advanced ? g.NavTitle : g.SimpleNavTitle;
                var hidden = !advanced && !SettingsMap.Places.Any(p => p.Simple.Contains(g.Slug));
                if (!first && (Has(title) || Has(g.Name)))
                {
                    results.Add(new() { Title = title, Place = place, Group = g, IsAdvancedResult = hidden });
                }
                first = false;
                foreach (var k in g.Keywords.Where(k => Has(k) && !k.Equals(title, StringComparison.CurrentCultureIgnoreCase)))
                {
                    if (results.Any(r => r.Title == k)) continue;
                    var behind = !advanced && (hidden || g.SimpleKeywords?.Contains(k) == false);
                    results.Add(new()
                    {
                        Title = k, Place = place, Group = g, Row = k, IsAdvancedResult = behind,
                        Hint = behind ? Texts.Settings_AdvancedSetting : place.Members(advanced).Length > 1 ? title : "",
                    });
                }
            }
            if (results.Count == 0 && !Has(place.Title) && !place.Full.Select(s => SettingsMap.Group(s)!).Any(g => Has(g.NavTitle) || Has(g.Name))) continue;
            yield return new() { Title = place.Title, Place = place, Hint = !advanced && place.Advanced ? Texts.Settings_Advanced : "" };
            foreach (var r in results) yield return r;
        }
    }
}
