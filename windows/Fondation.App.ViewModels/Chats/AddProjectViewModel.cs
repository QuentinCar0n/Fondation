using System.Text.Json;
using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Core;
using Fondation.App.Palette;
using Fondation.App.Shell;

namespace Fondation.App.Chats;

public enum ProjectSource { NewProject, LocalFolder, GitUrl, GitHub }

public sealed record SourceChoice(ProjectSource Source, string Title, string Subtitle, string Icon);

public sealed record RemoteRepository(string Name, string Detail, bool Private);

/// <summary>What opens the dialog. <paramref name="UseFolder"/>: it only gives a folder back, no project is made.</summary>
public sealed record AddProjectRequest(ProjectSource? Source = null, Action<string>? UseFolder = null);

/// <summary>
/// The steps of Add project (AddProjectSheet.swift): a source, then a name, an address, a repository or a folder,
/// then where it goes. Lives on the UI thread.
/// </summary>
public sealed partial class AddProjectViewModel : ObservableObject
{
    public const string ParentKey = "addProject.parent", BaseKey = "pref.threads.addProjectBaseDir", HostFoldersKey = "pref.threads.cloneIntoHostFolders";
    private static readonly string Home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    private readonly AppModel app;
    private readonly AddProjectRequest request;
    private readonly bool advanced;
    private List<RemoteRepository> repositories = [];
    private string typed = "";

    public AddProjectViewModel(AppModel app, AddProjectRequest? request = null)
    {
        this.app = app;
        this.request = request ?? new();
        advanced = Rust.IsAdvancedMode(app.Prefs.State);
        if (this.request.Source is { } s) Open(s);
    }

    /// <summary>The step changed, or what it lists.</summary>
    public event Action? Changed;

    /// <summary>The dialog is done.</summary>
    public event Action? Closed;

    /// <summary>Null: the list of the sources.</summary>
    public ProjectSource? Source { get; private set; }

    /// <summary>The last step: where it is made or cloned.</summary>
    public bool ChoosingPlace { get; private set; }
    public bool Busy { get; private set; }
    public bool Loading { get; private set; }
    public string Error { get; private set; } = "";
    public string? Repository { get; private set; }
    public int Highlighted { get; private set; } = -1;
    public bool ChoosesFolder => request.UseFolder is not null;

    /// <summary>What the field holds.</summary>
    [ObservableProperty] public partial string Input { get; set; } = "";

    /// <summary>The folder shown in the last step, with those inside.</summary>
    public string Place { get; private set; } = "";
    public IReadOnlyList<(string Name, string Path)> FoldersInside { get; private set; } = [];

    public IReadOnlyList<SourceChoice> Sources
    {
        get
        {
            SourceChoice[] all = advanced
                ?
                [
                    new(ProjectSource.NewProject, Texts.AddProject_New, Texts.AddProject_NewDetail, "NewFolder"),
                    new(ProjectSource.LocalFolder, Texts.AddProject_Local, Texts.AddProject_LocalDetail, "Folder"),
                    new(ProjectSource.GitUrl, Texts.AddProject_Url, Texts.AddProject_UrlDetail, "Link"),
                    new(ProjectSource.GitHub, Texts.AddProject_GitHub, Texts.AddProject_GitHubDetail, "Account"),
                ]
                : [new(ProjectSource.LocalFolder, Texts.AddProject_Choose, Texts.AddProject_LocalDetail, "Folder"), new(ProjectSource.GitHub, Texts.AddProject_Clone, Texts.AddProject_GitHubDetail, "Account")];
            var q = Input.Trim();
            return q.Length == 0 ? all : [.. all.Where(s => s.Title.Contains(q, StringComparison.CurrentCultureIgnoreCase) || s.Subtitle.Contains(q, StringComparison.CurrentCultureIgnoreCase))];
        }
    }

    public string Placeholder => ChoosingPlace ? Texts.AddProject_Destination : Source switch
    {
        null => Texts.AddProject_Search,
        ProjectSource.NewProject => Texts.AddProject_EnterName,
        ProjectSource.LocalFolder => ChoosesFolder ? Texts.AddProject_ChooseFolder : Texts.AddProject_EnterPath,
        ProjectSource.GitUrl => Texts.AddProject_EnterUrl,
        _ => Texts.AddProject_SearchGitHub,
    };

    /// <summary>The words of the button in the field, or "" while there is nothing to do.</summary>
    public string Chip
    {
        get
        {
            if (Source is null || !CanAdvance) return "";
            if (ChoosingPlace) return Source == ProjectSource.NewProject ? Texts.AddProject_Create : Exists(Input) ? Texts.AddProject_CloneIt : Texts.AddProject_CreateAndClone;
            if (Source == ProjectSource.LocalFolder) return ChoosesFolder ? Texts.AddProject_UseFolder : Exists(Input) ? Texts.AddProject_Add : Texts.AddProject_CreateAndAdd;
            return Source == ProjectSource.GitHub && Repository is null ? Texts.AddProject_Lookup : Texts.AddProject_Continue;
        }
    }

    public bool CanAdvance => !Busy && Source switch
    {
        null => false,
        _ when ChoosingPlace => Input.Trim().Length > 0,
        ProjectSource.LocalFolder => Input.Trim().Length > 0,
        ProjectSource.GitHub => Repository is not null || Input.Contains('/'),
        ProjectSource.GitUrl => Rust.CloneName(Input) is not null,
        _ => Input.Trim().Length > 0,
    };

    public IReadOnlyList<RemoteRepository> Repositories
    {
        get
        {
            var q = Input.Trim();
            return q.Length == 0 ? repositories
                : [.. repositories.Where(r => r.Name.Contains(q, StringComparison.CurrentCultureIgnoreCase) || r.Detail.Contains(q, StringComparison.CurrentCultureIgnoreCase))];
        }
    }

    /// <summary>The folders beside the typed path; read them off the UI thread.</summary>
    public IReadOnlyList<(string Name, string Path)> Beside(string path) => Folders.List(path.Trim().Length == 0 ? StartFolder : path);

    /// <summary>The folder above the one the typed path is in; null in the home folder and at the root of a disk.</summary>
    public string? Above(string path)
    {
        var full = Expand(path.Trim().Length == 0 ? StartFolder : path);
        var folder = full.EndsWith('\\') ? full.TrimEnd('\\') : Path.GetDirectoryName(full) ?? "";
        if (folder.Length == 0 || string.Equals(folder, Home, StringComparison.OrdinalIgnoreCase)) return null;
        return Path.GetDirectoryName(folder.EndsWith(':') ? folder + "\\" : folder);
    }

    /// <summary>The address of the last step: "https://github.com/owner/name", or the one typed.</summary>
    public string Address => Source == ProjectSource.GitHub ? "https://github.com/" + Repository : typed;

    public string StartFolder => app.Prefs.Text(BaseKey).Trim() is { Length: > 0 } b ? b.TrimEnd('\\', '/') + "\\" : "~\\";

    public static string Expand(string path)
    {
        var p = path.Trim().Replace('/', '\\');
        if (p == "~") return Home;
        return p.StartsWith("~\\", StringComparison.Ordinal) ? Path.Combine(Home, p[2..]) : p;
    }

    /// <summary>"~\code\app" for a folder of the user.</summary>
    public static string Abbreviate(string path) =>
        path.StartsWith(Home, StringComparison.OrdinalIgnoreCase) && (path.Length == Home.Length || path[Home.Length] == '\\') ? "~" + path[Home.Length..] : path;

    public static bool Exists(string path)
    {
        try { return Path.IsPathFullyQualified(Expand(path)) && Directory.Exists(Expand(path)); }
        catch (Exception e) when (e is ArgumentException or IOException) { return false; }
    }

    partial void OnInputChanged(string value)
    {
        if (Source == ProjectSource.GitHub && !ChoosingPlace) Repository = null;
        Highlighted = -1;
        Changed?.Invoke();
    }

    public void Move(int by)
    {
        var count = Sources.Count;
        if (Source is not null || count == 0) return;
        Highlighted = ((Highlighted < 0 ? (by > 0 ? -1 : count) : Highlighted) + by + count) % count;
        Changed?.Invoke();
    }

    public void Open(ProjectSource source)
    {
        Source = source;
        Error = "";
        ChoosingPlace = false;
        Repository = null;
        Input = source == ProjectSource.LocalFolder ? StartFolder : "";
        if (source == ProjectSource.GitHub) _ = LoadRepositoriesAsync();
        Changed?.Invoke();
    }

    /// <summary>One step back; from the first one the dialog closes.</summary>
    public void Back()
    {
        if (Busy) return;
        Error = "";
        if (ChoosingPlace)
        {
            ChoosingPlace = false;
            Input = typed;
        }
        else if (Source is not null && request.Source is null)
        {
            Source = null;
            Input = "";
        }
        else Close();
        Changed?.Invoke();
    }

    public void Close()
    {
        if (!Busy) Closed?.Invoke();
    }

    public async Task PickRepositoryAsync(string name)
    {
        Repository = name;
        await AdvanceAsync();
    }

    /// <summary>Enter.</summary>
    public async Task AdvanceAsync()
    {
        if (Source is null)
        {
            var all = Sources;
            if (all.Count > 0) Open(all[Math.Clamp(Highlighted, 0, all.Count - 1)].Source);
            return;
        }
        if (!CanAdvance) return;
        if (Source == ProjectSource.GitHub) Repository ??= Input.Trim().Trim('/');
        if (ChoosingPlace || Source == ProjectSource.LocalFolder)
        {
            await SubmitAsync();
            return;
        }
        typed = Input.Trim();
        ChoosingPlace = true;
        var home = app.Prefs.Text(BaseKey).Trim();
        var cloned = Source == ProjectSource.NewProject ? null : Repository ?? typed;
        if (home.Length > 0 && cloned is not null && app.Prefs.Bool(HostFoldersKey) && Rust.CloneHostFolders(cloned) is { } inside) Browse(Path.Combine([Expand(home), .. inside]));
        else Browse(home.Length > 0 ? Expand(home) : LastParent);
    }

    private string LastParent
    {
        get
        {
            if (app.Prefs.Text(ParentKey) is { Length: > 0 } last) return last;
            return new[] { "Developer", "Projects", "Code", "dev", "source\\repos" }.Select(n => Path.Combine(Home, n)).FirstOrDefault(Directory.Exists) ?? Home;
        }
    }

    private string Leaf => (Source == ProjectSource.NewProject ? typed : Rust.CloneName(Repository ?? typed)) ?? "";

    /// <summary>Shows a folder of the last step, and puts it in the field with the name after it.</summary>
    public void Browse(string folder)
    {
        Place = folder;
        FoldersInside = Folders.List(folder.TrimEnd('\\') + "\\");
        Input = Abbreviate(Path.Combine(folder, Leaf));
        Changed?.Invoke();
    }

    private async Task LoadRepositoriesAsync()
    {
        if (repositories.Count > 0 || Loading) return;
        Loading = true;
        Changed?.Invoke();
        var answer = await app.Core.GetAsync("/api/sources/github-repos?limit=200");
        Loading = false;
        if (answer.Json is { ValueKind: JsonValueKind.Array } list)
        {
            string Text(JsonElement e, string a, string b) => (e.TryGetProperty(a, out var v) || e.TryGetProperty(b, out v)) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";
            repositories = [.. list.EnumerateArray().Select(r => new RemoteRepository(Text(r, "name_with_owner", "nameWithOwner"),
                Text(r, "description", "description") is { Length: > 0 } d ? d : Text(r, "url", "url"),
                (r.TryGetProperty("is_private", out var p) || r.TryGetProperty("isPrivate", out p)) && p.ValueKind == JsonValueKind.True)).Where(r => r.Name.Length > 0)];
        }
        else Error = answer.Failure;
        Changed?.Invoke();
    }

    private async Task SubmitAsync()
    {
        Error = "";
        var path = Expand(Input).TrimEnd('\\');
        if (path.EndsWith(':')) path += "\\";
        if (!Path.IsPathFullyQualified(path))
        {
            Fail(Texts.AddProject_FullPath);
            return;
        }
        var (parent, name) = (Path.GetDirectoryName(path) ?? path, Path.GetFileName(path));
        if (Source == ProjectSource.LocalFolder && ChoosesFolder)
        {
            if (!Exists(path)) { Fail(Texts.AddProject_NotFound); return; }
            Closed?.Invoke();
            request.UseFolder!(path);
            return;
        }
        if (Source is ProjectSource.GitUrl or ProjectSource.GitHub)
        {
            app.Prefs.Set(ParentKey, parent);
            var address = Repository ?? typed;
            Closed?.Invoke();
            _ = CloneAsync(address, parent, name == Rust.CloneName(address) ? null : name);
            return;
        }
        Busy = true;
        Changed?.Invoke();
        CoreAnswer answer;
        try
        {
            if (Source == ProjectSource.LocalFolder) Directory.CreateDirectory(path);
            answer = Source == ProjectSource.LocalFolder
                ? await app.Core.PostAsync("/api/sources/local", new { path })
                : await app.Core.PostAsync("/api/sources/new-project", new { parent, name });
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException)
        {
            Busy = false;
            Fail(e.Message);
            return;
        }
        Busy = false;
        if (!answer.Ok) { Fail(answer.Failure); return; }
        if (Source == ProjectSource.NewProject) app.Prefs.Set(ParentKey, parent);
        await app.Core.RefreshAsync();
        Closed?.Invoke();
        OpenAdded(answer);
    }

    private void Fail(string why)
    {
        Error = why;
        Changed?.Invoke();
    }

    /// <summary>A new chat in the project that was added.</summary>
    private void OpenAdded(CoreAnswer answer)
    {
        if (Added(answer) is { } p) app.Shell.StartDraft(p.Id);
    }

    private static (string Id, string Path)? Added(CoreAnswer answer) =>
        answer.Json is { ValueKind: JsonValueKind.Object } o && o.TryGetProperty("project_id", out var id) && id.GetString() is { } text
            ? (text, o.TryGetProperty("root_path", out var root) ? root.GetString() ?? "" : "") : null;

    /// <summary>In the background: the dialog is closed, toasts tell the rest.</summary>
    internal async Task CloneAsync(string address, string parent, string? name)
    {
        var shown = name ?? Rust.CloneName(address) ?? address;
        var folder = Path.Combine(parent, shown);
        using var stop = new CancellationTokenSource();
        var loading = app.Toasts.Show(ToastKind.Loading, Texts.Clone_Busy.Fill(("name", shown)), folder, new(Texts.Clone_Cancel, () => { if (!stop.IsCancellationRequested) stop.Cancel(); }));
        var answer = await app.Core.PostAsync("/api/sources/clone", new { url = address, parent, name }, stop.Token);
        app.Toasts.Close(loading);
        var retry = new ToastAction(Texts.Clone_Retry, () => _ = CloneAsync(address, parent, name));
        // A clone that was cut may have left a project on the folder: it goes, the folder stays.
        var remove = new ToastAction(Texts.Clone_Remove, () =>
        {
            if (app.Core.Shell?.Projects.FirstOrDefault(p => string.Equals(p.RootPath, folder, StringComparison.OrdinalIgnoreCase)) is { } p) _ = app.Core.DispatchAsync(new { type = "delete_project", project_id = p.Id });
        });
        if (answer.Ok)
        {
            await app.Core.RefreshAsync();
            app.Toasts.Show(ToastKind.Success, Texts.Clone_Done.Fill(("name", shown)), Added(answer)?.Path is { Length: > 0 } root ? root : folder, new(Texts.Clone_Open, () => OpenAdded(answer)), lasts: TimeSpan.FromSeconds(8));
        }
        else if (stop.IsCancellationRequested) app.Toasts.Show(ToastKind.Info, Texts.Clone_Cancelled.Fill(("name", shown)), folder, retry, remove, stays: true);
        else app.Toasts.Show(ToastKind.Error, Texts.Clone_Failed.Fill(("name", shown)), answer.Failure is { Length: > 0 } why ? why : Texts.Clone_FailedDetail, retry, remove, stays: true);
    }
}
