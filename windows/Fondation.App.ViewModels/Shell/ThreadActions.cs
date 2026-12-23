using Fondation.App.Core;

namespace Fondation.App.Shell;

/// <summary>
/// What the commands do to a thread: pin, settle, archive, stop, new title. The Mac says nothing when one
/// fails; here a toast does (ruling of the parity work).
/// </summary>
public sealed class ThreadActions(ICoreClient core, MachineFacts facts, ToastCenter toasts)
{
    public static object Turn(string threadId, string text) => new
    {
        type = "send_turn", thread_id = threadId, run_id = "run_" + Guid.NewGuid(), text, attachments = Array.Empty<object>(),
        model_id = (string?)null, provider_instance_id = (string?)null, runtime_mode = (string?)null, interaction_mode = (string?)null,
    };

    /// <summary>The home thread of a bot is not settled nor archived by a key.</summary>
    public bool IsBotHome(string id) => ProjectInfo.IsBotProject(facts.Thread(id)?.projectId);

    public bool IsSideChat(string id) => facts.Thread(id)?.isSideChat == true;

    public Task<bool> TogglePinAsync(string id) => Do(Texts.Thread_PinFailed, new
    {
        type = "update_thread", thread_id = id, title = (string?)null, provider_instance_id = (string?)null, model_id = (string?)null,
        runtime_mode = (string?)null, interaction_mode = (string?)null, pinned = facts.Thread(id)?.pinned != true, group_name = (string?)null,
    });

    public async Task<bool> RenameAsync(string id, string title)
    {
        var done = await Do(Texts.Thread_RenameFailed, new
        {
            type = "update_thread", thread_id = id, title, provider_instance_id = (string?)null, model_id = (string?)null, runtime_mode = (string?)null, interaction_mode = (string?)null,
            pinned = (bool?)null, group_name = (string?)null,
        });
        if (done) await core.RefreshAsync();
        return done;
    }

    public Task<bool> SettleAsync(string id, bool settled = true) => Do(Texts.Thread_PinFailed, new { type = "settle_thread", thread_id = id, settled });

    public Task<bool> ArchiveAsync(string id, bool archived = true) => Do(Texts.Thread_PinFailed, new { type = "archive_thread", thread_id = id, archived });

    public Task<bool> StopAsync(string id) => Do(Texts.Thread_StopFailed, new { type = "cancel_run", thread_id = id, reason = "user_stop" });

    public async Task<bool> RegenerateTitleAsync(string id) =>
        Told(Texts.Thread_RegenerateFailed, await core.PostAsync("/api/threads/regenerate-titles", new { thread_ids = new[] { id } }));

    public Task<bool> CreateProjectAsync(string name, string path) => Do(Texts.Project_AddFailed,
        new { type = "create_project", project_id = "prj_" + Guid.NewGuid(), name, root_path = path });

    private async Task<bool> Do(string failure, object command) => Told(failure, await core.DispatchAsync(command));

    private bool Told(string failure, CoreAnswer answer)
    {
        if (!answer.Ok) toasts.Show(ToastKind.Error, failure, Rust.ActionFailureText((ushort)answer.Status, answer.Body));
        return answer.Ok;
    }
}
