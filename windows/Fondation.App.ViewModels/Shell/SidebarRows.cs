using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;

namespace Fondation.App.Shell;

/// <summary>
/// One row of the sidebar list. A row lives as long as its key: a new shell changes the rows in
/// place, so the list keeps its scroll position, its focus and the hovered row.
/// </summary>
public abstract class SidebarRow(string key) : ObservableObject
{
    public string Key { get; } = key;
}

/// <summary>"Projects".</summary>
public sealed class SectionRow(string title) : SidebarRow("section:" + title)
{
    public string Title { get; } = title;
}

/// <summary>A sentence where there is nothing to list.</summary>
public sealed class MessageRow(string text) : SidebarRow("message:" + text)
{
    public string Text { get; } = text;
}

/// <summary>A folder: a project, or the threads without one ("Chats").</summary>
public sealed partial class FolderRow(string id, IRelayCommand toggle) : SidebarRow("folder:" + id)
{
    public string Id { get; } = id;

    /// <summary>False for "Chats", the threads without a project.</summary>
    public bool IsProject => Id != SidebarViewModel.ChatsId;
    public IRelayCommand ToggleCommand { get; } = toggle;

    [ObservableProperty] public partial string Name { get; set; } = "";
    [ObservableProperty] public partial string Path { get; set; } = "";
    [ObservableProperty] public partial string Count { get; set; } = "";
    [ObservableProperty] public partial string Age { get; set; } = "";
    [ObservableProperty] public partial bool Collapsed { get; set; }
}

public sealed partial class ThreadRow(string id, bool isCard, IRelayCommand open)
    : SidebarRow((isCard ? "card:" : "slim:") + id)
{
    public string Id { get; } = id;

    /// <summary>A card (title, then project) in the flat list; one line in a folder.</summary>
    public bool IsCard { get; } = isCard;
    public IRelayCommand OpenCommand { get; } = open;

    [ObservableProperty, NotifyPropertyChangedFor(nameof(AccessibleName))] public partial string Title { get; set; } = "";
    [ObservableProperty, NotifyPropertyChangedFor(nameof(AccessibleName))] public partial string ProjectName { get; set; } = "";
    [ObservableProperty] public partial bool HasProject { get; set; }
    [ObservableProperty] public partial ThreadStatus Status { get; set; }

    /// <summary>The status word, or the age of a resting thread.</summary>
    [ObservableProperty] public partial string StatusText { get; set; } = "";
    [ObservableProperty] public partial string StatusHelp { get; set; } = "";
    [ObservableProperty] public partial bool IsSelected { get; set; }

    public string AccessibleName => $"{Title}, {ProjectName}";
}

/// <summary>"Show 4 more", "Show less" under a folder.</summary>
public sealed partial class MoreRow(string folderId, IRelayCommand toggle) : SidebarRow("more:" + folderId)
{
    public IRelayCommand ToggleCommand { get; } = toggle;

    [ObservableProperty] public partial string Text { get; set; } = "";
    [ObservableProperty] public partial bool Expanded { get; set; }
}

public static class Rows
{
    /// <summary>
    /// Makes <paramref name="list"/> hold <paramref name="wanted"/> in order with single inserts, moves
    /// and removals. The items are the same objects from one call to the next.
    /// </summary>
    public static void Sync<T>(ObservableCollection<T> list, IReadOnlyList<T> wanted) where T : class
    {
        var keep = wanted.ToHashSet(ReferenceEqualityComparer.Instance);
        for (var i = list.Count - 1; i >= 0; i--)
        {
            if (!keep.Contains(list[i])) list.RemoveAt(i);
        }
        for (var i = 0; i < wanted.Count; i++)
        {
            if (i < list.Count && ReferenceEquals(list[i], wanted[i])) continue;
            var at = -1;
            for (var j = i + 1; j < list.Count && at < 0; j++) if (ReferenceEquals(list[j], wanted[i])) at = j;
            if (at >= 0) list.Move(at, i); else list.Insert(i, wanted[i]);
        }
    }
}
