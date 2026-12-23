using Fondation.App.Commands;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;

namespace Fondation.App.Palette;

/// <summary>
/// The sections of the palette (PaletteGroups.swift and paletteSections): Suggested, Create, Go to, those
/// of the areas (Bots), View, Projects, Chats, Archived Chats, Settings, Web.
/// </summary>
public sealed class PaletteContent(AppModel app)
{
    private HashSet<string> found = [];
    private List<ThreadInfo> archived = [];

    /// <summary>Sections of an area, between "Go to" and "View": the bots.</summary>
    public List<Func<IReadOnlyList<PaletteSection>>> More { get; } = [];

    /// <summary>Entries of an area for the Suggested section, before the others: a bot that needs you.</summary>
    public List<Func<PaletteEntry?>> Suggestions { get; } = [];

    /// <summary>The folders of a typed path; read off the UI thread by <see cref="SearchAsync"/>.</summary>
    private (string Query, IReadOnlyList<(string Name, string Path)> Found) folders = ("", []);

    public IReadOnlyList<PaletteSection> Root(string typed)
    {
        var query = typed.Trim();
        if (Folders.IsPath(query))
        {
            return [new(Texts.Palette_Directories, [.. (folders.Query == query ? folders.Found : []).Select(f => new PaletteEntry("dir:" + f.Path, f.Name)
            {
                Description = f.Path, Icon = "Folder", Run = () => _ = app.Threads.CreateProjectAsync(f.Name, f.Path),
            })])];
        }
        var advanced = Rust.IsAdvancedMode(app.Prefs.State);
        List<PaletteEntry> Kept(IEnumerable<PaletteEntry> all) => [.. all.Where(e => advanced || !e.Advanced)];
        var create = Kept(Create());
        var go = Kept(GoTo());
        var sections = new List<PaletteSection>();
        if (query.Length == 0)
        {
            var now = Suggestions.Select(s => s()).OfType<PaletteEntry>().Concat(go.Where(e => e.Id == "find")).Concat(create.Take(1)).Take(3);
            sections.Add(new(Texts.Palette_Suggested, [.. now.Select(e => e with { Id = "suggested:" + e.Id })]));
        }
        List<PaletteSection> groups =
        [
            new(Texts.Palette_Create, create), new(Texts.Palette_GoTo, go), .. More.SelectMany(m => m()), new(Texts.Palette_View, Kept(View())),
        ];
        sections.AddRange(groups.Select(g => g.Matching(query)));
        var projects = new PaletteSection(Texts.Palette_Projects, [.. app.Shell.Projects.Select(p => Project("project:", p, true))]).Matching(query);
        sections.Add(query.Length == 0 ? projects with { Items = [.. projects.Items.Take(5)] } : projects);
        sections.Add(Chats(query));
        if (query.Length > 0)
        {
            sections.Add(Archived(query));
            sections.Add(SettingsRows(query, advanced));
            sections.Add(new(Texts.Palette_Web, [new("web-search", Texts.Palette_WebSearch)
            {
                Bold = query, Icon = "Globe", Run = () => app.OpenLink(Rust.BrowserSearchUrl(app.Prefs.State, query)),
            }]));
        }
        return [.. sections.Where(s => s.Items.Count > 0)];
    }

    /// <summary>Asks the daemon for the messages that hold the query, or the disk for its folders.</summary>
    public async Task SearchAsync(string typed)
    {
        var query = typed.Trim();
        if (Folders.IsPath(query))
        {
            folders = (query, await Task.Run(() => Folders.List(query)));
            return;
        }
        var answer = await app.Core.GetAsync("/api/search?q=" + Uri.EscapeDataString(query));
        found = answer.Json is { ValueKind: System.Text.Json.JsonValueKind.Array } hits
            ? [.. hits.EnumerateArray().Select(h => h.TryGetProperty("thread_id", out var id) ? id.GetString() : null).OfType<string>()] : [];
        if ((await app.Core.GetAsync("/api/threads/archived")).Json is { ValueKind: System.Text.Json.JsonValueKind.Array } list)
        {
            archived = [.. list.EnumerateArray().Where(t => t.TryGetProperty("id", out _)).Select(t => new ThreadInfo(t.GetProperty("id").GetString()!,
                t.TryGetProperty("project_id", out var p) ? p.GetString() : null, t.TryGetProperty("title", out var n) ? n.GetString() ?? "" : "", "idle", 0))];
        }
    }

    /// <summary>A submenu that a command opens at once: <c>theme</c>, <c>appearance</c>, <c>newin</c>.</summary>
    public (string Title, Func<IReadOnlyList<PaletteSection>> Sections)? Submenu(string id) => id switch
    {
        "theme" => (Texts.Palette_ChangeTheme, Themes),
        "appearance" => (Texts.Palette_ChangeAppearance, Appearances),
        "newin" => (Texts.Palette_NewThreadIn, NewIn),
        _ => null,
    };

    private Action Command(string id) => () => app.Commands.Run(id);

    private string? Key(string command) => app.Keys.Hint(command);

    private IEnumerable<PaletteEntry> Create()
    {
        string[] terms = ["thread", "chat", "new"];
        if (app.Shell.DraftProject is { } p)
        {
            yield return new("new", Texts.Palette_NewChatIn)
            {
                Bold = p.Name, Icon = "NewChat", Shortcut = Key("chat.new"), Terms = terms, Run = () => app.Shell.StartDraft(p.Id),
            };
        }
        yield return new("newin", Texts.Palette_NewChatInEllipsis) { Icon = "NewChat", Terms = terms, Sections = NewIn };
        yield return new("newwithout", Texts.Palette_NewChatWithoutProject)
        {
            Icon = "NewChat", Shortcut = Key("chat.newWithoutProject"), Terms = ["new thread", "no project", "without project", "none", "chat"],
            Run = Command("chat.newWithoutProject"),
        };
        yield return new("newbot", Texts.Palette_NewBot) { Icon = "Bot", Terms = ["bot", "agent", "create"], Run = Command("newBot") };
        yield return new("newproject", Texts.Palette_NewProject) { Icon = "NewFolder", Run = Command("newProject") };
        yield return new("add", Texts.Palette_AddProject) { Icon = "Folder", Run = Command("addProject") };
        yield return new("triage", Texts.Palette_Triage) { Description = Texts.Palette_TriageDetail, Icon = "Triage", Advanced = true, Run = Command("triage") };
    }

    private IEnumerable<PaletteEntry> GoTo()
    {
        if (app.Shell.HasThread)
        {
            yield return new("find", Texts.Palette_FindInChat) { Icon = "FindInChat", Shortcut = Key("chat.find"), Terms = ["thread"], Run = Command("chat.find") };
        }
        yield return new("gotofile", Texts.Palette_GoToFile) { Icon = "FindFile", Shortcut = Key("filePicker.toggle"), Run = () => app.OpenPicker(OverlayIds.FilePicker) };
        yield return new("searchcontents", Texts.Palette_SearchContents)
        {
            Icon = "Search", Shortcut = Key("projectSearch.toggle"), Run = () => app.OpenPicker(OverlayIds.ProjectSearch),
        };
        yield return new("prs", Texts.Palette_PullRequests) { Icon = "PullRequest", Terms = ["open"], Run = Command("pullRequests") };
        yield return new("issues", Texts.Palette_Issues) { Icon = "Issue", Terms = ["open"], Advanced = true, Run = Command("issues") };
        yield return new("usage", Texts.Palette_Usage) { Icon = "Usage", Shortcut = Key("usage.open"), Terms = ["open"], Run = Command("usage") };
        yield return new("health", Texts.Palette_Health) { Icon = "Health", Terms = ["open"], Run = Command("health") };
        if (app.Prefs.Bool("pref.labs.workflows"))
        {
            yield return new("workflows", Texts.Palette_Workflows) { Icon = "Workflow", Terms = ["open"], Advanced = true, Run = Command("workflows") };
        }
        yield return new("settings", Texts.Palette_Settings) { Icon = "Settings", Shortcut = "Ctrl+,", Terms = ["open"], Run = Command("settings") };
        if (app.Shell.ActiveProject is not null)
        {
            yield return new("projectsettings", Texts.Palette_ProjectSettings) { Icon = "Settings", Run = Command("settings.projects") };
        }
        yield return new("mcp", Texts.Palette_Mcp) { Icon = "Link", Advanced = true, Run = Command("useInAnotherApp") };
    }

    private IEnumerable<PaletteEntry> View()
    {
        yield return new("theme", Texts.Palette_ChangeTheme) { Icon = "Palette", Shortcut = Key("theme.select"), Sections = Themes };
        yield return new("appearance", Texts.Palette_ChangeAppearance) { Icon = "Contrast", Shortcut = Key("appearance.cycle"), Sections = Appearances };
        if (app.Shell.ActiveProject is { } p)
        {
            var pinned = app.PinnedProjects.Contains(p.Id);
            yield return new("pinproject", (pinned ? Texts.Palette_UnpinProject : Texts.Palette_PinProject).Replace(" {name}", ""))
            {
                Bold = p.Name, Icon = pinned ? "Unpin" : "Pin", Advanced = true, Run = () => app.TogglePinnedProject(p.Id),
            };
        }
    }

    private IReadOnlyList<PaletteSection> Themes()
    {
        var current = Rust.AccentCanonicalId(app.Prefs.Text("pref.appearance.theme"));
        return [new(Texts.Palette_Themes, [.. Rust.AccentPalettes().Select(a => new PaletteEntry("theme:" + a.id, a.name)
        {
            Icon = "Star", Badge = a.id == current ? Texts.Palette_Current : null, Run = () => app.Prefs.Set("pref.appearance.theme", a.id),
        })])];
    }

    private IReadOnlyList<PaletteSection> Appearances() =>
        [new(Texts.Palette_Appearance, [.. AppModel.Appearances.Select(m => new PaletteEntry("appearance:" + m.Id, m.Title)
        {
            Icon = "Contrast", Badge = app.Daemon.Theme == m.Id ? Texts.Palette_Current : null, Run = () => _ = app.Daemon.SetAsync("theme", m.Id),
        })])];

    private IReadOnlyList<PaletteSection> NewIn() => [new(Texts.Palette_Projects, [.. app.Shell.Projects.Select(p => Project("newin:", p, false))])];

    private PaletteEntry Project(string prefix, ProjectInfo p, bool tellsCurrent) => new(prefix + p.Id, p.Name)
    {
        Description = (tellsCurrent && p.Id == app.Shell.DraftProject?.Id ? Texts.Palette_CurrentLocal : Texts.Palette_Local).Fill(("path", p.RootPath)),
        Icon = "Folder", ProjectName = p.Name, Terms = tellsCurrent ? [p.RootPath] : [], Run = () => app.Shell.StartDraft(p.Id),
    };

    private PaletteSection Chats(string query)
    {
        var names = (app.Core.Shell?.Projects ?? []).ToDictionary(p => p.Id, p => p.Name);
        var all = (app.Core.Shell?.Threads ?? []).Where(t => !ProjectInfo.IsBotProject(t.ProjectId)).OrderByDescending(t => t.UpdatedAtMs).ToList();
        var titles = Rust.PaletteMatches(query, [.. all.Select(t => t.Title)]).ToHashSet();
        var rows = all.Where((t, i) => titles.Contains((uint)i) || (query.Length > 0 && found.Contains(t.Id))).Take(query.Length == 0 ? 6 : 30);
        return new(query.Length == 0 ? Texts.Palette_RecentChats : Texts.Palette_Chats, [.. rows.Select(t => new PaletteEntry("thread:" + t.Id, t.Title)
        {
            Icon = "Chats", Badge = t.ProjectId is { } id ? names.GetValueOrDefault(id) : null, Run = () => app.Shell.Open(t.Id),
        })]);
    }

    private PaletteSection Archived(string query)
    {
        var names = (app.Core.Shell?.Projects ?? []).ToDictionary(p => p.Id, p => p.Name);
        var titles = Rust.PaletteMatches(query, [.. archived.Select(t => t.Title)]).ToHashSet();
        return new(Texts.Palette_ArchivedChats, [.. archived.Where((t, i) => titles.Contains((uint)i) || found.Contains(t.Id)).Take(20)
            .Select(t => new PaletteEntry("archived:" + t.Id, t.Title)
            {
                Description = t.ProjectId is { } id ? names.GetValueOrDefault(id) : null, Icon = "Chats", Badge = Texts.Palette_Archived,
                Run = () => app.Shell.Open(t.Id),
            })]);
    }

    private PaletteSection SettingsRows(string query, bool advanced)
    {
        var all = SettingsMap.Groups.SelectMany(g => g.Keywords.Select(k => new PaletteEntry($"settings:{g.Slug}:{k}", k)
        {
            Description = Texts.Palette_SettingsPage.Fill(("page", g.Name)), Icon = "Settings", Terms = [g.Name], Run = Command("settings." + g.Slug),
        }));
        var rows = new PaletteSection(Texts.Palette_Settings, [.. all]).Matching(query);
        return rows with { Items = [.. rows.Items.Take(8)] };
    }
}
