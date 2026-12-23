using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Core;

namespace Fondation.App.Shell;

/// <summary>One item of the open thread; it lives as long as its id, and <see cref="Entry"/> changes in place.</summary>
public sealed partial class TimelineRow(TimelineEntry entry) : ObservableObject
{
    public string Id { get; } = entry.Id;

    [ObservableProperty, NotifyPropertyChangedFor(nameof(Text))] public partial TimelineEntry Entry { get; set; } = entry;

    public string Text => Entry.Text;
}

/// <summary>
/// The open thread: its items as the core gives them. What draws each one is registered by the areas.
/// </summary>
public sealed partial class ThreadPageViewModel(ICoreClient core, Action<string> log) : ObservableObject
{
    private readonly Dictionary<string, TimelineRow> known = [];

    public ObservableCollection<TimelineRow> Items { get; } = [];

    [ObservableProperty] public partial string? ThreadId { get; private set; }

    /// <summary>Why the thread shows nothing, or "".</summary>
    [ObservableProperty] public partial string Message { get; private set; } = "";

    public async Task OpenAsync(string? threadId)
    {
        ThreadId = threadId;
        known.Clear();
        Items.Clear();
        Message = "";
        if (threadId is null) return;
        Refresh(threadId);
        try
        {
            await core.OpenThreadAsync(threadId);
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            log($"thread not loaded: {e.GetType().Name}");
            if (ThreadId == threadId && Items.Count == 0) Message = "This thread could not be loaded.";
            return;
        }
        Refresh(threadId);
        if (ThreadId == threadId && Items.Count == 0) Message = "No messages yet";
    }

    /// <summary>Call on the UI thread when the core says that the timeline changed.</summary>
    public void Refresh(string threadId)
    {
        if (ThreadId != threadId) return;
        var rows = new List<TimelineRow>();
        foreach (var i in core.Timeline(threadId).Where(i => i.Text.Length > 0 && i.Type != "thread_created").OrderBy(i => i.Ordinal))
        {
            if (!known.TryGetValue(i.Id, out var row)) known[i.Id] = row = new TimelineRow(i);
            row.Entry = i;
            rows.Add(row);
        }
        Rows.Sync(Items, rows);
        if (rows.Count > 0) Message = "";
    }
}
