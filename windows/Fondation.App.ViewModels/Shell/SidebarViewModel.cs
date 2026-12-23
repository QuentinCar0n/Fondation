using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using Fondation.App.Core;
using Fondation.App.Settings;

namespace Fondation.App.Shell;

/// <summary>
/// The list of the sidebar, from the core's shell snapshot. Two layouts, as on the Mac: one flat list
/// of cards (the default), or project folders with their threads. Lives on the UI thread.
/// </summary>
public sealed partial class SidebarViewModel : ObservableObject
{
    // The Mac's: 3 threads in a project folder and 5 chats, then "Show N more".
    public const int FolderPreview = 3, ChatsPreview = 5;
    public const string ChatsId = "__chats__";

    /// <summary>The Mac's "Boring sidebar": threads in project folders instead of one flat list.</summary>
    public const string FoldersKey = "pref.labs.boringSidebar";

    private readonly SettingsStore settings;
    private readonly Prefs prefs;
    private readonly Action<string> open;
    private readonly Func<long> now;
    private readonly HashSet<string> expanded = [];
    private readonly Dictionary<string, SidebarRow> known = [];
    private ShellInfo? shell;
    private string? selectedId;

    public SidebarViewModel(SettingsStore settings, Prefs prefs, Action<string> open, Func<long> now)
    {
        this.settings = settings;
        this.prefs = prefs;
        this.open = open;
        this.now = now;
        Refresh();
    }

    public ObservableCollection<SidebarRow> Rows { get; } = [];

    [ObservableProperty] public partial string Search { get; set; } = "";

    /// <summary>Number of the threads put aside. The core gives no list of them.</summary>
    [ObservableProperty] public partial string SettledCount { get; set; } = "";

    /// <summary>The first thread of the list, for Enter in the search field.</summary>
    public string? FirstThreadId => Rows.OfType<ThreadRow>().FirstOrDefault()?.Id;

    /// <summary>Every thread in the order of the list, also those behind "Show more" and in closed folders.</summary>
    public IReadOnlyList<string> ThreadOrder { get; private set; } = [];

    public void Show(ShellInfo? next)
    {
        shell = next;
        Refresh();
    }

    public void Select(string? threadId)
    {
        selectedId = threadId;
        foreach (var row in Rows.OfType<ThreadRow>()) row.IsSelected = row.Id == threadId;
    }

    /// <summary>
    /// Builds the rows again from what is known. Also called every half minute: ages move on, and
    /// "Done" turns to an age.
    /// </summary>
    public void Refresh()
    {
        ThreadOrder = Order();
        SettledCount = shell?.SettledCount.ToString() ?? "";
        var rows = Build().ToList();
        known.Clear();
        foreach (var r in rows) known[r.Key] = r;
        Shell.Rows.Sync(Rows, rows);
    }

    partial void OnSearchChanged(string value) => Refresh();

    /// <summary>Not those of the bots; the pinned ones first.</summary>
    private List<ThreadInfo> Listed() =>
        [.. (shell?.Threads ?? []).Where(t => !ProjectInfo.IsBotProject(t.ProjectId)).OrderByDescending(t => t.Full.pinned)];

    private IReadOnlyList<string> Order()
    {
        var threads = Listed();
        if (!prefs.Bool(FoldersKey)) return [.. threads.Select(t => t.Id)];
        var known = (shell?.Projects ?? []).Where(p => p.Id != ProjectInfo.NoProjectId).Select(p => p.Id).ToHashSet();
        bool InFolder(ThreadInfo t) => t.ProjectId is { } id && known.Contains(id);
        return [.. threads.Where(t => !InFolder(t)).Concat(threads.Where(InFolder).GroupBy(t => t.ProjectId)
            .OrderByDescending(g => g.Max(t => t.UpdatedAtMs)).SelectMany(g => g)).Select(t => t.Id)];
    }

    private IEnumerable<SidebarRow> Build()
    {
        if (shell is null) return [Known("message:Connecting to fondationd…", () => new MessageRow("Connecting to fondationd…"))];
        var threads = Listed();
        var projects = shell.Projects
            .Where(p => p.Id != ProjectInfo.NoProjectId && !ProjectInfo.IsBotProject(p.Id)).ToDictionary(p => p.Id);

        var query = Search.Trim();
        if (query.Length > 0)
        {
            var hits = threads.Where(t => t.Title.Contains(query, StringComparison.CurrentCultureIgnoreCase)
                || (ProjectOf(t, projects)?.Name.Contains(query, StringComparison.CurrentCultureIgnoreCase) ?? false)).ToList();
            return hits.Count == 0 ? [Message("No matching threads")] : hits.Select(t => Thread(t, projects, true));
        }
        if (threads.Count == 0) return [Message(projects.Count == 0 ? "No projects yet" : "No threads yet")];
        return prefs.Bool(FoldersKey) ? Folders(threads, projects) : threads.Select(t => Thread(t, projects, true));
    }

    private IEnumerable<SidebarRow> Folders(List<ThreadInfo> threads, Dictionary<string, ProjectInfo> projects)
    {
        var chats = threads.Where(t => ProjectOf(t, projects) is null).ToList();
        if (chats.Count > 0)
        {
            foreach (var r in Folder(ChatsId, "Chats", "", chats, projects, ChatsPreview)) yield return r;
        }
        // The latest thread first; a project without a thread has no folder.
        var folders = threads.Where(t => ProjectOf(t, projects) is not null).GroupBy(t => t.ProjectId!)
            .OrderByDescending(g => g.Max(t => t.UpdatedAtMs)).ToList();
        if (folders.Count > 0) yield return Known("section:Projects", () => new SectionRow("Projects"));
        foreach (var g in folders)
        {
            var p = projects[g.Key];
            foreach (var r in Folder(p.Id, p.Name, p.RootPath, [.. g], projects, FolderPreview)) yield return r;
        }
    }

    private IEnumerable<SidebarRow> Folder(
        string id, string name, string path, List<ThreadInfo> threads, Dictionary<string, ProjectInfo> projects, int preview)
    {
        var folder = Known("folder:" + id, () => new FolderRow(id, new RelayCommand(() => ToggleFolder(id))));
        folder.Name = name;
        folder.Path = path;
        folder.Count = threads.Count.ToString();
        folder.Age = ThreadStatuses.Age(threads.Max(t => t.UpdatedAtMs), now());
        folder.Collapsed = settings.Current.CollapsedFolders.Contains(id);
        yield return folder;
        if (folder.Collapsed) yield break;

        var all = expanded.Contains(id);
        foreach (var t in all ? threads : threads.Take(preview)) yield return Thread(t, projects, false);
        if (threads.Count <= preview) yield break;
        var more = Known("more:" + id, () => new MoreRow(id, new RelayCommand(() => ToggleMore(id))));
        more.Expanded = all;
        more.Text = all ? "Show less" : $"Show {threads.Count - preview} more";
        yield return more;
    }

    private ThreadRow Thread(ThreadInfo t, Dictionary<string, ProjectInfo> projects, bool card)
    {
        var row = Known((card ? "card:" : "slim:") + t.Id, () => new ThreadRow(t.Id, card, new RelayCommand(() => open(t.Id))));
        var project = ProjectOf(t, projects);
        var status = ThreadStatuses.Of(t.Status, t.UpdatedAtMs, now());
        var age = ThreadStatuses.Age(t.UpdatedAtMs, now());
        row.Title = t.Title;
        row.ProjectName = project?.Name ?? "No project";
        row.HasProject = project is not null;
        row.Status = status;
        row.StatusText = status == ThreadStatus.Age ? age : ThreadStatuses.Word(status);
        row.StatusHelp = status == ThreadStatus.Age ? "" : $"{row.StatusText} · {age}";
        row.IsSelected = t.Id == selectedId;
        return row;
    }

    private MessageRow Message(string text) => Known("message:" + text, () => new MessageRow(text));

    private T Known<T>(string key, Func<T> make) where T : SidebarRow => known.TryGetValue(key, out var r) && r is T row ? row : make();

    private static ProjectInfo? ProjectOf(ThreadInfo t, Dictionary<string, ProjectInfo> projects) =>
        t.ProjectId is { } id ? projects.GetValueOrDefault(id) : null;

    private void ToggleFolder(string id)
    {
        settings.Update(s => s with
        {
            CollapsedFolders = s.CollapsedFolders.Contains(id) ? [.. s.CollapsedFolders.Where(f => f != id)] : [.. s.CollapsedFolders, id],
        });
        Refresh();
    }

    private void ToggleMore(string id)
    {
        if (!expanded.Remove(id)) expanded.Add(id);
        Refresh();
    }
}
