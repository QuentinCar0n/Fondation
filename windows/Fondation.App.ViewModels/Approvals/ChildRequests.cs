using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Approvals;

/// <summary>
/// The open requests of the sub-agents of a chat, answered above its composer (CoordinatorChildRequests.swift). The
/// list is read again every 3 seconds while it can be seen, and after each answer. Lives on the UI thread.
/// </summary>
public sealed class ChildRequests
{
    private readonly AppModel app;
    private readonly RequestsModel requests;
    private readonly HashSet<string> answering = [];
    private bool reading;

    public ChildRequests(AppModel app, RequestsModel requests)
    {
        (this.app, this.requests) = (app, requests);
        app.Shell.ThreadChanged += (_, _) => { Take([]); _ = RefreshAsync(); };
    }

    internal IReadOnlyList<ChildRequest> All { get; private set; } = [];

    /// <summary>What the daemon said of the last answer to a request, by the id of the request.</summary>
    public Dictionary<string, string> Errors { get; } = [];

    public bool IsAnswering(string id) => answering.Contains(id);

    /// <summary>The list, or the state of an answer.</summary>
    public event Action? Changed;

    public async Task RefreshAsync()
    {
        if (reading || app.Shell.ThreadId is not { } id || app.Core.Connection != CoreConnection.Online) return;
        reading = true;
        try
        {
            // An older daemon has the approvals only. A list that cannot be read keeps what is shown.
            var list = await ReadAsync(id, "child-requests") ?? await ReadAsync(id, "child-approvals");
            if (list is not null && app.Shell.ThreadId == id) Take(list);
        }
        finally { reading = false; }
        if (app.Shell.ThreadId is { } now && now != id) await RefreshAsync();
    }

    private async Task<List<ChildRequest>?> ReadAsync(string thread, string route)
    {
        var answer = await app.Core.GetAsync($"/api/threads/{thread}/{route}");
        return answer.Ok ? Rust.ChildRequests(answer.Body) : null;
    }

    private void Take(List<ChildRequest> next)
    {
        if (next.Count == All.Count && next.Zip(All).All(p => Same(p.First, p.Second))) return;
        All = next;
        foreach (var gone in Errors.Keys.Where(k => next.All(r => r.id != k)).ToList()) Errors.Remove(gone);
        // The banner "Subagent waiting" leaves out those that are answered here.
        app.Banners.ShownInline.Clear();
        app.Banners.ShownInline.UnionWith(next.Select(r => r.threadId));
        app.Banners.Refresh();
        Changed?.Invoke();
    }

    /// <summary>The records of the core compare their lists by reference.</summary>
    private static bool Same(ChildRequest a, ChildRequest b) => a.id == b.id && a.title == b.title && (a.kind, b.kind) switch
    {
        (ChildRequestKind.Question x, ChildRequestKind.Question y) => x.prompt == y.prompt && x.options.SequenceEqual(y.options),
        (var x, var y) => x == y,
    };

    /// <summary>True: it was taken. False: the text stays in the field for another try.</summary>
    internal Task<bool> AnswerAsync(ChildRequest request, string text) => OnceAsync(request, async id =>
    {
        if (Rust.ChildAnswer(text) is not { } answer) return false;
        var result = await app.Core.DispatchJsonAsync(Rust.AnswerQuestionCommand(request.threadId, id, answer, []));
        if (!result.Ok) requests.Fail(Texts.Question_AnswerFailed, result);
        return result.Ok;
    });

    internal Task<bool> ApproveAsync(ChildRequest request, ApprovalVerb verb) => OnceAsync(request, async id =>
    {
        var scope = Rust.ApprovalAnswer(verb, null) switch { ApprovalDecisionValue.ApproveOnce => ApprovalScope.Once, ApprovalDecisionValue.ApproveSession => ApprovalScope.Session, _ => ApprovalScope.Decline };
        var result = await app.Core.RequestAsync("POST", $"/api/threads/{request.threadId}/child-approvals/{Uri.EscapeDataString(id)}", Rust.ChildApprovalBody(scope));
        if (Rust.ChildApprovalFailure((ushort)result.Status, result.Body) is { } why) Errors[request.id] = why;
        return result.Ok;
    });

    private async Task<bool> OnceAsync(ChildRequest request, Func<string, Task<bool>> send)
    {
        if (request.requestId is not { } id || !answering.Add(request.id)) return false;
        Errors.Remove(request.id);
        Changed?.Invoke();
        try
        {
            var sent = await send(id);
            await RefreshAsync();
            return sent;
        }
        finally
        {
            answering.Remove(request.id);
            Changed?.Invoke();
        }
    }
}
