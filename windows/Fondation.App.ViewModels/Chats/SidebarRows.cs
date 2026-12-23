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

/// <summary>"Projects", "Pinned", "In messages".</summary>
/// <param name="target">The section a thread can be dropped on (<c>pinned</c>, <c>active</c>), or "": shown only during a drag.</param>
public sealed class SectionRow(string title, string target = "") : SidebarRow((target.Length > 0 ? "target:" : "section:") + title)
{
    public string Title { get; } = title;
    public string Target { get; } = target;
}

/// <summary>A sentence where there is nothing to list.</summary>
/// <param name="centered">In the middle of 64 pixels, else at the left.</param>
public sealed class MessageRow(string text, bool centered = false) : SidebarRow("message:" + text)
{
    public string Text { get; } = text;
    public bool Centered { get; } = centered;
}

/// <summary>What a button of the list looks like.</summary>
public enum ListButtonKind
{
    /// <summary>"Show all projects": words alone, in the middle.</summary>
    Plain,
    /// <summary>"Add project" with its border, under the words that say there is none.</summary>
    AddProject,
    /// <summary>"Archive settled", "Archived chats": an icon, the words, a count.</summary>
    Shelf,
}

public sealed partial class ButtonRow(string title, ListButtonKind kind, Action run) : SidebarRow("button:" + title)
{
    public string Title { get; } = title;
    public ListButtonKind Kind { get; } = kind;
    public Action Run { get; } = run;

    /// <summary>At the right, with an arrow; "": none.</summary>
    [ObservableProperty] public partial string Count { get; set; } = "";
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

/// <summary>The header of a group of threads.</summary>
public sealed partial class GroupRow(string name, string section, IRelayCommand toggle) : SidebarRow($"group:{section}:{name}")
{
    public string Name { get; } = name;
    public IRelayCommand ToggleCommand { get; } = toggle;

    [ObservableProperty] public partial bool Collapsed { get; set; }
    [ObservableProperty] public partial IReadOnlyList<string> ThreadIds { get; set; } = [];
}

/// <summary>Working, Snoozed, Settled: a line at the foot of the list that opens.</summary>
public sealed partial class ShelfRow(string id, string title, IRelayCommand toggle) : SidebarRow("shelf:" + id)
{
    public string Id { get; } = id;
    public string Title { get; } = title;
    public IRelayCommand ToggleCommand { get; } = toggle;

    [ObservableProperty] public partial string Count { get; set; } = "";
    [ObservableProperty] public partial bool Open { get; set; }
}

public enum ThreadRowKind
{
    /// <summary>A card, on the lines the user chose.</summary>
    Card,
    /// <summary>One line, in a project folder.</summary>
    Grouped,
    Snoozed,
    Settled,
}

/// <summary>What a row says of its thread; a new one draws the row again.</summary>
public sealed record ThreadFace(string Title, string ProjectName)
{
    public bool HasProject { get; init; }
    public ThreadStatus Status { get; init; }

    /// <summary>The status word, or the age of a resting thread.</summary>
    public string StatusText { get; init; } = "";
    public string StatusHelp { get; init; } = "";

    /// <summary>The open one, or part of a selection of several.</summary>
    public bool IsSelected { get; init; }
    public bool IsOpen { get; init; }
    public bool Unread { get; init; }
    public bool Pinned { get; init; }
    public bool Working { get; init; }

    /// <summary>Back from a snooze and not seen yet.</summary>
    public bool Woke { get; init; }

    /// <summary>A message waits in its composer, which is not the one on screen.</summary>
    public bool HasDraft { get; init; }
    public bool Renaming { get; init; }
    public bool Regenerating { get; init; }

    /// <summary>It works while the machine is low on memory: what the chip says, or "".</summary>
    public string MemoryHelp { get; init; } = "";

    /// <summary>When a snoozed one wakes, how long ago a settled one was settled.</summary>
    public string Moment { get; init; } = "";

    /// <summary>"" when only one machine is connected.</summary>
    public string Machine { get; init; } = "";
    public string Branch { get; init; } = "";

    /// <summary>The account it runs on, "" in the simple interface.</summary>
    public string ProviderId { get; init; } = "";
    public string ProviderLabel { get; init; } = "";
    public int Subagents { get; init; }

    /// <summary>The lines of a card, one under the other, their tokens between spaces.</summary>
    public string Lines { get; init; } = "";
}

/// <param name="section">Where a drop on the row puts a thread: <c>pinned</c>, <c>active</c>, or "" for nowhere.</param>
public sealed partial class ThreadRow(string id, ThreadRowKind kind, string section, IRelayCommand open)
    : SidebarRow($"{(kind == ThreadRowKind.Card ? "card" : kind == ThreadRowKind.Grouped ? "slim" : kind.ToString().ToLowerInvariant())}:{id}")
{
    public string Id { get; } = id;
    public ThreadRowKind Kind { get; } = kind;
    public string Section { get; internal set; } = section;

    /// <summary>A card (title, then project) in the flat list; else one line.</summary>
    public bool IsCard => Kind == ThreadRowKind.Card;
    public IRelayCommand OpenCommand { get; } = open;

    [ObservableProperty, NotifyPropertyChangedFor(nameof(AccessibleName))] public partial ThreadFace Face { get; set; } = new("", "");

    public string Title => Face.Title;
    public string ProjectName => Face.ProjectName;
    public bool HasProject => Face.HasProject;
    public ThreadStatus Status => Face.Status;
    public string StatusText => Face.StatusText;
    public string StatusHelp => Face.StatusHelp;
    public bool IsSelected => Face.IsSelected;
    public string AccessibleName => $"{Title}, {ProjectName}";
}

/// <summary>A message found by the search, under its thread.</summary>
public sealed class MessageHitRow : SidebarRow
{
    internal MessageHitRow(uniffi.fondation_client_core.MessageHit hit, string query, string key, IRelayCommand open) : base(key)
    {
        ThreadTitle = hit.threadTitle;
        Excerpt = Rust.SearchExcerpt(hit.snippet, hit.source, query);
        ThreadId = hit.threadId;
        OpenCommand = open;
    }

    public string ThreadId { get; }
    public string ThreadTitle { get; }
    internal uniffi.fondation_client_core.SearchExcerpt Excerpt { get; }
    public IRelayCommand OpenCommand { get; }
}

/// <summary>The new chat that is not sent yet.</summary>
public sealed partial class DraftRow() : SidebarRow("draft")
{
    [ObservableProperty] public partial DraftFace Face { get; set; } = new("", null, false);
}

/// <param name="Project">Null: a chat without a project.</param>
/// <param name="Selected">The new chat is on screen.</param>
public sealed record DraftFace(string Preview, Core.ProjectInfo? Project, bool Selected);

/// <summary>"Show 4 more", "Show less" under a folder or the settled threads.</summary>
public sealed partial class MoreRow(string folderId, IRelayCommand toggle) : SidebarRow("more:" + folderId)
{
    public string FolderId { get; } = folderId;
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
