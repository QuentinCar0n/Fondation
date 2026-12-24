using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Git;

/// <summary>A push that waits for the hooks of the repository to be approved.</summary>
public sealed record HookRequest(string ProjectId, string Digest, IReadOnlyList<string> Hooks)
{
    public string Title => Texts.Git_HookDetected.Fill(("hooks", string.Join(", ", Hooks)));
    public string Mark => Texts.Git_HookDigest.Fill(("digest", Digest[..Math.Min(16, Digest.Length)]));
}

internal static class PcWords
{
    /// <summary>The words of a failure name the machine ("Your computer", or "Your Mac" from an older daemon): here it is this PC.</summary>
    public static string OnPc(this string words)
    {
        foreach (var start in (string[])["Your ", "your ", "The ", "the ", "This ", "this "])
            words = words.Replace(start + "Mac", start + "PC", StringComparison.Ordinal).Replace(start + "computer", start + "PC", StringComparison.Ordinal);
        return words;
    }
}

/// <summary>A file git reports as changed.</summary>
public sealed record ChangedFile(string Path, string Status);

/// <summary>
/// The repository of the active project, or the worktree of the open thread: its state, its branches, and what
/// is done to it. The rules are the core's (<c>logic/git</c>). Lives on the UI thread.
/// </summary>
public sealed class RepoModel
{
    private readonly AppModel app;
    private (string? Project, string? Scope) shown;
    private bool working;
    private int round;

    public RepoModel(AppModel app)
    {
        this.app = app;
        app.Shell.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is nameof(ShellViewModel.Current) or nameof(ShellViewModel.CurrentProject) or nameof(ShellViewModel.ActiveProject) or nameof(ShellViewModel.ThreadId)) Follow();
        };
        app.Core.Event += e => { if (e is CoreEvent.ConnectionChanged { State: CoreConnection.Online }) app.Post(() => _ = RefreshAsync()); };
        Follow();
    }

    /// <summary>The state, the branches, the hooks or the notice changed.</summary>
    public event Action? Changed;

    /// <summary>A turn of the open thread has just ended: its run.</summary>
    public event Action<string>? TurnEnded;

    public string? StatusJson { get; private set; }
    public string? RefsJson { get; private set; }

    /// <summary>Null without a project of the user.</summary>
    public ProjectInfo? Project => app.Shell.ActiveProject is { } p && p.Id != ProjectInfo.NoProjectId ? p : null;

    /// <summary>The thread whose folder takes the actions, or null: the main checkout.</summary>
    public string? Scope => Project is { } p ? Rust.GitScopeThread(app.Shell.ThreadId, app.Shell.Current?.ProjectId, p.Id) : null;

    /// <summary>The folder the changed files are in.</summary>
    public string Root => app.Shell.Current?.Full.worktreePath is { Length: > 0 } tree && Scope is not null ? tree : Project?.RootPath ?? "";

    internal RepoControl Control
    {
        get
        {
            var t = app.Shell.Current?.Full;
            var tree = t?.worktreePath is { Length: > 0 } path ? path : null;
            return Rust.RepoControl(new RepoInput(StatusJson, RefsJson, app.Shell.HasThread, t?.branch, tree, (uint)CheckoutThreads.Count));
        }
    }

    /// <summary>The branches as the daemon lists them.</summary>
    internal IReadOnlyList<(string Name, bool Remote)> Refs { get; private set; } = [];

    /// <summary>The branch checked out, else the one of the thread.</summary>
    public string? Branch { get; private set; }

    /// <summary>What a push waits for.</summary>
    public HookRequest? Hooks { get; private set; }

    /// <summary>A short line under the control, for four seconds: "Updated main from origin/main".</summary>
    public string Notice { get; private set; } = "";

    public void Say(string notice)
    {
        Notice = notice;
        Changed?.Invoke();
    }

    /// <summary>The live threads in the worktree of the open one, itself too.</summary>
    internal IReadOnlyList<string> CheckoutThreads
    {
        get
        {
            var tree = app.Shell.Current?.Full.worktreePath;
            return string.IsNullOrEmpty(tree) ? [] : [.. app.Facts.Threads.Where(t => t.worktreePath == tree && t.archivedAtMs is null).Select(t => t.id)];
        }
    }

    public async Task RefreshAsync()
    {
        if (Project is not { } p || app.Core.Connection != CoreConnection.Online) return;
        var (mine, scope) = (++round, Scope);
        var status = app.Core.RunAsync(Rust.GitPlan(p.Id, scope, new GitAction.Status()));
        var refs = app.Core.RunAsync(Rust.GitPlan(p.Id, scope, new GitAction.Refs()));
        var (s, r) = (await status, await refs);
        if (mine != round) return;
        // Each replaces the old one only when it could be read.
        if (s.Json is { } json)
        {
            StatusJson = s.Body;
            Branch = json.TryGetProperty("branch", out var b) ? b.GetString() : null;
        }
        if (r.Json is { ValueKind: JsonValueKind.Array } list)
        {
            RefsJson = r.Body;
            Refs = [.. list.EnumerateArray().Select(x => (x.GetProperty("name").GetString() ?? "", x.TryGetProperty("is_remote", out var far) && far.GetBoolean()))];
        }
        Changed?.Invoke();
    }

    /// <summary>Null when it worked, else why not. The state is read again in both cases.</summary>
    internal async Task<string?> RunAsync(GitAction action)
    {
        if (Project is not { } p) return Texts.Git_ActionFailedText;
        var answer = await app.Core.RunAsync(Rust.GitPlan(p.Id, Scope, action));
        await RefreshAsync();
        return Rust.GitActionFailure(action, (ushort)answer.Status, answer.Body);
    }

    /// <summary>Null when it was pushed. A repository with hooks asks for an approval first: <see cref="Hooks"/>.</summary>
    public async Task<string?> PushAsync()
    {
        if (Project is not { } p) return Texts.Git_ActionFailedText;
        var answer = await app.Core.RunAsync(Rust.GitPlan(p.Id, Scope, new GitAction.Push()));
        await RefreshAsync();
        switch (Rust.GitPushOutcome((ushort)answer.Status, answer.Body))
        {
            case GitPushOutcome.NeedsApproval n:
                Hooks = new HookRequest(p.Id, n.digest, n.hooks);
                Changed?.Invoke();
                return n.message;
            case GitPushOutcome.Failed f:
                app.Toasts.Show(ToastKind.Error, Texts.Git_PushFailed, f.message.OnPc());
                return f.message.OnPc();
            default:
                Hooks = null;
                Changed?.Invoke();
                return null;
        }
    }

    /// <summary>"Approve and push".</summary>
    public async Task ApproveHooksAsync()
    {
        if (Hooks is not { } h) return;
        Hooks = null;
        Changed?.Invoke();
        if (await RunAsync(new GitAction.ApproveHooks(h.Digest)) is { } why) app.Toasts.Show(ToastKind.Error, Texts.Git_PushFailed, why);
        else await PushAsync();
    }

    public void DropHooks()
    {
        Hooks = null;
        Changed?.Invoke();
    }

    /// <summary>Null when it worked: the notice says what came.</summary>
    public async Task<string?> PullAsync()
    {
        if (Project is not { } p) return Texts.Git_ActionFailedText;
        var answer = await app.Core.RunAsync(Rust.GitPlan(p.Id, Scope, new GitAction.Pull()));
        await RefreshAsync();
        var result = Rust.GitPullOutcome((ushort)answer.Status, answer.Body);
        if (!result.ok) return result.text;
        Say(result.text);
        return null;
    }

    /// <summary><c>git init</c> alone: the repository is there, without a first commit.</summary>
    public async Task<string?> InitAsync()
    {
        var name = Project?.Name is { Length: > 0 } n ? n : Texts.Git_Repository;
        if (await RunAsync(new GitAction.Init()) is { } why) return why;
        Say(Texts.Git_Created.Fill(("name", name)));
        return null;
    }

    /// <summary>Deletes the threads of the worktree; the files stay.</summary>
    public async Task RemoveCheckoutAsync()
    {
        string? failure = null;
        foreach (var id in CheckoutThreads.ToList())
        {
            var answer = await app.Core.DispatchAsync(new { type = "delete_thread", thread_id = id });
            if (!answer.Ok) failure ??= Rust.ActionFailureText((ushort)answer.Status, answer.Body).OnPc();
        }
        await app.Core.RefreshAsync();
        // The Mac says nothing when one fails.
        if (failure is not null) app.Toasts.Show(ToastKind.Error, Texts.Git_RemoveCheckoutFailed, failure);
        else Say(Texts.Git_RemovedCheckout);
    }

    public async Task<IReadOnlyList<ChangedFile>> ChangedFilesAsync()
    {
        if (Project is not { } p) return [];
        var answer = await app.Core.RunAsync(Rust.GitPlan(p.Id, Scope, new GitAction.ChangedFiles()));
        return answer.Json is { ValueKind: JsonValueKind.Array } list
            ? [.. list.EnumerateArray().Select(f => new ChangedFile(f.GetProperty("path").GetString() ?? "", f.GetProperty("status").GetString() ?? ""))]
            : [];
    }

    private void Follow()
    {
        var was = working;
        working = app.Shell.IsWorking;
        var now = (Project?.Id, Scope);
        if (now != shown)
        {
            shown = now;
            (StatusJson, RefsJson, Refs, Branch, Hooks, Notice) = (null, null, [], null, null, "");
            Changed?.Invoke();
            _ = RefreshAsync();
        }
        else if (was && !working)
        {
            _ = RefreshAsync();
            if (app.Shell.Current?.Full.runId is { Length: > 0 } run) TurnEnded?.Invoke(run);
        }
        else Changed?.Invoke();
    }
}
