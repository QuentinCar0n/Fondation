using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Composer;

/// <summary>
/// The messages that wait behind the turn of the open thread. The daemon keeps them, for every device; what is
/// done here shows at once, then the list is read again (QueuedMessagesStore). Lives on the UI thread.
/// </summary>
public sealed class MessageQueue(ICoreClient core)
{
    private string? thread;
    private List<QueuedTurn> list = [];

    public event Action? Changed;

    internal IReadOnlyList<QueuedTurn> Messages => list;

    /// <summary>After a stop, a failure or a usage limit nothing leaves until "Resume queue".</summary>
    public bool Held { get; private set; }

    /// <summary>Why the last "Resume queue" did not work, or "".</summary>
    public string ResumeError { get; private set; } = "";

    /// <summary>The message whose text is in the composer.</summary>
    internal QueuedTurn? Editing { get; private set; }

    /// <summary>What the daemon decided for each message typed during a turn, for the labels.</summary>
    internal FollowUpLabels Labels { get; } = new();

    /// <summary>Reads the queue of the thread; null: none is open.</summary>
    public async Task ShowAsync(string? threadId)
    {
        if (thread != threadId)
        {
            thread = threadId;
            (list, Held, Editing, ResumeError) = ([], false, null, "");
            Changed?.Invoke();
        }
        if (threadId is null) return;
        if (Labels.ShouldLoad(threadId))
        {
            var labels = await core.GetAsync($"/api/threads/{threadId}/followups");
            if (labels.Ok) Labels.Set(threadId, labels.Body);
        }
        var answer = await core.GetAsync($"/api/threads/{threadId}/queue");
        if (thread != threadId || !answer.Ok || Rust.TurnQueue(answer.Body) is not { } queue) return;
        list = queue.queued;
        Held = queue.isHeld;
        if (!Held) ResumeError = "";
        if (Editing is { } e && list.All(m => m.runId != e.runId)) Editing = null;
        Changed?.Invoke();
    }

    /// <summary>"Queued: ..." when the daemon queued the message by itself, or "".</summary>
    internal string LabelOf(QueuedTurn m) => thread is null ? "" : Labels.Queued(thread, m.runId)?.help ?? "";

    internal void Edit(QueuedTurn m)
    {
        Editing = m;
        Changed?.Invoke();
    }

    public void CancelEdit()
    {
        Editing = null;
        Changed?.Invoke();
    }

    /// <summary>The composer is sent while it edits: the message keeps its place; without anything left it goes. Answers why the daemon did not take the change; null: it did.</summary>
    internal async Task<string?> CommitEditAsync(string text, IReadOnlyList<TurnAttachment> files)
    {
        if (Editing is not { } m) return null;
        Editing = null;
        List<TurnAttachment> kept = [.. files.Where(f => m.attachments.Any(a => a.hashBlake3 == f.hashBlake3))];
        if (text.Trim().Length == 0 && kept.Count == 0)
        {
            await RemoveAsync(m);
            return null;
        }
        list = [.. list.Select(x => x.runId == m.runId ? x with { text = text, attachments = kept } : x)];
        Changed?.Invoke();
        var answer = await Call("PATCH", m.runId, Rust.EditQueuedTurnBody(text, kept));
        return answer.Ok ? null : Rust.ActionFailureText((ushort)answer.Status, answer.Body);
    }

    internal Task RemoveAsync(QueuedTurn m)
    {
        Drop(m);
        return Call("DELETE", m.runId, null);
    }

    internal Task MoveToFrontAsync(QueuedTurn m)
    {
        if (list.Count == 0 || list[0].runId == m.runId) return Task.CompletedTask;
        var first = list[0].runId;
        list = [m, .. list.Where(x => x.runId != m.runId)];
        Changed?.Invoke();
        return Call("POST", m.runId + "/move", System.Text.Json.JsonSerializer.Serialize(new { before_run_id = first }));
    }

    /// <summary>A command of the provider cannot join the turn that runs: it goes to the front instead.</summary>
    internal Task SendNowAsync(QueuedTurn m, bool working)
    {
        if (Rust.SendNowTexts(m.text, working).movesToFront) return MoveToFrontAsync(m);
        Drop(m);
        return Call("POST", m.runId + "/send-now", "{}");
    }

    public async Task ResumeAsync()
    {
        if (thread is not { } id) return;
        var answer = await core.PostAsync($"/api/threads/{id}/queue/resume");
        ResumeError = Rust.QueueResumeFailure((ushort)answer.Status, answer.Body) ?? "";
        await ShowAsync(id);
        Changed?.Invoke();
    }

    private void Drop(QueuedTurn m)
    {
        list = [.. list.Where(x => x.runId != m.runId)];
        if (Editing?.runId == m.runId) Editing = null;
        Changed?.Invoke();
    }

    private async Task<CoreAnswer> Call(string method, string path, string? body)
    {
        if (thread is not { } id) return new(0, "");
        var answer = await core.RequestAsync(method, $"/api/threads/{id}/queue/{path}", body);
        await ShowAsync(id);
        return answer;
    }
}
