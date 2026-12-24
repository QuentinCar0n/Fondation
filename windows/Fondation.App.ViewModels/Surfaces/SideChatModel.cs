using Fondation.App.Approvals;
using Fondation.App.Composer;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Surfaces;

/// <summary>
/// The side chat of the open thread (SideChatView): its latest one comes back with it, the first message makes one.
/// Lives on the UI thread.
/// </summary>
public sealed class SideChatModel
{
    private readonly AppModel app;
    private string? parent;
    private int round;
    private bool sending;
    private string state = "";

    /// <summary>A message, or its new chat, that got no answer: the daemon may have it. Sent again, it keeps its ids and runs once.</summary>
    private (string Text, List<TurnAttachment> Files, string? Parent, string Thread, string? Run, string Key)? lost, lostChat;

    public SideChatModel(AppModel app)
    {
        this.app = app;
        Page = new ThreadPageViewModel(app.Core, app.Prefs, app.Post, app.Log) { Side = true };
        Files = new AttachmentTray(app.Core, app.Post, Path.Combine(AppPaths.Root, "pasted"));
        Questions = new QuestionWatch(app, null, Page);
        Files.Changed += Tell;
        Page.Updated += Tell;
        Questions.Changed += Tell;
        app.Shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.ThreadId)) _ = RestoreAsync(); };
        app.Core.Event += e => { if (e is CoreEvent.TimelineChanged t) app.Post(() => Page.Refresh(t.ThreadId)); };
        app.Facts.Changed += () =>
        {
            if (Page.ThreadId is not { } id) return;
            // The live row at the end follows the state of the thread, which may change without a new message.
            var now = $"{id} {app.Facts.Thread(id)?.status}";
            if (now != state) Page.Refresh(id);
            state = now;
            Tell();
        };
        app.Conversation.SideChatAsked += id => { round++; _ = Page.OpenAsync(id); Tell(); };
        _ = RestoreAsync();
    }

    public event Action? Changed;

    public ThreadPageViewModel Page { get; }
    public AttachmentTray Files { get; }
    public QuestionWatch Questions { get; }

    /// <summary>The draft: it stays while its tab is closed.</summary>
    public string Text { get; private set; } = "";

    public string Title => Page.Thread?.title is { Length: > 0 } t ? t : Texts.Side_Title;
    public bool HasThread => Page.ThreadId is not null;
    public bool HasMessages => Page.Rows.Count > 0;

    private IPendingQuestion? Question => Questions.Current;

    public string Placeholder => Question?.Placeholder ?? Texts.Side_Placeholder;

    public bool CanSend => !sending && (Question is { } q ? q.CanSubmit(Text) : Text.Trim().Length > 0 || Files.Count > 0) && Files.Uploads.All(u => u.Failed);

    private void Tell() => Changed?.Invoke();

    public void SetText(string text)
    {
        Text = text;
        Tell();
    }

    /// <summary>The latest side chat of the thread: from the list, else from its family, where a settled one is too.</summary>
    internal async Task RestoreAsync()
    {
        if (app.Shell.ThreadId == parent && parent is not null) return;
        parent = app.Shell.ThreadId;
        var mine = ++round;
        if (parent is not { } of) { await Page.OpenAsync(null); Tell(); return; }
        var id = Latest(of, app.Facts.Threads);
        if (id is null)
        {
            if (Page.ThreadId is not null) await Page.OpenAsync(null);
            Tell();
            var family = await app.Core.GetAsync($"/api/threads/{Uri.EscapeDataString(of)}/family");
            if (mine != round || !family.Ok) return;
            id = Latest(of, Rust.ThreadList(family.Body));
        }
        if (mine != round || id is null) return;
        await Page.OpenAsync(id);
        Tell();
    }

    private static string? Latest(string of, IEnumerable<ThreadView> threads) => Rust.LatestSideChat(of, [.. threads.Select(t => new SideChatThread(t.id, t.isSideChat, t.parentThreadId, t.lastSeq))]);

    /// <summary>The first message makes the side chat, in the active project, with the open thread as its parent.</summary>
    public async Task SendAsync()
    {
        if (!CanSend) return;
        if (Question is { } question)
        {
            if (await question.SubmitAsync(Text)) Text = "";
            Tell();
            return;
        }
        var (text, files) = (Text.Trim(), Files.Ready.ToList());
        (Text, sending) = ("", true);
        Files.Set([]);
        try
        {
            var id = Page.ThreadId;
            if (id is null)
            {
                var provider = app.Daemon.Text("default_provider_instance_id", "");
                if (Rust.NewSideChat(text, files, app.Shell.ActiveProject?.Id ?? ProjectInfo.NoProjectId, app.Shell.ThreadId, provider.Length > 0 ? provider : null) is not { } chat) return;
                var mine = round;
                if (lostChat is { } c && c.Text == text && c.Parent == chat.parentThreadId && c.Files.SequenceEqual(files)) chat = chat with { threadId = c.Thread, idempotencyKey = c.Key };
                var made = await app.Core.CreateThreadAsync(chat);
                lostChat = made is { failure: not null, status: 0 or >= 500 } ? (text, files, chat.parentThreadId, made.threadId, null, made.idempotencyKey) : null;
                if (made?.failure is { } why || made is null) { Back(text, files, made?.failure); return; }
                id = made.threadId;
                // The reader went to another thread meanwhile: the message still leaves.
                if (mine == round) { round++; await Page.OpenAsync(id); }
            }
            var turn = ComposerViewModel.Turn(id, text, files);
            if (lost is { } l && l.Thread == id && l.Text == text && l.Files.SequenceEqual(files)) turn = turn with { runId = l.Run, idempotencyKey = l.Key };
            var sent = await app.Core.SendTurnAsync(turn, null);
            lost = sent is { failure: not null, status: 0 or >= 500, idempotencyKey: { } key } ? (text, files, null, id, sent.runId, key) : null;
            if (sent.failure is { } refused) Back(text, files, refused);
            else Page.GoToEnd();
        }
        finally
        {
            sending = false;
            Tell();
        }
    }

    private void Back(string text, List<TurnAttachment> files, string? why)
    {
        // Before what was typed since: nothing is lost.
        Text = Text.Length == 0 ? text : Rust.PromptWithLine(text, Text);
        Files.GiveBack(files);
        app.Toasts.Show(ToastKind.Error, Texts.Composer_NotStarted, why ?? "");
    }

    /// <summary>"@side-chat:id" in the next message of the thread.</summary>
    public void AddToChat()
    {
        if (Page.ThreadId is { } id && HasMessages) app.Conversation.Composer?.Append($"@side-chat:{id} ");
    }

    public void OpenInMain()
    {
        if (Page.ThreadId is not { } id) return;
        app.Shell.Panel = app.Shell.Panel.CloseTab("sidechat");
        app.Shell.Open(id);
    }

    public async Task DeleteAsync()
    {
        if (Page.ThreadId is not { } id) return;
        var answer = await app.Core.DispatchAsync(new { type = "delete_thread", thread_id = id });
        if (!answer.Ok) { app.Toasts.Show(ToastKind.Error, Texts.Delete_Failed, answer.Failure); return; }
        round++;
        await Page.OpenAsync(null);
        Tell();
        await app.Core.RefreshAsync();
    }
}
