using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;
using uniffi.fondation_client_core;
using Entry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Conversation;

/// <summary>
/// What a conversation hands to the message field. The composer registers itself with
/// <see cref="ConversationModel.Composer"/>; until it does, the actions that need it are not offered.
/// </summary>
public interface IComposerDoor
{
    /// <summary>"Reply to this response": the whole answer, named over the field and quoted before the message.</summary>
    void Reply(string text);

    /// <summary>"Cite": a passage of a message as a chip. Without an item: found by its words.</summary>
    void Quote(string text, string? itemId);

    /// <summary>"Edit from here": the message and its files come back in the field. The files are the JSON of the assets.</summary>
    void Put(string text, string attachmentsJson);

    /// <summary>Adds words at the end of the draft: "Use template", "Add to chat".</summary>
    void Append(string text);

    /// <summary>A file of this PC to attach.</summary>
    void Attach(string path);
}

/// <summary>Reads a text aloud; the app gives it, on the voices of Windows.</summary>
public interface IReader
{
    /// <summary>What is being read, or null.</summary>
    string? Current { get; }
    bool Paused { get; }
    bool Preparing { get; }
    double Speed { get; set; }
    event Action? Changed;

    /// <summary>False: nothing to read.</summary>
    bool Read(string text);
    void Pause();
    void Resume();
    void Stop();
}

/// <summary>
/// What the rows, the menus and the header of a conversation do: fork, edit from here, retry, sub-agents,
/// merge back, goal, folder of the thread. A failure shows a toast. Lives on the UI thread.
/// </summary>
public sealed class ConversationModel
{
    private readonly AppModel app;
    private readonly HashSet<string> busy = [];

    public ConversationModel(AppModel app)
    {
        this.app = app;
        Source = (ITimelineSource)app.Core;
        Outputs = new LiveOutputs(app);
        Media = new MediaStore(Source, app.Core, Path.Combine(AppPaths.Root, "media"));
        Mcp = new McpSignIn(app.Core, app.Prefs);
        Find = new FindViewModel(app.Shell.Thread);
        Providers = new ProviderWatch(app);
        app.Commands.Handle("chat.find", Find.Show, () => app.Shell.HasThread && app.Shell.Page is null);
        app.Commands.Handle(RenameCommand, () => RenameAsked?.Invoke(), () => app.Shell.HasThread && app.Shell.Page is null);
        Agents = new AgentsViewModel(app);
        Head = new ThreadHeadModel(app);
        app.Facts.Changed += Follow;
        // Deleted elsewhere: back to the list.
        Page.Gone += id => { if (app.Shell.ThreadId == id) app.Shell.StartDraft(); };
        app.Shell.ThreadChanged += (_, _) => Follow();
        Follow();
    }

    internal ITimelineSource Source { get; }
    public ThreadPageViewModel Page => app.Shell.Thread;
    public LiveOutputs Outputs { get; }
    internal MediaStore Media { get; }
    public McpSignIn Mcp { get; }
    public FindViewModel Find { get; }
    public ProviderWatch Providers { get; }

    /// <summary>Where the reader was, for a thread that opens again after a crash.</summary>
    public ReadingPlace? Place { get; internal set; }

    /// <summary>The command that renames the open thread in its title.</summary>
    public const string RenameCommand = "thread.rename";

    /// <summary>The title takes a field, to rename the thread.</summary>
    public event Action? RenameAsked;

    /// <summary>The reader is above the end of the thread; the view of the timeline says it.</summary>
    public bool Away { get; set { if (field == value) return; field = value; Changed?.Invoke(); } }

    /// <summary>The details card stands over the right of the timeline: the column makes room. The panel area sets it.</summary>
    public bool DetailsShown { get; set { field = value; Changed?.Invoke(); } }
    public AgentsViewModel Agents { get; }
    public ThreadHeadModel Head { get; }

    /// <summary>The composer area sets it.</summary>
    public IComposerDoor? Composer { get; set { field = value; Changed?.Invoke(); } }

    public IReader? Reader { get; set { field = value; Changed?.Invoke(); } }

    /// <summary>The passage selected in the messages, or "": the bar above the composer, "Cite".</summary>
    public string Selection { get; private set; } = "";
    public string? SelectionItem { get; private set; }

    /// <summary>The selection was used: the views take it off.</summary>
    public event Action? SelectionCleared;

    /// <summary>Composer, reader or selection.</summary>
    public event Action? Changed;

    /// <summary>The message "Edit from here" asked for a confirmation of.</summary>
    public event Action<Entry>? EditAsked;

    /// <summary>The composer calls it once a message has left: the view goes to the end and follows the reply.</summary>
    public void Sent(string threadId)
    {
        if (threadId == app.Shell.ThreadId) Page.GoToEnd();
    }

    public void Select(string text, string? itemId)
    {
        text = text.Trim();
        if (text == Selection) return;
        (Selection, SelectionItem) = (text, itemId);
        Changed?.Invoke();
    }

    public void ClearSelection()
    {
        if (Selection.Length == 0) return;
        (Selection, SelectionItem) = ("", null);
        SelectionCleared?.Invoke();
        Changed?.Invoke();
    }

    // Threads

    /// <summary>
    /// A sub-agent, a side chat, a fork: in the right panel or in the main view, as Settings > Chat says. With
    /// Ctrl held, in the main view.
    /// </summary>
    public void OpenThread(string id, bool main = false)
    {
        var f = app.Facts.Thread(id);
        var child = f is not null && f.parentThreadId == app.Shell.ThreadId && app.Shell.HasThread;
        switch (Rust.ChildThreadPlacement(app.Prefs.Text("pref.chat.openSubagentsIn"), child, f?.isSideChat == true, main))
        {
            case ChildThreadPlacement.SubagentsPanel:
                Agents.Open(id);
                app.Shell.Panel = app.Shell.Panel.OpenTab("agents");
                break;
            case ChildThreadPlacement.SideChatPanel:
                ShowSideChat(id);
                break;
            default: app.Shell.Open(id); break;
        }
    }

    /// <summary>The side chat to show in its surface: the panel area listens.</summary>
    public event Action<string>? SideChatAsked;

    public void ShowSideChat(string id)
    {
        SideChatAsked?.Invoke(id);
        app.Shell.Panel = app.Shell.Panel.OpenTab("sidechat");
    }

    public async Task ForkAsync(Entry item)
    {
        if (app.Shell.ThreadId is not { } source) return;
        var id = "thr_" + Guid.NewGuid().ToString("N")[..8];
        await Once("fork:" + item.Id, async () =>
        {
            if (!await Dispatch(Texts.Conversation_ForkFailed, new { type = "fork_thread", new_thread_id = id, source_thread_id = source, up_to_ordinal = item.Ordinal, title = (string?)null })) return;
            await app.Core.RefreshAsync();
            app.Shell.Open(id);
        });
    }

    public Task PromoteAsync(string threadId) => Once("promote:" + threadId, async () =>
    {
        if (await Dispatch(Texts.Thread_PinFailed, new { type = "promote_subagent", thread_id = threadId })) await app.Core.RefreshAsync();
    });

    public Task<bool> StopAsync(string threadId) => app.Threads.StopAsync(threadId);

    public async Task<bool> SendAsync(string threadId, string text)
    {
        var sent = await Dispatch(Texts.Conversation_SendFailed, ThreadActions.Turn(threadId, text));
        if (sent) Sent(threadId);
        return sent;
    }

    // Messages

    public void Copy(string text) => app.Copy(text, "");

    /// <summary>Asks first: the view shows the dialog, then calls <see cref="EditFromHereAsync"/>.</summary>
    public void AskEdit(Entry item) => EditAsked?.Invoke(item);

    public Task EditFromHereAsync(Entry item, bool revertFiles) => Once("edit:" + item.Id, async () =>
    {
        if (app.Shell.ThreadId is not { } id || item.Card is not TimelineCard.User { message: var message }) return;
        var ask = Rust.EditFromHereRequest(id, item.Ordinal, revertFiles);
        var answer = await app.Core.RequestAsync("POST", ask.path, ask.bodyJson);
        if (Rust.EditFromHereResult((ushort)answer.Status, answer.Body) is not { } done)
        {
            Fail(Texts.Conversation_EditFailed, answer);
            return;
        }
        var files = done.attachments.Count > 0 ? done.attachments : message.attachments.ConvertAll(a => a.asset);
        Composer?.Put(done.text ?? message.fullText, JsonSerializer.Serialize(files.Select(f => new
        {
            hash_blake3 = f.hashBlake3, filename = f.filename, mime = f.mime, size_bytes = f.sizeBytes,
        })));
        if (done.truncated) Page.Truncate(item.Ordinal, done.removedItems);
    });

    public Task RollbackAsync(string checkpointId) => Once("rollback:" + checkpointId, async () =>
    {
        if (app.Shell.ThreadId is not { } id) return;
        var answer = await app.Core.PostAsync($"/api/threads/{id}/checkpoints/{checkpointId}/revert");
        if (!answer.Ok) Fail(Texts.Conversation_RestoreFailed, answer);
    });

    /// <summary>"Retry" of a failure: the daemon runs the message again, or resumes the session after a restart.</summary>
    internal Task RetryAsync(TimelineRetry retry) => Once("retry", async () =>
    {
        if (app.Shell.ThreadId is not { } id) return;
        var answer = await app.Core.PostAsync($"/api/threads/{id}/{(retry.resumes ? "resume-after-restart" : "retry-turn")}");
        var result = Rust.TimelineRetryResult((ushort)answer.Status);
        if (result.outcome == TimelineRetryOutcome.Unsupported && !retry.resumes) await SendAsync(id, retry.text);
        else if (result.outcome == TimelineRetryOutcome.Refused && result.showsRefusal) Fail(Texts.Conversation_RetryStopped, answer);
    });

    /// <summary>"Retry" of "Run interrupted", after a worktree that could not be made.</summary>
    public Task RetryAfterSetupAsync() => Page.Model.RetryAfterSetup() is { } retry ? RetryAsync(retry) : Task.CompletedTask;

    public async Task SavePlanAsync(string path, string content)
    {
        if (Page.Thread?.projectId is not { } project) return;
        var answer = await app.Core.RequestAsync("PUT", $"/api/projects/{Uri.EscapeDataString(project)}/file", JsonSerializer.Serialize(new { path, content }));
        if (answer.Ok) app.Toasts.Show(ToastKind.Success, Texts.Conversation_PlanSaved, path);
        else app.Toasts.Show(ToastKind.Error, Texts.Conversation_PlanFailed, answer.Body.Trim() is { Length: > 0 } why ? answer.Failure is { Length: > 0 } f ? f : why : Texts.Conversation_PlanFailedDetail);
    }

    /// <summary>Opens a file a message names: one of the project in the panel, with its root taken off.</summary>
    public void OpenFile(string path)
    {
        var root = app.Shell.ActiveProject?.RootPath.TrimEnd('\\', '/') ?? "";
        if (root.Length > 0 && path.Replace('/', '\\').StartsWith(root.Replace('/', '\\') + "\\", StringComparison.OrdinalIgnoreCase)) path = path[(root.Length + 1)..];
        app.OpenProjectFile(path);
    }

    /// <summary>A link of a message: a file, a thread, the browser. One the core refuses does nothing.</summary>
    internal void OpenLink(MarkdownLink link)
    {
        switch (link.target)
        {
            case MarkdownLinkTarget.File f: OpenFile(f.path); break;
            case MarkdownLinkTarget.Thread t: OpenThread(t.threadId); break;
            case MarkdownLinkTarget.Skill { instructionsPath: { } path }: OpenFile(path); break;
            case MarkdownLinkTarget.Web or MarkdownLinkTarget.Mail:
                if (PullRequestAsked?.Invoke(link.url) == true) break;
                // Settings > Browser > Open links in.
                if (link.target is MarkdownLinkTarget.Web && OpensLinksInApp()) OpenInBrowser(link.url);
                else app.OpenLink(link.url);
                break;
        }
    }

    /// <summary>The changes of the thread, on this file. The git area reads <see cref="DiffFile"/>.</summary>
    public void OpenDiff(string path)
    {
        DiffFile = path;
        app.Shell.Panel = app.Shell.Panel.OpenTab("diff");
        DiffAsked?.Invoke(path);
    }

    public string? DiffFile { get; private set; }
    public event Action<string>? DiffAsked;

    /// <summary>A page or a file in the browser of the panel, once its area is there; until then with Windows.</summary>
    public void OpenInBrowser(string address)
    {
        if (BrowserAsked is { } open) { app.Shell.Panel = app.Shell.Panel.OpenTab("browser"); open(address); }
        else if (Uri.TryCreate(address, UriKind.Absolute, out var u) && u.Scheme is "http" or "https") app.OpenLink(address);
        else app.OpenFile(address);
    }

    public Action<string>? BrowserAsked { get; set; }

    /// <summary>A link of the web opens in the browser of the panel; the area Browser says it.</summary>
    public Func<bool> OpensLinksInApp { get; set; } = () => false;

    /// <summary>Types a command in the terminal of the thread: the panel area sets it, and "Run in terminal" is then offered.</summary>
    public Action<string>? Terminal { get; set; }

    /// <summary>A thread of another machine: the connect area shows it, read only.</summary>
    public event Action<string, string, string>? LinkedThreadAsked;

    public void AskLinkedThread(string machine, string thread, string title) => LinkedThreadAsked?.Invoke(machine, thread, title);

    /// <summary>The machines linked to this one, for "Link a machine": the connect area gives them.</summary>
    internal Func<List<LinkMachine>> Machines { get; set; } = () => [];

    /// <summary>The answer to a card of the thread: <c>/requests/{id}/handoff</c>, <c>/link</c>.</summary>
    public async Task<bool> AnswerAsync(string requestId, string kind, object body)
    {
        if (app.Shell.ThreadId is not { } id) return false;
        var answer = await app.Core.PostAsync($"/api/threads/{id}/requests/{Uri.EscapeDataString(requestId)}/{kind}", body);
        if (!answer.Ok) Fail(Texts.Machine_AnswerFailed, answer);
        return answer.Ok;
    }

    /// <summary>The git area opens a pull request in its page and says true.</summary>
    public Func<string, bool>? PullRequestAsked { get; set; }

    /// <summary>Runs one action at a time for each key: a second click does nothing.</summary>
    private async Task Once(string key, Func<Task> act)
    {
        if (!busy.Add(key)) return;
        try { await act(); }
        finally { busy.Remove(key); }
    }

    private async Task<bool> Dispatch(string failure, object command)
    {
        var answer = await app.Core.DispatchAsync(command);
        if (!answer.Ok) Fail(failure, answer);
        return answer.Ok;
    }

    private void Fail(string title, CoreAnswer answer) =>
        app.Toasts.Show(ToastKind.Error, title, Rust.ActionFailureText((ushort)answer.Status, answer.Body));

    private void Follow()
    {
        Page.SetChildren(app.Facts.Threads);
        Page.SetConnected(app.Core.Connection == CoreConnection.Online || app.Core.Connection == CoreConnection.Connecting);
    }
}
