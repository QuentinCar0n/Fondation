using System.Text.Json;
using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Composer;

/// <summary>A question of the agent that takes the text of the composer as its answer; the area Approvals gives it.</summary>
public interface IPendingQuestion
{
    string Placeholder { get; }
    bool CanSubmit(string text);

    /// <summary>True: the answer left, the composer is emptied.</summary>
    Task<bool> SubmitAsync(string text);
}

/// <summary>A notice over the composer.</summary>
public enum ComposerNotice { HeldSend, FreshSession, Reply }

/// <summary>A passage of an answer put in the message.</summary>
public sealed class Citation(string text)
{
    public string Text { get; } = text;
    public string Comment { get; set; } = "";
    public string Label => Rust.ComposerCitationLabel(Text);
}

/// <summary>A worktree another thread of the project works in.</summary>
public sealed record WorktreeCandidate(string Path, string Branch)
{
    public string Label => System.IO.Path.GetFileName(Path.TrimEnd('\\', '/'));
}

/// <summary>
/// The message being written: its text, its files, its options, where it goes and what became of it (submitPrompt of
/// FondationMacApp.swift, ComposerExtras). The rules are the core's (<c>logic/composer</c>). Lives on the UI thread.
/// </summary>
public sealed partial class ComposerViewModel : ObservableObject, Conversation.IComposerDoor
{
    public const string SendKey = "pref.chat.sendShortcut", FollowUpKey = "pref.chat.followUpBehavior", SuggestKey = "pref.chat.suggestNextPrompt",
        WorkspaceKey = "pref.threads.defaultWorkspace", ContextKey = "pref.appearance.composerContext";
    private static readonly string New = Rust.NewThreadDraftId();
    private readonly AppModel app;
    private readonly Action<Action> post;
    private readonly HashSet<string> fresh = [], ignored = [];
    private readonly List<Citation> citations = [];
    private (string Thread, PromptSuggestion Text)? suggestion;
    private (string? Thread, uint Queued, bool Working, ulong Seq) followed;
    private string? draftMode;

    /// <summary>The permissions of the new chat were picked: the setting of the daemon does not take them back.</summary>
    private bool modeChosen;
    private bool loading;

    public ComposerViewModel(AppModel app, ProviderBook providers, Action<Action> post, string pasteFolder)
    {
        (this.app, this.post) = (app, post);
        Files = new AttachmentTray(app.Core, post, pasteFolder);
        Menu = new TriggerMenu(app.Core, app.Prefs);
        Queue = new MessageQueue(app.Core);
        Models = new ModelChoice(app.Core, app.Prefs, providers);
        Providers = providers;
        Scripts = new ProjectScripts(app.Core, app.Prefs, app.Facts);
        // The keys of the actions of the project on screen.
        app.Keys.Scripts = () => app.Shell.ActiveProject is { } p ? [.. Scripts.Of(p.Id).Where(s => s.Keybinding is not null).Select(s => new KeybindingScript(s.Id, s.Name, s.Keybinding!))] : [];
        UseWorktree = app.Prefs.Text(WorkspaceKey) == "worktree";
        Mode = app.Daemon.Text("default_runtime_mode", "auto");
        TakeDraft(null);
        app.Shell.ThreadChanged += Changed;
        app.Shell.DraftStarted += () => FocusAsked?.Invoke();
        app.Shell.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is nameof(ShellViewModel.DraftProject)) { Picked = null; ShowDraftRow(); _ = LoadRepositoriesAsync(); Tell(); }
        };
        app.Facts.Changed += Follow;
        app.Shell.Sidebar.ArchivedChanged += Tell;
        // What the simple interface hides comes and goes at once.
        app.Prefs.Changed += key => { if (key is SettingsNavViewModel.ModeKey or SendKey or FollowUpKey) post(Tell); };
        app.Daemon.Changed += () => { if (Thread is null && !modeChosen) Mode = app.Daemon.Text("default_runtime_mode", Mode); Tell(); };
        Files.Changed += () => { ShowDraftRow(); Tell(); };
        Models.Changed += Tell;
        app.Core.Event += e =>
        {
            if (e is not CoreEvent.ConnectionChanged c) return;
            post(() =>
            {
                if (c.State == CoreConnection.Online)
                {
                    _ = Models.SyncRecentsAsync();
                    _ = LoadRepositoriesAsync();
                    if (Held) { Held = false; _ = SubmitAsync(); }
                }
                Tell();
            });
        };
    }

    public AttachmentTray Files { get; }
    public TriggerMenu Menu { get; }
    public MessageQueue Queue { get; }
    public ModelChoice Models { get; }
    public ProviderBook Providers { get; }

    /// <summary>The actions of the projects: their keys, and what starts a worktree.</summary>
    public ProjectScripts Scripts { get; }

    /// <summary>What is not a property of its own changed: the button, the notices, the labels.</summary>
    public event Action? StateChanged;

    /// <summary>The keyboard goes to the field.</summary>
    public event Action? FocusAsked;

    /// <summary>The text was replaced: the cursor goes to its end, or to this place.</summary>
    public event Action<int>? CursorAsked;

    [ObservableProperty] public partial string Text { get; set; } = "";

    /// <summary>Where the cursor is, for the menus of the field.</summary>
    public int Cursor { get; set; }

    /// <summary>What the user may do without being asked: <c>supervised</c>, <c>auto_accept_edits</c>, <c>auto</c>, <c>full_access</c>.</summary>
    [ObservableProperty] public partial string Mode { get; private set; } = "auto";
    [ObservableProperty] public partial bool Plan { get; private set; }
    [ObservableProperty] public partial bool UseWorktree { get; private set; }

    /// <summary>The worktree of an older thread, for the new one.</summary>
    [ObservableProperty] public partial WorktreeCandidate? Picked { get; private set; }

    /// <summary>The message waits for the daemon.</summary>
    [ObservableProperty] public partial bool Held { get; private set; }

    /// <summary>The answer the message replies to.</summary>
    [ObservableProperty] public partial string? ReplyTo { get; set; }

    /// <summary>The page of a new chat asks what went wrong with Fondation.</summary>
    [ObservableProperty] public partial bool Triage { get; private set; }

    /// <summary>"Keep": the history is not summarized before the send.</summary>
    [ObservableProperty] public partial bool KeepHistory { get; set; }

    /// <summary>What is selected in the conversation: Cite, Ask in side chat.</summary>
    [ObservableProperty] public partial string? Selection { get; set; }
    [ObservableProperty] public partial bool StashOpen { get; set; }
    [ObservableProperty] public partial IPendingQuestion? Question { get; set; }

    /// <summary>In a narrow window: the full composer was asked for.</summary>
    [ObservableProperty] public partial bool Expanded { get; set; }

    public IReadOnlyList<Citation> Citations => citations;

    internal ThreadView? Thread => app.Facts.Thread(app.Shell.ThreadId) ?? app.Shell.Current?.Full;

    private string? ThreadId => app.Shell.ThreadId;

    public bool Working => Thread is { } t && Rust.IsRunWorking(t.status);
    public bool Paused => Thread?.status == "paused_usage_limit";
    public bool Online => app.Core.Connection == CoreConnection.Online;
    public bool Advanced => Rust.IsAdvancedMode(app.Prefs.State);

    /// <summary>The project the message goes to; null: none, or the built-in one.</summary>
    public ProjectInfo? Project => app.Shell.CurrentProject ?? (ThreadId is null && app.Shell.DraftProject is { Id: not ProjectInfo.NoProjectId } p ? p : null);

    public bool SendsWithCtrl => app.Prefs.Text(SendKey) == "cmdEnter";

    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    private void Tell() => StateChanged?.Invoke();

    partial void OnTextChanged(string value)
    {
        if (loading) return;
        // A change of the text gives the send up.
        Held = false;
        ShowDraftRow();
        Tell();
    }

    partial void OnHeldChanged(bool value) => Tell();
    partial void OnReplyToChanged(string? value) => Tell();
    partial void OnKeepHistoryChanged(bool value) => Tell();
    partial void OnQuestionChanged(IPendingQuestion? value) => Tell();

    /// <summary>What answers the question changed: the button and the words of the field follow.</summary>
    public void QuestionChanged() => Tell();
    partial void OnModeChanged(string value) => Tell();

    public void UpdateMenu() => Menu.Update(Text, Cursor, app.Shell.ActiveProject?.Id);

    private void Put(string text, int cursor = -1)
    {
        Text = text;
        CursorAsked?.Invoke(cursor < 0 ? text.Length : cursor);
    }

    // Drafts

    private void Changed(string? before, string? after)
    {
        SaveDraft(before);
        // The pencil of the thread that is left.
        app.Shell.Sidebar.Refresh();
        Held = false;
        Expanded = false;
        KeepHistory = false;
        ReplyTo = null;
        Selection = null;
        citations.Clear();
        suggestion = null;
        if (after is not null) Triage = false;
        Menu.Close();
        TakeDraft(after);
        if (after is null)
        {
            Mode = draftMode ?? app.Daemon.Text("default_runtime_mode", "auto");
            draftMode = null;
        }
        else if (before is null) draftMode = Mode;
        followed = default;
        Follow();
        Tell();
    }

    private void SaveDraft(string? thread)
    {
        // A queued message that was being changed stays as it is in the queue.
        if (Queue.Editing is not null) { Put(""); Files.Set([]); }
        try { Rust.SaveThreadDraft(app.Prefs.State, thread ?? New, new ThreadDraft(Text, [.. Files.Ready])); }
        catch (StateException e) { app.Log($"draft not kept: {e.GetType().Name}"); }
    }

    private void TakeDraft(string? thread)
    {
        ThreadDraft? draft = null;
        try { draft = Rust.TakeThreadDraft(app.Prefs.State, thread ?? New); }
        catch (StateException e) { app.Log($"draft not read: {e.GetType().Name}"); }
        loading = true;
        Files.Set(draft?.attachments ?? []);
        Put(draft?.text ?? "");
        loading = false;
        ShowDraftRow();
    }

    /// <summary>The app ends: what is written is there at the next start.</summary>
    public void Keep() => SaveDraft(ThreadId);

    /// <summary>The line of the sidebar for a new chat that is written and not sent.</summary>
    private void ShowDraftRow()
    {
        var open = ThreadId is null;
        var draft = open ? new ThreadDraft(Text, [.. Files.Ready]) : Rust.ThreadDraft(app.Prefs.State, New);
        var list = app.Shell.Sidebar;
        var next = draft is { } d && (d.text.Trim().Length > 0 || d.attachments.Count > 0)
            ? new DraftFace(Rust.DraftPreview(d.text, (uint)d.attachments.Count), app.Shell.DraftProject is { Id: not ProjectInfo.NoProjectId } p ? p : null, open && app.Shell.Page is null) : null;
        if (list.Draft == next) return;
        list.Draft = next;
        list.Refresh();
    }

    public void DiscardDraft()
    {
        if (ThreadId is null)
        {
            Put("");
            Files.Set([]);
        }
        else Rust.SaveThreadDraft(app.Prefs.State, New, new ThreadDraft("", []));
        ShowDraftRow();
    }

    // The thread on screen

    private void Follow()
    {
        var t = Thread;
        Models.Show(t);
        if (t is not null && Rust.ValidatedRuntimeMode(t.runtimeMode) is var mode && mode != Mode && followed.Thread != t.id) Mode = mode;
        var next = (t?.id ?? ThreadId, t?.queuedTurns ?? 0, Working, t?.lastSeq ?? 0);
        if (next == followed) return;
        var again = next.Item1 != followed.Thread || next.Item2 != followed.Queued || next.Item3 != followed.Working;
        followed = next;
        if (again) _ = Queue.ShowAsync(ThreadId);
        _ = SuggestAsync();
        Tell();
    }

    private async Task SuggestAsync()
    {
        if (ThreadId is not { } id || Working || !app.Prefs.Bool(SuggestKey)) { suggestion = null; return; }
        var answer = await app.Core.GetAsync($"/api/threads/{id}/prompt-suggestion");
        if (ThreadId != id) return;
        suggestion = answer.Ok && Rust.PromptSuggestion(answer.Body) is { } s ? (id, s) : null;
        Tell();
    }

    /// <summary>The next message the daemon suggests, in grey while the field is empty; null: none.</summary>
    public string? Suggestion => Text.Length == 0 && !Working && Question is null && suggestion is { } s && s.Thread == ThreadId && !ignored.Contains(s.Text.runId) ? s.Text.text : null;

    /// <summary>Tab. False: there is none, Tab goes on.</summary>
    public bool UseSuggestion()
    {
        if (Suggestion is not { } text) return false;
        ignored.Add(suggestion!.Value.Text.runId);
        Put(text);
        return true;
    }

    public string Placeholder
    {
        get
        {
            if (Suggestion is not null) return "";
            if (Question is { } q) return q.Placeholder;
            if (Thread is { } t && Rust.ThreadWait(t.pendingApprovals, t.pendingRequestKind) is var wait && wait != ThreadWait.Nothing) return wait == ThreadWait.Approval ? Texts.Composer_AnswerAbove : Texts.Composer_TypeAnswer;
            if (Thread?.status == "awaiting_input") return Texts.Composer_TypeAnswer;
            return Advanced ? Texts.Composer_Ask : Texts.Composer_AskSimple;
        }
    }

    // What may be sent, and the words of the button

    public bool CanSend => Rust.HasSendableText(Text) || Files.Count > 0 || citations.Count > 0;

    /// <summary>The field is empty and a turn runs: the button stops it.</summary>
    public bool ShowsStop => Question is null && Working && Text.Length == 0;

    public bool Stopping { get; private set; }

    public string FollowUpSetting => app.Daemon.Text("follow_up_mode", "auto");

    /// <summary>What is worth a summary before the next message; null: nothing.</summary>
    public ulong? CompactTokens
    {
        get
        {
            if (ThreadId is not { } id || Working || Paused || Thread is null) return null;
            var items = app.Core.Timeline(id);
            return items.Count == 0 ? null : Rust.CompactionTokens([.. items.Select(i => new HistoryItem(i.Type, (ulong)i.Text.Length))], items.Max(i => i.UpdatedAtMs), Now);
        }
    }

    internal SendButtonTexts Button => Rust.SendButtonTexts(new SendButtonFacts(Online, Held, Paused, Queue.Editing is not null, KeepHistory ? null : CompactTokens, Working,
        FollowUpSetting == "ask" ? app.Prefs.Text(FollowUpKey) : FollowUpSetting));

    public IReadOnlyList<ComposerNotice> Notices
    {
        get
        {
            List<ComposerNotice> all = [];
            if (Held) all.Add(ComposerNotice.HeldSend);
            if (ThreadId is { } id && fresh.Contains(id)) all.Add(ComposerNotice.FreshSession);
            if (ReplyTo is not null) all.Add(ComposerNotice.Reply);
            return all;
        }
    }

    public void Dismiss(ComposerNotice notice)
    {
        if (notice == ComposerNotice.HeldSend) Held = false;
        if (notice == ComposerNotice.FreshSession && ThreadId is { } id) fresh.Remove(id);
        if (notice == ComposerNotice.Reply) ReplyTo = null;
        Tell();
    }

    public async Task StopAsync()
    {
        if (ThreadId is not { } id || Stopping) return;
        Stopping = true;
        app.Banners.StopAsked(id);
        Tell();
        await app.Threads.StopAsync(id);
        Stopping = false;
        Tell();
    }

    // Options

    public void SetMode(string mode)
    {
        Mode = Rust.ValidatedRuntimeMode(mode);
        modeChosen |= ThreadId is null;
        if (ThreadId is { } id) _ = app.Core.DispatchAsync(new
        {
            type = "update_thread", thread_id = id, title = (string?)null, provider_instance_id = (string?)null, model_id = (string?)null, runtime_mode = Mode,
            interaction_mode = (string?)null, pinned = (bool?)null, group_name = (string?)null,
        });
    }

    public void TogglePlan()
    {
        Plan = !Plan;
        app.Toasts.Show(ToastKind.Info, Plan ? Texts.Composer_PlanMode : Texts.Composer_BuildMode);
    }

    public void SetWorktree(bool on)
    {
        UseWorktree = on;
        Picked = null;
        _ = LoadRepositoriesAsync();
        Tell();
    }

    /// <summary>The latest worktree of the project of the draft; null: none.</summary>
    public WorktreeCandidate? PreviousWorktree
    {
        get
        {
            if (app.Shell.DraftProject?.Id is not { } id) return null;
            return app.Facts.Threads.Concat(app.Shell.Sidebar.Settled).Where(t => t.projectId == id && t.worktreePath is { Length: > 0 } && t.branch is { Length: > 0 })
                .MaxBy(t => t.updatedAtMs) is { } t ? new(t.worktreePath!, t.branch!) : null;
        }
    }

    public void PickPrevious()
    {
        if (PreviousWorktree is not { } p) return;
        UseWorktree = false;
        Picked = p;
        Tell();
    }

    /// <summary>The key says what it did, the menu does not.</summary>
    public void SayPrevious()
    {
        PickPrevious();
        app.Toasts.Show(ToastKind.Info, Picked is { } p ? Texts.Workspace_PickedPrevious.Fill(("label", p.Label)) : Texts.Workspace_NoPrevious);
    }

    public void ToggleWorktree()
    {
        SetWorktree(!UseWorktree);
        app.Toasts.Show(ToastKind.Info, UseWorktree ? Texts.Workspace_New : Texts.Workspace_Current);
    }

    public void StepEffort(int by)
    {
        Models.StepEffort(by);
        app.Toasts.Show(ToastKind.Info, Texts.Composer_Effort.Fill(("level", Rust.EffortTitle(Models.Effort))));
    }

    // The repositories of the project

    internal IReadOnlyList<WorktreeRepository> Repositories { get; private set; } = [];

    private static string RepositoriesKey(string project) => "fondation.worktreeRepos." + project;
    private static string BaseKey(string project) => "fondation.worktreeBaseBranch." + project;

    private async Task LoadRepositoriesAsync()
    {
        if (app.Shell.DraftProject is not { Id: not ProjectInfo.NoProjectId } p || !UseWorktree) { Repositories = []; return; }
        var answer = await app.Core.GetAsync($"/api/projects/{p.Id}/repositories");
        if (app.Shell.DraftProject?.Id != p.Id) return;
        Repositories = Rust.WorktreeRepositories((ushort)answer.Status, answer.Body);
        Tell();
    }

    internal RepositorySelection RepositoryChoice
    {
        get
        {
            List<string>? chosen = null;
            if (app.Shell.DraftProject is { } p && app.Prefs.Text(RepositoriesKey(p.Id)) is { Length: > 0 } json)
            {
                try { chosen = JsonSerializer.Deserialize<List<string>>(json); }
                catch (JsonException) { }
            }
            return Rust.RepositorySelection([.. Repositories], chosen);
        }
    }

    public void ChooseRepositories(IEnumerable<string> paths)
    {
        if (app.Shell.DraftProject is { } p) app.Prefs.Set(RepositoriesKey(p.Id), JsonSerializer.Serialize(paths));
        Tell();
    }

    public string BaseBranch
    {
        get => app.Shell.DraftProject is { } p ? app.Prefs.Text(BaseKey(p.Id)) : "";
        set
        {
            if (app.Shell.DraftProject is not { } p) return;
            if (value.Trim().Length == 0) app.Prefs.Reset(BaseKey(p.Id)); else app.Prefs.Set(BaseKey(p.Id), value.Trim());
        }
    }

    // What others put in the message

    /// <summary>"Add to chat" of a comment, a template, a file. False, with a toast: the composer cannot take it now.</summary>
    public bool AddToChat(string text)
    {
        if (Held || Thread?.archivedAtMs is not null)
        {
            app.Toasts.Show(ToastKind.Error, Texts.Composer_CannotAdd, Texts.Composer_CannotAddDetail);
            return false;
        }
        Expanded = true;
        Put(Rust.PromptWithLine(Text, text));
        FocusAsked?.Invoke();
        return true;
    }

    public void RemoveFromChat(string text) => Put(Rust.PromptWithout(Text, text));

    /// <summary>A folder by its path, the start of a skill: after a space.</summary>
    public void AddWord(string word)
    {
        Put(Rust.PromptWithWord(Text, word));
        FocusAsked?.Invoke();
    }

    /// <summary>What was dropped on the composer: files are sent, folders are named, a thread is linked, a text is put.</summary>
    public async Task DropAsync(IReadOnlyList<string> paths, string? text)
    {
        Expanded = true;
        foreach (var folder in paths.Where(Directory.Exists)) AddWord("@" + folder);
        if (paths.Count == 0 && text is { Length: > 0 })
        {
            AddWord(app.Shell.Sidebar.Thread(text.Trim()) is { } t ? $"[{t.title}](fondation://thread/{t.id})" : text);
        }
        List<string> files = [.. paths.Where(File.Exists)];
        if (files.Count > 0) await Files.AddAsync(files);
    }

    /// <summary>A long paste is a file. False: the text goes in the field.</summary>
    public bool PasteText(string text)
    {
        if (!Rust.IsLargePaste(text)) return false;
        var name = Rust.PastedTextName([.. Files.Ready.Select(a => a.filename), .. Files.Uploads.Select(u => u.Name)]);
        var path = Files.PastePath(name);
        File.WriteAllText(path, text);
        app.Toasts.Show(ToastKind.Info, Texts.Paste_Large.Fill(("name", name)), Texts.Paste_LargeDetail.Fill(("size", FileSize.Of(new FileInfo(path).Length))));
        _ = Files.AddAsync([path]);
        return true;
    }

    public void PasteImage(byte[] png)
    {
        var path = Files.PastePath($"Pasted image {DateTimeOffset.UtcNow.ToUnixTimeSeconds()}.png");
        File.WriteAllBytes(path, png);
        _ = Files.AddAsync([path]);
    }

    public void Cite()
    {
        if (Selection is not { } text) return;
        Selection = null;
        Expanded = true;
        citations.Add(new Citation(text));
        Tell();
    }

    public void RemoveCitation(Citation c)
    {
        citations.Remove(c);
        Tell();
    }

    // What the rows of the conversation hand over

    void Conversation.IComposerDoor.Reply(string text)
    {
        ReplyTo = text;
        Expanded = true;
        FocusAsked?.Invoke();
    }

    void Conversation.IComposerDoor.Quote(string text, string? itemId)
    {
        Selection = text;
        Cite();
        FocusAsked?.Invoke();
    }

    void Conversation.IComposerDoor.Put(string text, string attachmentsJson)
    {
        List<TurnAttachment> files = [];
        try
        {
            using var json = JsonDocument.Parse(attachmentsJson);
            foreach (var f in json.RootElement.EnumerateArray()) if (AttachmentTray.Read(f) is { } a) files.Add(a);
        }
        catch (JsonException) { app.Log("files of an edited message not read"); }
        Files.Set(files);
        Expanded = true;
        Put(text);
        FocusAsked?.Invoke();
    }

    void Conversation.IComposerDoor.Append(string text)
    {
        // A question for the side chat is a command: it takes the whole field.
        if (!text.StartsWith("/side ", StringComparison.Ordinal)) { AddToChat(text); return; }
        Expanded = true;
        Put(text);
        FocusAsked?.Invoke();
    }

    void Conversation.IComposerDoor.Attach(string path) => _ = DropAsync([path], null);

    /// <summary>The comment of a passage changed.</summary>
    public void CitationChanged() => Tell();

    public void AskInSideChat()
    {
        if (Selection is not { } text) return;
        Selection = null;
        Expanded = true;
        Put(Rust.SideChatQuestion(text));
        FocusAsked?.Invoke();
    }

    // Stash

    internal IReadOnlyList<StashedPrompt> Stashed => Rust.StashedPrompts(app.Prefs.State);

    /// <summary>A prompt went aside: the count of the tab flashes.</summary>
    public event Action? JustStashed;

    public void Stash()
    {
        if (!Rust.StashPrompt(app.Prefs.State, Text, [.. Files.Ready], Now)) return;
        Put("");
        Files.Set([]);
        JustStashed?.Invoke();
        Tell();
    }

    public void Restore(string id)
    {
        if (Rust.RestoreStashedPrompt(app.Prefs.State, id, Text, [.. Files.Ready], Now) is not { } back) return;
        Files.Set(back.attachments);
        Put(back.text);
        if (Stashed.Count == 0) StashOpen = false;
        Tell();
        FocusAsked?.Invoke();
    }

    public void DeleteStashed(string id)
    {
        Rust.DeleteStashedPrompt(app.Prefs.State, id);
        if (Stashed.Count == 0) StashOpen = false;
        Tell();
    }

    // The queue

    internal void EditQueued(QueuedTurn m)
    {
        Queue.Edit(m);
        Files.Set(m.attachments);
        Put(m.text);
        Tell();
        FocusAsked?.Invoke();
    }

    /// <summary>The key of "Edit queued message": the last one. False: none waits.</summary>
    public bool EditLastQueued()
    {
        if (Queue.Messages.Count == 0) return false;
        EditQueued(Queue.Messages[^1]);
        return true;
    }

    /// <summary>The key of "Send now": the first one, from an empty field. False: none waits.</summary>
    public bool SendFirstQueued()
    {
        if (CanSend || Queue.Messages.Count == 0) return false;
        _ = SendQueuedNowAsync(Queue.Messages[0]);
        return true;
    }

    public void CancelQueuedEdit()
    {
        Queue.CancelEdit();
        Files.Set([]);
        Put("");
    }

    internal Task SendQueuedNowAsync(QueuedTurn m)
    {
        if (Queue.Editing?.runId == m.runId) CancelQueuedEdit();
        return Queue.SendNowAsync(m, Working);
    }

    // Commands

    public void StartTriage()
    {
        app.Shell.StartDraft();
        Triage = true;
        FocusAsked?.Invoke();
    }

    internal async Task RunAsync(BuiltinCommand command)
    {
        if (ThreadId is not { } id)
        {
            if (command == BuiltinCommand.Clear) app.Shell.StartDraft();
            return;
        }
        switch (command)
        {
            case BuiltinCommand.Clear: fresh.Add(id); Tell(); break;
            case BuiltinCommand.Compact: await CompactAsync(id); break;
            case BuiltinCommand.Fork: await ForkAsync(id); break;
            case BuiltinCommand.Settle: app.Commands.Run("thread.settle"); break;
            case BuiltinCommand.Side or BuiltinCommand.Btw:
                if (Thread?.isSideChat == true) app.Toasts.Show(ToastKind.Info, Texts.Composer_NoSideOfSide);
                else app.Shell.Panel = app.Shell.Panel.OpenTab("sidechat");
                break;
        }
    }

    private async Task<bool> CompactAsync(string id)
    {
        var answer = await app.Core.DispatchAsync(new { type = "trigger_compaction", thread_id = id, fork_session_id = "cmp_" + Guid.NewGuid().ToString("N")[..8] });
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, Texts.Composer_CompactFailed, Rust.ActionFailureText((ushort)answer.Status, answer.Body));
        await app.Core.RefreshAsync();
        return answer.Ok;
    }

    private async Task ForkAsync(string id)
    {
        var next = "thr_" + Guid.NewGuid().ToString("N")[..8];
        var answer = await app.Core.DispatchAsync(new { type = "fork_thread", new_thread_id = next, source_thread_id = id, up_to_ordinal = (ulong?)null, title = (string?)null });
        if (!answer.Ok)
        {
            app.Toasts.Show(ToastKind.Error, Texts.Composer_ForkFailed, Rust.ActionFailureText((ushort)answer.Status, answer.Body));
            return;
        }
        await app.Core.RefreshAsync();
        app.Shell.Open(next);
    }

    // Sending

    /// <summary>
    /// The button and the keys. With Ctrl or Alt the window goes elsewhere once the message left: a new chat, the
    /// next thread, or the page of a new chat again ("Start in background").
    /// </summary>
    public async Task SendAsync(bool ctrl = false, bool alt = false, bool shift = false)
    {
        if (Question is { } q)
        {
            if (q.CanSubmit(Text) && await q.SubmitAsync(Text)) Put("");
            return;
        }
        if (!CanSend)
        {
            if (!Paused) return;
            Put(Texts.Composer_Continue);
        }
        var (from, working, enter) = (ThreadId, Working, !SendsWithCtrl);
        var sent = SubmitAsync(alternate: ctrl && (!SendsWithCtrl || shift));
        if (from is null)
        {
            if (ctrl && (alt || enter))
            {
                await sent;
                if (ThreadId is not null) app.Shell.StartDraft();
            }
        }
        else if (!working && ctrl && alt)
        {
            await Task.Delay(150);
            app.Shell.StartDraft();
        }
        else if (!working && ctrl && enter && NextThread(from) is { } next)
        {
            await Task.Delay(150);
            app.Shell.Open(next);
        }
        await sent;
    }

    private string? NextThread(string from)
    {
        var order = app.Shell.NavigationOrder.ToList();
        return order.Count < 2 ? null : order[(order.IndexOf(from) + 1) % order.Count];
    }

    /// <summary>Sends what is written. <paramref name="alternate"/>: queued instead of steered for this message, or the reverse.</summary>
    public async Task SubmitAsync(bool alternate = false)
    {
        if (!CanSend) return;
        if (!Online)
        {
            Held = true;
            return;
        }
        if (Queue.Editing is not null)
        {
            var (text, kept) = (Text, Files.Ready);
            Clear();
            await Queue.CommitEditAsync(text, kept);
            return;
        }
        var typed = Rust.TypedCommand(Text);
        if (typed is { command: BuiltinCommand.Side or BuiltinCommand.Btw } side)
        {
            Clear();
            await StartSideChatAsync(side.argument);
            return;
        }
        var id = ThreadId;
        if (id is not null && Working)
        {
            await FollowUpAsync(id, alternate);
            return;
        }
        if (id is not null && typed is { argument: "", command: BuiltinCommand.Compact or BuiltinCommand.Fork or BuiltinCommand.Settle } own)
        {
            Clear();
            await RunAsync(own.command);
            return;
        }
        await SendTurnAsync(id);
    }

    private void Clear()
    {
        loading = true;
        Put("");
        loading = false;
        Files.Set([]);
        Menu.Close();
        Tell();
    }

    /// <summary>The whole message, and its files; the composer is empty after.</summary>
    private (string Text, List<TurnAttachment> Files) Take()
    {
        var text = Rust.MessageToSend(Text, [.. citations.Select(c => new ComposerCitation(c.Text, c.Comment))], ReplyTo, Triage);
        List<TurnAttachment> files = [.. Files.Ready];
        citations.Clear();
        ReplyTo = null;
        Triage = false;
        Clear();
        return (text, files);
    }

    /// <summary>A message the daemon did not take comes back, unless something new was written.</summary>
    private void GiveBack(string text, List<TurnAttachment> files)
    {
        if (Text.Trim().Length == 0) Put(text);
        Files.GiveBack(files);
    }

    private void Failed(string thread, string why)
    {
        app.Banners.SendFailure = (thread, why, false);
        app.Banners.Refresh();
    }

    private async Task StartSideChatAsync(string question)
    {
        if (Thread?.isSideChat == true)
        {
            app.Toasts.Show(ToastKind.Info, Texts.Composer_NoSideOfSide);
            return;
        }
        app.Shell.Panel = app.Shell.Panel.OpenTab("sidechat");
        if (ThreadId is not { } parent || question.Length == 0) return;
        var provider = app.Daemon.Text("default_provider_instance_id", "");
        if (Rust.NewSideChat(question, [], Thread?.projectId ?? ProjectInfo.NoProjectId, parent, provider.Length > 0 ? provider : null) is not { } chat) return;
        var made = await app.Core.CreateThreadAsync(chat);
        if (made?.failure is { } why) { app.Toasts.Show(ToastKind.Error, Texts.Composer_NotStarted, why); return; }
        if (made is null) return;
        app.Conversation.ShowSideChat(made.threadId);
        await app.Core.SendTurnAsync(Turn(made.threadId, question, []), null);
    }

    internal static OutgoingTurn Turn(string thread, string text, List<TurnAttachment> files) => new(thread, text, files, null, null, null, null, new TurnOptions(), null, null);

    /// <summary>A message typed while a turn runs: the daemon steers or queues it.</summary>
    private async Task FollowUpAsync(string id, bool alternate)
    {
        var provider = Thread?.providerInstanceId ?? "";
        var target = Models.Target(provider, DraftProvider);
        var (text, files) = Take();
        if (target.provider != provider && provider.Length > 0)
        {
            // Another provider was picked: a steer would drop the switch, so it goes as a turn that waits.
            var turn = Turn(id, text, files) with { provider = target.provider, model = target.model, runtimeMode = Mode, interactionMode = Plan ? "plan" : "default", options = Models.Options() };
            var sent = await app.Core.SendTurnAsync(turn, new TargetThread(provider, Thread?.status ?? ""));
            if (sent.failure is { } why) { GiveBack(text, files); Failed(id, why); }
            await Queue.ShowAsync(id);
            return;
        }
        await MoveOldSettingAsync();
        var preference = app.Prefs.Text(FollowUpKey);
        var answer = await app.Core.PostAsync($"/api/threads/{id}/followup", new
        {
            client_msg_id = "fu_" + Guid.NewGuid().ToString("N")[..12], text, mode = Rust.FollowUpRequestMode(FollowUpSetting, preference, alternate), attachments = files.Select(Wire),
        });
        if (answer.Status is 404 or 405)
        {
            await OldFollowUpAsync(id, text, files, Rust.FollowUpBehavior(preference, alternate));
            return;
        }
        if (answer.Ok && Rust.FollowUpRecord(answer.Body) is { } record)
        {
            if (!record.startedTurn) Queue.Labels.Upsert(id, record);
        }
        else
        {
            GiveBack(text, files);
            Failed(id, answer.Status != 0 && answer.Body.Length > 0 ? answer.Body : Texts.Composer_NotSent);
        }
        await Queue.ShowAsync(id);
    }

    private static object Wire(TurnAttachment a) => new { hash_blake3 = a.hashBlake3, filename = a.filename, mime = a.mime, size_bytes = a.sizeBytes };

    /// <summary>For a daemon without the route: a steer takes no file, so a message with files is queued.</summary>
    private async Task OldFollowUpAsync(string id, string text, List<TurnAttachment> files, string behavior)
    {
        var steer = behavior == "steer" && files.Count == 0;
        var answer = steer
            ? await app.Core.DispatchAsync(new { type = "steer_run", thread_id = id, steer_id = "str_" + Guid.NewGuid().ToString("N")[..8], text, decline_pending_request = false })
            : await app.Core.DispatchAsync(new { type = "queue_turn", thread_id = id, run_id = "run_" + Guid.NewGuid().ToString("N")[..8], text, attachments = files.Select(Wire) });
        if (!answer.Ok)
        {
            GiveBack(text, files);
            Failed(id, steer ? Texts.Composer_NotSent : Texts.Composer_NotQueued);
        }
        await Queue.ShowAsync(id);
    }

    /// <summary>The choice this device kept before the daemon had one goes to it, once.</summary>
    private async Task MoveOldSettingAsync()
    {
        var known = app.Daemon.Text("follow_up_mode", "");
        if (Rust.FollowUpToMigrate(app.Prefs.State, FollowUpKey, known.Length > 0 ? known : null) is { } old && await app.Daemon.SetAsync("follow_up_mode", old)) Rust.FollowUpMigrationDone(app.Prefs.State);
    }

    /// <summary>The provider of a new thread without a chosen model: the one of its project when it is ready.</summary>
    private string DraftProvider
    {
        get
        {
            var own = app.Shell.DraftProject?.Full.defaultProviderInstanceId ?? "";
            return own.Length > 0 && Providers.Of(own)?.available == true ? own : "claude-default";
        }
    }

    private async Task SendTurnAsync(string? id)
    {
        var several = id is null && Models.Several.Count > 1 ? Models.TakeSeveral() : [];
        var project = app.Shell.DraftProject ?? app.Shell.Projects.FirstOrDefault();
        if (id is null && project is null)
        {
            app.Commands.Run("addProject");
            return;
        }
        var (mode, plan, options) = (Mode, Plan ? "plan" : "default", Models.Options());
        var target = Models.Target(id is null ? null : Thread?.providerInstanceId, DraftProvider);
        var written = Text;
        var (text, files) = Take();
        if (several.Count > 1)
        {
            foreach (var key in several) await SendToModelAsync(project!.Id, key, text, files, mode, plan);
            return;
        }
        if (id is null)
        {
            var made = await CreateAsync(project!, text, target.provider, mode, plan);
            if (made is null) { GiveBack(written, files); return; }
            id = made;
        }
        await BeforeAsync(id);
        var known = app.Facts.Thread(id);
        var turn = Turn(id, text, files) with { provider = target.provider, model = target.model, runtimeMode = mode, interactionMode = plan, options = options };
        var sent = await app.Core.SendTurnAsync(turn, known is null ? null : new TargetThread(known.providerInstanceId, known.status));
        if (sent.failure is not { } why) return;
        if (ThreadId == id) GiveBack(written, files);
        Failed(id, why);
    }

    /// <summary>The thread is born with its first message; null: refused, and the user was told.</summary>
    private async Task<string?> CreateAsync(ProjectInfo project, string text, string provider, string mode, string plan)
    {
        IReadOnlyList<ProjectScript> scripts = UseWorktree ? Scripts.ForWorktrees(project.Id) : [];
        if (!await Scripts.MayRunAsync(project, scripts)) return null;
        var several = UseWorktree && Repositories.Count > 1;
        var chosen = RepositoryChoice.selected;
        if (several) await app.Core.RequestAsync("PUT", $"/api/projects/{project.Id}/worktree-repositories", JsonSerializer.Serialize(new { repositories = chosen }));
        var branch = UseWorktree && BaseBranch.Length > 0 ? BaseBranch : null;
        var made = await app.Core.CreateThreadAsync(new NewThread(project.Id, Rust.DraftThreadTitle(text, null), provider, null, mode, plan, UseWorktree, branch, false, null, null, null));
        if (made is null || made.failure is not null)
        {
            app.Toasts.Show(ToastKind.Error, Texts.Composer_NotStarted, made?.failure ?? "");
            return null;
        }
        if (Picked is { } old)
        {
            Picked = null;
            await app.Core.DispatchAsync(new { type = "worktree_bound", thread_id = made.threadId, branch = old.Branch, worktree_path = old.Path });
        }
        await app.Core.RefreshAsync();
        app.Shell.Open(made.threadId);
        _ = Scripts.RunWhenReadyAsync(made.threadId, scripts);
        return made.threadId;
    }

    /// <summary>A new session after /clear, or a summary of the history first.</summary>
    private async Task BeforeAsync(string id)
    {
        if (fresh.Remove(id))
        {
            Tell();
            await app.Core.PostAsync($"/api/threads/{id}/fresh-session");
            return;
        }
        if (id != ThreadId || KeepHistory || CompactTokens is null) return;
        if (!await CompactAsync(id)) return;
        for (var i = 0; i < 240; i++)
        {
            await Task.Delay(250);
            if (app.Facts.Thread(id) is not { } t || !Rust.IsRunWorking(t.status)) break;
        }
        KeepHistory = false;
    }

    /// <summary>"Choose models": a thread for each model, in a worktree of its own, with the same message.</summary>
    private async Task SendToModelAsync(string project, string key, string text, List<TurnAttachment> files, string mode, string plan)
    {
        var m = Models.Model(key);
        var name = m?.shortLabel ?? key;
        if (m is null || Providers.Of(m.instanceId)?.available != true)
        {
            app.Toasts.Show(ToastKind.Error, Texts.Composer_ProviderGone.Fill(("name", name)));
            return;
        }
        var made = await app.Core.CreateThreadAsync(new NewThread(project, Rust.DraftThreadTitle(text.Trim().Length == 0 ? "" : text, name), m.instanceId, m.modelId, mode, plan, true, null, false, null, null, null));
        if (made is null || made.failure is not null) { app.Toasts.Show(ToastKind.Error, Texts.Composer_NotStarted, made?.failure ?? ""); return; }
        var turn = Turn(made.threadId, text, files) with { provider = m.instanceId, model = m.modelId, runtimeMode = mode, interactionMode = plan, options = Models.Options(key) };
        var sent = await app.Core.SendTurnAsync(turn, null);
        if (sent.failure is { } why) app.Toasts.Show(ToastKind.Error, Texts.Composer_NotSent, why);
        await app.Core.RefreshAsync();
    }

    // Out of the archive

    public string ArchiveError { get; private set; } = "";
    public bool Unarchiving { get; private set; }

    public async Task UnarchiveAsync()
    {
        if (ThreadId is not { } id || Unarchiving) return;
        Unarchiving = true;
        Tell();
        var answer = await app.Core.PostAsync("/api/threads/archive", new { thread_ids = new[] { id }, archived = false });
        var result = Rust.ThreadBulkResult((ushort)answer.Status, answer.Body, [id]);
        ArchiveError = result.done.Contains(id) ? "" : result.failures.Values.FirstOrDefault() is { Length: > 0 } why ? why : Texts.Archived_Failed;
        Unarchiving = false;
        await app.Core.RefreshAsync();
        Tell();
    }

    /// <summary>The thread on screen is archived: the daemon takes no message for it.</summary>
    public bool Archived => ThreadId is { } id && (app.Shell.Sidebar.Archived.Contains(id) || Thread?.archivedAtMs is not null) && app.Facts.Thread(id) is null;
}

/// <summary>"33 KB", "1.2 MB", as the Mac writes the size of a file.</summary>
public static class FileSize
{
    public static string Of(long bytes)
    {
        string[] units = ["bytes", "KB", "MB", "GB", "TB"];
        double n = bytes;
        var u = 0;
        while (n >= 1000 && u < units.Length - 1) { n /= 1000; u++; }
        return u == 0 ? bytes == 1 ? "1 byte" : $"{bytes} bytes" : $"{(u == 1 ? Math.Round(n) : Math.Round(n, 1)).ToString(System.Globalization.CultureInfo.InvariantCulture)} {units[u]}";
    }
}
