using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Approvals;

/// <summary>
/// What a person answers to the requests of a thread: approvals, plans, secrets, reports. The words, the scopes and
/// the calls are the core's (<c>logic/approvals</c>). An answer that does not go through shows a toast. Lives on the
/// UI thread.
/// </summary>
public sealed class RequestsModel(AppModel app)
{
    /// <summary>The raw <c>kind</c> of an item: what the functions of the core read.</summary>
    internal static string? KindOf(string? itemJson)
    {
        if (itemJson is null) return null;
        try
        {
            using var item = JsonDocument.Parse(itemJson);
            return item.RootElement.TryGetProperty("kind", out var kind) ? kind.GetRawText() : null;
        }
        catch (JsonException) { return null; }
    }

    /// <summary>Answers an approval of a thread. False: the buttons come back at once.</summary>
    internal async Task<bool> ApproveAsync(string threadId, string requestId, ApprovalVerb verb, string? note = null)
    {
        var decision = Rust.ApprovalAnswer(verb, note);
        var answer = await app.Core.DispatchJsonAsync(Rust.RespondApprovalCommand(threadId, requestId, decision));
        if (!answer.Ok) Fail(decision is ApprovalDecisionValue.Deny ? Texts.Approval_DeclineFailed : Texts.Approval_ApproveFailed, answer);
        return answer.Ok;
    }

    /// <summary>"Approve and run" or "Revise" of a proposed plan.</summary>
    public async Task<bool> DecidePlanAsync(string threadId, string itemId, bool approved)
    {
        var answer = await app.Core.DispatchAsync(new { type = "approve_plan", thread_id = threadId, item_id = itemId, approved, feedback = approved ? null : "Adjust the plan" });
        if (!answer.Ok) Fail(approved ? Texts.Proposed_ApproveFailed : Texts.Proposed_ReviseFailed, answer);
        return answer.Ok;
    }

    /// <summary>Saves the values of a secret request. They go to the daemon once and are kept nowhere here.</summary>
    internal Task<bool> SaveSecretAsync(string threadId, SecretCard card, Dictionary<string, string> values)
    {
        if (card.requestId is not { } id) return Task.FromResult(false);
        if (card.hasFields) return CallAsync(threadId, new RequestAction.SecretSave(id, values));
        // One value without a name: the older form of the answer.
        return PostSecretAsync(threadId, id, values.GetValueOrDefault("") ?? "");
    }

    internal Task<bool> DeclineSecretAsync(string threadId, string requestId) => CallAsync(threadId, new RequestAction.SecretDecline(requestId));

    /// <summary>"Send" or "Don't send" of a report to the Fondation team.</summary>
    public Task<bool> AnswerFeedbackAsync(string threadId, string requestId, bool send, bool conversation) =>
        CallAsync(threadId, new RequestAction.Feedback(requestId, send, conversation));

    private async Task<bool> PostSecretAsync(string threadId, string requestId, string secret)
    {
        var answer = await app.Core.PostAsync($"/api/threads/{threadId}/requests/{Uri.EscapeDataString(requestId)}/secret", new { answer = new { type = "save", secret } });
        if (!answer.Ok) Fail(Texts.Question_AnswerFailed, answer);
        return answer.Ok;
    }

    private async Task<bool> CallAsync(string threadId, RequestAction action)
    {
        var call = Rust.RequestCall(threadId, action, "");
        var answer = await app.Core.RequestAsync("POST", call.path, call.body);
        if (Rust.RequestFailure((ushort)answer.Status, answer.Body) is { } why) app.Toasts.Show(ToastKind.Error, Texts.Question_AnswerFailed, why);
        return answer.Ok;
    }

    internal void Fail(string title, CoreAnswer answer) => app.Toasts.Show(ToastKind.Error, title, Rust.ActionFailureText((ushort)answer.Status, answer.Body));
}
