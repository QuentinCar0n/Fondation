using System.Collections.ObjectModel;
using System.Text.Json;
using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using Fondation.App.Chats;
using Fondation.App.Core;
using Fondation.App.Settings;
using uniffi.fondation_client_core;

namespace Fondation.App.Shell;

/// <summary>
/// The list of the sidebar. Which thread is in which section and the order are the core's
/// (<c>logic/threads/sidebar</c>); this class keeps what is open, chosen and searched, and makes the rows. Two
/// layouts, as on the Mac: one flat list of cards (the default), or project folders with their threads. Lives on
/// the UI thread.
/// </summary>
public sealed partial class SidebarViewModel : ObservableObject
{
    // The Mac's: 3 threads in a project folder and 5 chats, then "Show N more"; settled threads by 25.
    public const int FolderPreview = 3, ChatsPreview = 5, SettledPage = 25, MostHits = 12;
    public const string ChatsId = "__chats__";

    /// <summary>The Mac's "Boring sidebar": threads in project folders instead of one flat list.</summary>
    public const string FoldersKey = "pref.labs.boringSidebar";
    public const string ScopeKey = "fondation.sidebar.scope", CollapsedKey = "sidebar.collapsedFolders", RecentKey = "fondation.sidebar.recentSearches",
        LayoutKey = "pref.appearance.sidebarRowLayout", ManualOrderKey = "pref.projectOrderManual", TwoLinesKey = "pref.labs.boringSidebarMultilineRows";

    /// <summary>The settings that change the list.</summary>
    private static readonly string[] Watched =
        [FoldersKey, ScopeKey, LayoutKey, ManualOrderKey, TwoLinesKey, "pref.projectOrder", "pref.workingSection", "pref.timeFormat", SettingsNavViewModel.ModeKey];

    private readonly Prefs prefs;
    private readonly Action<string> open;
    private readonly Func<long> now;
    private readonly HashSet<string> expanded = [], collapsedGroups = [], regenerating = [];
    private readonly Dictionary<string, SidebarRow> known = [];
    private Dictionary<string, ThreadView> threads = [];
    private Dictionary<string, ProjectInfo> projects = [];
    private HashSet<string> drafts = [];
    private ShellInfo? shell;
    private string? selectedId;

    public SidebarViewModel(Prefs prefs, Action<string> open, Func<long> now)
    {
        this.prefs = prefs;
        this.open = open;
        this.now = now;
        Refresh();
    }

    /// <summary>The upper part of the list.</summary>
    public ObservableCollection<SidebarRow> Rows { get; } = [];

    /// <summary>The foot of the list: Working, Snoozed, Settled, Archived chats.</summary>
    public ObservableCollection<SidebarRow> Shelves { get; } = [];

    [ObservableProperty] public partial string Search { get; set; } = "";

    /// <summary>Number of the threads put aside.</summary>
    [ObservableProperty] public partial string SettledCount { get; set; } = "";

    /// <summary>The first thread of the list, for Enter in the search field.</summary>
    public string? FirstThreadId => Rows.OfType<ThreadRow>().FirstOrDefault()?.Id;

    /// <summary>Every thread in the order of the list, also those behind "Show more" and in closed folders.</summary>
    public IReadOnlyList<string> ThreadOrder { get; private set; } = [];

    /// <summary>Those a click with Shift goes through.</summary>
    public IReadOnlyList<string> ClickOrder { get; private set; } = [];

    /// <summary>The last sections the core gave.</summary>
    internal SidebarSections Sections { get; private set; } = new([], [], [], [], [], [], [], [], [], []);

    /// <summary>The projects in the order of the folders and of the menus.</summary>
    public IReadOnlyList<ProjectInfo> Projects { get; private set; } = [];

    /// <summary>The daemon answers.</summary>
    public bool Online { get; set; }

    // What the list needs from outside the shell; ChatsViewModel fills it and calls Refresh.
    internal IReadOnlyList<ThreadView> Settled { get; set; } = [];
    public IReadOnlyList<string> Archived
    {
        get;
        set
        {
            if (field.SequenceEqual(value)) return;
            field = value;
            ArchivedChanged?.Invoke();
        }
    } = [];

    /// <summary>A thread went in the archive or came out: the open one may be it.</summary>
    public event Action? ArchivedChanged;
    public IReadOnlyList<string> BotHomes { get; set; } = [];
    internal IReadOnlyList<MessageHit> Hits { get; set; } = [];

    /// <summary>Other machines are connected: each row says which one it is on.</summary>
    public bool SeveralMachines { get; set; }
    public bool LowMemory { get; set; }
    public Func<string, string> ProviderLabel { get; set; } = id => id;

    /// <summary>The new chat that is written and not sent, or null.</summary>
    public DraftFace? Draft { get; set; }

    /// <summary>"" while nothing is dragged; else the thread.</summary>
    public string Dragged { get; private set; } = "";
    public string? Renaming { get; private set; }
    public SettledMore MoreSettled { get; set; } = SettledMore.Ready;
    public int SettledLimit { get; set; } = SettledPage;

    /// <summary>The chosen rows; empty with one alone open.</summary>
    public IReadOnlySet<string> Selection => selection;
    private readonly HashSet<string> selection = [];
    private string? anchor;

    public Action LoadMoreSettled { get; set; } = () => { };
    public Action<bool> SettledOpened { get; set; } = _ => { };
    public Action ArchiveSettled { get; set; } = () => { };
    public Action ShowArchived { get; set; } = () => { };
    public Action AddProject { get; set; } = () => { };

    public bool Advanced => Rust.IsAdvancedMode(prefs.State);
    public bool Folders => prefs.Bool(FoldersKey);
    public string Scope => prefs.Text(ScopeKey) is { Length: > 0 } s ? s : "all";
    public ProjectInfo? ScopedProject => projects.GetValueOrDefault(Scope);
    public bool CanOrderProjects => prefs.Text("pref.projectOrder") == "manual";
    public bool WorkingOpen { get; private set; }
    public bool SnoozedOpen { get; private set; }
    public bool SettledOpen { get; private set; }

    internal ThreadView? Thread(string id) => threads.GetValueOrDefault(id) ?? Settled.FirstOrDefault(t => t.id == id);

    public ProjectInfo? ProjectOf(string? id) => id is null ? null : projects.GetValueOrDefault(id);

    public static bool Follows(string pref) => Watched.Contains(pref);

    public void SetScope(string scope)
    {
        prefs.Set(ScopeKey, scope);
        Refresh();
    }

    public void Show(ShellInfo? next)
    {
        shell = next;
        Refresh();
    }

    public void Select(string? threadId)
    {
        selectedId = threadId;
        Refresh();
    }

    // Clicks

    /// <summary>Ctrl adds or removes the row, Shift takes the range, neither opens the thread. The last two of the advanced interface only.</summary>
    public void Click(string id, bool ctrl = false, bool shift = false)
    {
        if (Advanced && ctrl)
        {
            if (selection.Count == 0 && selectedId is { } here && here != id) selection.Add(here);
            if (!selection.Remove(id)) selection.Add(id);
            anchor = id;
        }
        else if (Advanced && shift)
        {
            var order = ClickOrder.ToList();
            var (a, b) = (order.IndexOf(anchor ?? selectedId ?? id), order.IndexOf(id));
            if (a >= 0 && b >= 0)
            {
                selection.Clear();
                selection.UnionWith(order[Math.Min(a, b)..(Math.Max(a, b) + 1)]);
            }
        }
        else
        {
            selection.Clear();
            anchor = id;
            open(id);
        }
        Refresh();
    }

    public void ClearSelection()
    {
        selection.Clear();
        anchor = null;
        Refresh();
    }

    public void Unselect(IEnumerable<string> ids)
    {
        selection.ExceptWith(ids);
        Refresh();
    }

    public void StartRename(string? id)
    {
        Renaming = id;
        Refresh();
    }

    public void Drag(string id)
    {
        if (Dragged == id) return;
        Dragged = id;
        Refresh();
    }

    public void SetRegenerating(string id, bool on)
    {
        if (on) regenerating.Add(id); else regenerating.Remove(id);
        Refresh();
    }

    public bool IsRegenerating(string id) => regenerating.Contains(id);

    /// <summary>A renamed group starts open.</summary>
    public void OpenGroup(string name) => collapsedGroups.Remove(name);

    // Searches

    public IReadOnlyList<string> RecentSearches
    {
        get
        {
            try { return JsonSerializer.Deserialize<string[]>(prefs.Text(RecentKey)) ?? []; }
            catch (JsonException) { return []; }
        }
    }

    public void RememberSearch() => prefs.Set(RecentKey, Rust.RememberSidebarSearch(prefs.Text(RecentKey), Search));

    public void ClearSearchHistory() => prefs.Set(RecentKey, "[]");

    partial void OnSearchChanged(string value)
    {
        Hits = [];
        Refresh();
    }

    // Rows

    /// <summary>
    /// Builds the rows again from what is known. Also called every 5 seconds: ages move on, "Done" turns to an
    /// age, a snoozed thread comes back.
    /// </summary>
    public void Refresh()
    {
        threads = (shell?.Threads ?? []).DistinctBy(t => t.Id).ToDictionary(t => t.Id, t => t.Full);
        projects = (shell?.Projects ?? []).Where(p => p.Id != ProjectInfo.NoProjectId && !ProjectInfo.IsBotProject(p.Id)).DistinctBy(p => p.Id).ToDictionary(p => p.Id);
        drafts = [.. Rust.ThreadsWithDraft(prefs.State)];
        var views = (shell?.Projects ?? []).Select(p => p.Full).ToList();
        List<ThreadSortKey> keys = [.. threads.Values.Concat(Settled).Select(t => new ThreadSortKey(t.id, t.projectId ?? "", t.updatedAtMs, t.pinOrder, t.activeOrder))];
        var order = Rust.SidebarProjects(views, keys, prefs.Text("pref.projectOrder"), prefs.Text(ManualOrderKey));
        Projects = [.. order.Select(id => projects[id])];
        Sections = Rust.SidebarSections(new SidebarFacts(
            threads: [.. threads.Values], projects: views, projectOrder: order, archived: [.. Archived], botHomes: [.. BotHomes], scope: Scope,
            draftProject: Draft?.Project?.Id, folders: Folders, workingSection: prefs.Bool("pref.workingSection"), groups: Advanced, nowMs: now()));

        IEnumerable<string> Of(IEnumerable<SidebarEntry> entries) => entries.SelectMany(e => e.threadIds);
        var pinned = Of(Sections.pinned).ToList();
        var active = Folders ? [.. Sections.chats, .. Sections.folders.SelectMany(f => f.threadIds)] : Of(Sections.active).ToList();
        ThreadOrder = [.. pinned, .. active, .. Sections.working, .. Sections.snoozed];
        ClickOrder = [.. pinned, .. active, .. WorkingOpen ? Sections.working : [], .. SnoozedOpen ? Sections.snoozed : []];
        var ofBots = Settled.Count(t => ProjectInfo.IsBotProject(t.projectId) || BotHomes.Contains(t.id));
        SettledShown = (int)Math.Max(0, (long)(shell?.SettledCount ?? (ulong)Settled.Count) - ofBots);
        SettledCount = shell is null ? "" : SettledShown.ToString();

        var rows = Build().ToList();
        var shelves = shell is null || Search.Trim().Length > 0 ? [] : BuildShelves().ToList();
        known.Clear();
        foreach (var r in rows.Concat(shelves)) known[r.Key] = r;
        Shell.Rows.Sync(Rows, rows);
        Shell.Rows.Sync(Shelves, shelves);
    }

    /// <summary>The number on the shelf: the daemon's, without the threads of the bots.</summary>
    public int SettledShown { get; private set; }

    private IEnumerable<SidebarRow> Build()
    {
        if (shell is null) return [Message(Online ? Texts.Chats_NoProjects : Texts.Chats_Connecting)];
        if (Search.Trim().Length > 0) return Found();
        return Folders ? InFolders() : Flat();
    }

    private IEnumerable<SidebarRow> Found()
    {
        var scoped = Sections.scoped.Select(id => threads[id]).ToList();
        var ids = Rust.SidebarSearch(scoped, [.. (shell?.Projects ?? []).Select(p => p.Full)], Search);
        var messages = Hits.Where(h => !ids.Contains(h.threadId)).ToList();
        if (ids.Count == 0 && messages.Count == 0)
        {
            yield return Message(Texts.Chats_NoMatches);
            yield break;
        }
        foreach (var id in ids) yield return Card(id, "");
        if (messages.Count == 0) yield break;
        yield return Known("section:" + Texts.Chats_InMessages, () => new SectionRow(Texts.Chats_InMessages));
        var visible = Sections.visible.ToHashSet();
        var at = 0;
        foreach (var h in messages.Take(MostHits).Where(h => visible.Contains(h.threadId)))
        {
            var key = $"hit:{at++}:{h.threadId}:{h.snippet.GetHashCode()}:{Search}";
            yield return Known(key, () => new MessageHitRow(h, Search, key, new RelayCommand(() => { RememberSearch(); open(h.threadId); })));
        }
    }

    private IEnumerable<SidebarRow> Flat()
    {
        var (pinned, active) = (Sections.pinned, Sections.active);
        if (projects.Count == 0 && pinned.Count == 0 && active.Count == 0)
        {
            yield return Message(Texts.Chats_NoProjectsYet);
            yield return Known("button:" + Texts.Chats_AddProject, () => new ButtonRow(Texts.Chats_AddProject, ListButtonKind.AddProject, () => AddProject()));
        }
        else if (pinned.Count == 0 && active.Count == 0 && Sections.working.Count == 0 && Sections.snoozed.Count == 0)
        {
            var name = ScopedProject?.Name ?? Texts.Chats_NoProject;
            var put = Settled.Any(t => Scope == "all" || t.projectId == Scope);
            yield return Message(Scope == "all" ? Texts.Chats_NoThreadsYet : (put ? Texts.Chats_NoActiveIn : Texts.Chats_NoThreadsIn).Fill(("name", name)), true);
            if (Scope != "all")
            {
                yield return Known("button:" + Texts.Chats_ShowAllProjects, () => new ButtonRow(Texts.Chats_ShowAllProjects, ListButtonKind.Plain, () => SetScope("all")));
            }
        }
        foreach (var r in DraftRows()) yield return r;
        if (Dragged.Length > 0) yield return Known("target:" + Texts.Chats_Pinned, () => new SectionRow(Texts.Chats_Pinned, "pinned"));
        foreach (var r in Grouped(pinned, "pinned")) yield return r;
        if (Dragged.Length > 0) yield return Known("target:" + Texts.Chats_Active, () => new SectionRow(Texts.Chats_Active, "active"));
        foreach (var r in Grouped(active, "active")) yield return r;
    }

    private IEnumerable<SidebarRow> DraftRows()
    {
        if (Draft is null) yield break;
        var row = Known("draft", () => new DraftRow());
        row.Face = Draft;
        yield return row;
    }

    private IEnumerable<SidebarRow> Grouped(List<SidebarEntry> entries, string section)
    {
        foreach (var e in entries)
        {
            if (e.group is { } name)
            {
                var row = Known($"group:{section}:{name}", () => new GroupRow(name, section, new RelayCommand(() =>
                {
                    if (!collapsedGroups.Remove(name)) collapsedGroups.Add(name);
                    Refresh();
                })));
                row.Collapsed = collapsedGroups.Contains(name);
                if (!row.ThreadIds.SequenceEqual(e.threadIds)) row.ThreadIds = e.threadIds;
                yield return row;
                if (row.Collapsed) continue;
            }
            foreach (var id in e.threadIds) yield return Card(id, section);
        }
    }

    private IEnumerable<SidebarRow> InFolders()
    {
        foreach (var r in DraftRows()) yield return r;
        var pinned = Sections.pinned.SelectMany(e => e.threadIds).ToList();
        if (pinned.Count > 0) yield return Known("section:" + Texts.Chats_Pinned, () => new SectionRow(Texts.Chats_Pinned));
        foreach (var id in pinned) yield return Card(id, "pinned");
        if (Sections.chats.Count > 0)
        {
            foreach (var r in Folder(ChatsId, Texts.Chats_Chats, "", Sections.chats, ChatsPreview)) yield return r;
        }
        if (Sections.folders.Count > 0) yield return Known("section:" + Texts.Chats_Projects, () => new SectionRow(Texts.Chats_Projects));
        foreach (var f in Sections.folders)
        {
            var p = projects[f.projectId];
            foreach (var r in Folder(p.Id, p.Name, p.RootPath, f.threadIds, FolderPreview)) yield return r;
        }
        if (pinned.Count == 0 && Sections.chats.Count == 0 && Sections.folders.Count == 0 && Draft is null)
        {
            yield return Message(projects.Count == 0 ? Texts.Chats_NoProjectsYet : Texts.Chats_NoThreadsYet);
        }
    }

    private IEnumerable<SidebarRow> Folder(string id, string name, string path, List<string> ids, int preview)
    {
        var folder = Known("folder:" + id, () => new FolderRow(id, new RelayCommand(() => ToggleFolder(id))));
        folder.Name = name;
        folder.Path = path;
        folder.Count = ids.Count == 0 ? "" : ids.Count.ToString();
        folder.Age = ids.Count == 0 ? "" : ThreadStatuses.Age(ids.Max(t => threads[t].updatedAtMs), now());
        folder.Collapsed = CollapsedFolders.Contains(id);
        yield return folder;
        if (folder.Collapsed) yield break;

        var all = expanded.Contains(id);
        var twoLines = prefs.Bool(TwoLinesKey);
        foreach (var t in all ? ids : ids.Take(preview)) yield return twoLines ? Card(t, "active", true) : Slim(threads[t], ThreadRowKind.Grouped, "active");
        if (ids.Count <= preview) yield break;
        var more = Known("more:" + id, () => new MoreRow(id, new RelayCommand(() =>
        {
            if (!expanded.Remove(id)) expanded.Add(id);
            Refresh();
        })));
        more.Expanded = all;
        more.Text = all ? Texts.Chats_ShowLess : Texts.Chats_ShowMore.Fill(("count", ids.Count - preview));
        yield return more;
    }

    private IEnumerable<SidebarRow> BuildShelves()
    {
        if (Sections.working.Count > 0)
        {
            yield return Shelf("working", Texts.Chats_Working, Sections.working.Count, WorkingOpen, () => WorkingOpen = !WorkingOpen);
            if (WorkingOpen) foreach (var id in Sections.working) yield return Card(id, "");
        }
        if (Sections.snoozed.Count > 0)
        {
            yield return Shelf("snoozed", Texts.Chats_Snoozed, Sections.snoozed.Count, SnoozedOpen, () => SnoozedOpen = !SnoozedOpen);
            if (SnoozedOpen) foreach (var id in Sections.snoozed) yield return Slim(threads[id], ThreadRowKind.Snoozed, "");
        }
        yield return Shelf("settled", Texts.Chats_Settled, SettledShown, SettledOpen, () =>
        {
            SettledOpen = !SettledOpen;
            SettledOpened(SettledOpen);
        });
        if (SettledOpen)
        {
            var views = (shell?.Projects ?? []).Select(p => p.Full).ToList();
            var list = Settled.Where(t => !ProjectInfo.IsBotProject(t.projectId) && !BotHomes.Contains(t.id) && Rust.SidebarInScope(t.projectId, Scope, views)).ToList();
            if (list.Count == 0) yield return Message(Texts.Chats_NoSettled);
            foreach (var t in list.Take(SettledLimit)) yield return Slim(t, ThreadRowKind.Settled, "");
            var left = Math.Max(list.Count, SettledShown) - Math.Min(list.Count, SettledLimit);
            if (left > 0)
            {
                var more = Known("more:settled", () => new MoreRow("settled", new RelayCommand(() => LoadMoreSettled())));
                more.Text = MoreSettled switch
                {
                    SettledMore.Loading => Texts.Chats_Loading,
                    SettledMore.Failed => Texts.Chats_CouldNotLoadOlder,
                    _ => Texts.Chats_ShowMore.Fill(("count", Math.Min(left, SettledPage))),
                };
                yield return more;
            }
            if (list.Count > 0) yield return Known("button:" + Texts.Chats_ArchiveSettled, () => new ButtonRow(Texts.Chats_ArchiveSettled, ListButtonKind.Shelf, () => ArchiveSettled()));
        }
        if (Archived.Count > 0)
        {
            var row = Known("button:" + Texts.Chats_ArchivedChats, () => new ButtonRow(Texts.Chats_ArchivedChats, ListButtonKind.Shelf, () => ShowArchived()));
            row.Count = Archived.Count.ToString();
            yield return row;
        }
    }

    private ShelfRow Shelf(string id, string title, int count, bool isOpen, Action toggle)
    {
        var row = Known("shelf:" + id, () => new ShelfRow(id, title, new RelayCommand(() => { toggle(); Refresh(); })));
        row.Count = count.ToString();
        row.Open = isOpen;
        return row;
    }

    private ThreadRow Card(string id, string section, bool inFolder = false)
    {
        var t = threads[id];
        var row = Known("card:" + id, () => new ThreadRow(id, ThreadRowKind.Card, section, new RelayCommand(() => Click(id))));
        row.Section = section;
        var face = FaceOf(t);
        var layout = Rust.SidebarRowLayout(prefs.Text(LayoutKey));
        if (inFolder) layout = Rust.SidebarFolderRowLayout(layout);
        List<string> present = [];
        if (face.Machine.Length > 0) present.Add("environment");
        if (face.Branch.Length > 0) present.Add("branch");
        if (face.Subagents > 0) present.Add("subagents");
        if (face.ProviderId.Length > 0) present.Add("agents");
        row.Face = face with { Lines = string.Join('\n', Rust.SidebarRowLines(layout, present).Select(l => $"{l.line} {string.Join(' ', l.tokens)}")) };
        return row;
    }

    private ThreadRow Slim(ThreadView t, ThreadRowKind kind, string section)
    {
        var row = Known((kind == ThreadRowKind.Grouped ? "slim:" : kind.ToString().ToLowerInvariant() + ":") + t.id,
            () => new ThreadRow(t.id, kind, section, new RelayCommand(() => { if (kind == ThreadRowKind.Settled) open(t.id); else Click(t.id); })));
        row.Section = section;
        row.Face = FaceOf(t) with
        {
            Moment = kind switch
            {
                ThreadRowKind.Snoozed => WallClock.Wake(prefs, t.snoozedUntilMs ?? 0, now()),
                ThreadRowKind.Settled => ThreadStatuses.Age(t.settledAtMs ?? t.updatedAtMs, now()),
                _ => "",
            },
        };
        return row;
    }

    private ThreadFace FaceOf(ThreadView t)
    {
        var project = ProjectOf(t.projectId);
        var status = ThreadStatuses.Of(t, now());
        var age = ThreadStatuses.Age(t.updatedAtMs, now());
        var word = status == ThreadStatus.Age ? age : ThreadStatuses.Word(status);
        var working = Rust.IsRunWorking(t.status);
        return new ThreadFace(regenerating.Contains(t.id) ? Texts.Chats_Regenerating : t.title, project?.Name ?? Texts.Chats_NoProject)
        {
            HasProject = project is not null, Status = status, StatusText = word, StatusHelp = status == ThreadStatus.Age ? "" : $"{word} · {age}",
            IsSelected = t.id == selectedId || selection.Contains(t.id), IsOpen = t.id == selectedId, Unread = t.markedUnread, Pinned = t.pinned, Working = working,
            Woke = t.snoozedUntilMs is { } wake && wake <= now(), HasDraft = t.id != selectedId && drafts.Contains(t.id),
            Renaming = Renaming == t.id, Regenerating = regenerating.Contains(t.id),
            MemoryHelp = working && LowMemory ? Texts.Chats_LowMemory.Fill(("memory", MemoryText)) : "",
            Machine = SeveralMachines ? shell?.EnvironmentName is { Length: > 0 } name ? name : Texts.Chats_ThisMachine : "",
            Branch = t.branch ?? "", ProviderId = Advanced ? t.providerInstanceId : "", ProviderLabel = Advanced ? ProviderLabel(t.providerInstanceId) : "",
            Subagents = threads.Values.Count(c => c.parentThreadId == t.id && Rust.IsRunWorking(c.status)),
        };
    }

    /// <summary>"312 MB", what the daemon uses, or the word alone.</summary>
    public string MemoryText { get; set; } = Texts.Chats_Memory;

    private MessageRow Message(string text, bool centered = false) => Known("message:" + text, () => new MessageRow(text, centered));

    private T Known<T>(string key, Func<T> make) where T : SidebarRow => known.TryGetValue(key, out var r) && r is T row ? row : make();

    private IReadOnlyList<string> CollapsedFolders => prefs.Text(CollapsedKey).Split(',', StringSplitOptions.RemoveEmptyEntries);

    private void ToggleFolder(string id)
    {
        var closed = CollapsedFolders;
        prefs.Set(CollapsedKey, string.Join(',', (closed.Contains(id) ? closed.Where(f => f != id) : closed.Append(id)).Order(StringComparer.Ordinal)));
        Refresh();
    }

    /// <summary>A folder dropped on another takes its place, with the manual order only.</summary>
    public void MoveProject(string dragged, string target)
    {
        prefs.Set(ManualOrderKey, Rust.MoveSidebarProject(dragged, target, [.. Projects.Select(p => p.Id)], prefs.Text(ManualOrderKey)));
        Refresh();
    }
}

/// <summary>The line that brings older settled threads.</summary>
public enum SettledMore { Ready, Loading, Failed }
