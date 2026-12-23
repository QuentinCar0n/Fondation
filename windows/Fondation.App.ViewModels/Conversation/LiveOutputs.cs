using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>
/// The output of the commands while they run: kept, cut and decoded by the core, told to the open rows ten
/// times a second at most. Lives on the UI thread.
/// </summary>
public sealed class LiveOutputs
{
    private readonly AppModel app;
    private readonly CommandOutputs outputs = new();
    private static readonly TimeSpan Pace = TimeSpan.FromMilliseconds(100);
    private int waiting;

    internal LiveOutputs(AppModel app)
    {
        this.app = app;
        ((ITimelineSource)app.Core).Listen("command_output_chunk");
        app.Core.Event += e =>
        {
            if (e is not CoreEvent.Stream { Name: "command_output_chunk" } s || !outputs.AppendChunk(s.Json)) return;
            // On a thread of the core: one flush for all that comes in the next tenth of a second.
            if (Interlocked.Exchange(ref waiting, 1) == 1) return;
            _ = Task.Delay(Pace).ContinueWith(_ =>
            {
                Interlocked.Exchange(ref waiting, 0);
                app.Post(Flush);
            }, TaskScheduler.Default);
        };
    }

    /// <summary>The command whose output changed.</summary>
    public event Action<string>? Changed;

    public string? Of(string commandId) => outputs.Text(commandId);

    /// <summary>The whole output, asked when a row opens. False: the daemon no longer has it.</summary>
    public async Task<bool> FetchAsync(string commandId)
    {
        if ((await app.Core.GetAsync("/api/command-output/" + Uri.EscapeDataString(commandId))).Json is not { } answer) return false;
        if (!answer.TryGetProperty("available", out var there) || !there.GetBoolean() || !answer.TryGetProperty("output", out var text)) return false;
        outputs.Set(commandId, text.GetString() ?? "");
        Flush();
        return true;
    }

    private void Flush()
    {
        foreach (var id in outputs.Flush()) Changed?.Invoke(id);
    }
}

