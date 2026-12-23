using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary><see cref="ICoreClient"/> on fondation-client-core, through its generated bindings.</summary>
public sealed class CoreClient : ICoreClient
{
    private readonly FondationClient client;

    /// <summary>Reads the disk (cache, secure store): call it off the UI thread.</summary>
    public CoreClient(string dataDirectory, string secretsDirectory, Action<string> log)
    {
        Directory.CreateDirectory(dataDirectory);
        client = new FondationClient(
            dataDirectory, new DpapiSecureStore(secretsDirectory), new Observer(this), new Log(log));
    }

    public event Action<CoreEvent>? Event;

    public CoreConnection Connection => Map(client.ConnectionState());

    public ShellInfo? Shell => client.Shell() is { } s
        ? new ShellInfo(
            s.environmentName,
            s.projects.ConvertAll(p => new ProjectInfo(p.id, p.name, p.rootPath)),
            s.activeThreads.ConvertAll(t => new ThreadInfo(t.id, t.projectId, t.title, t.status, t.updatedAtMs)),
            s.settledCount)
        : null;

    public async Task ConnectLocalAsync(Uri baseUrl, string? apiToken)
    {
        try
        {
            await client.Attach(baseUrl.GetLeftPart(UriPartial.Authority), apiToken).ConfigureAwait(false);
        }
        finally
        {
            // After a failed first load too: the client is attached, and Start retries.
            client.Start();
        }
    }

    public Task OpenThreadAsync(string threadId) => client.OpenThread(threadId);

    public IReadOnlyList<TimelineEntry> Timeline(string threadId) =>
        client.Timeline(threadId).ConvertAll(i => new TimelineEntry(i.id, i.ordinal, Map(i.kind), i.text, i.streaming));

    public void Dispose()
    {
        client.Stop();
        client.Dispose();
    }

    private static TimelineRole Map(TimelineKind kind) => kind switch
    {
        TimelineKind.User => TimelineRole.User,
        TimelineKind.Assistant => TimelineRole.Assistant,
        TimelineKind.Tool => TimelineRole.Tool,
        TimelineKind.Approval => TimelineRole.Approval,
        TimelineKind.Question => TimelineRole.Question,
        _ => TimelineRole.Other,
    };

    private static CoreConnection Map(ConnectionState state) => state switch
    {
        ConnectionState.Online => CoreConnection.Online,
        ConnectionState.Connecting => CoreConnection.Connecting,
        ConnectionState.Revoked => CoreConnection.Revoked,
        ConnectionState.Incompatible => CoreConnection.Incompatible,
        ConnectionState.SignInRequired => CoreConnection.SignInRequired,
        ConnectionState.AccountRootChanged => CoreConnection.AccountRootChanged,
        _ => CoreConnection.Offline,
    };

    /// <summary>The core keeps its observer: it holds the client weakly, or neither is ever freed.</summary>
    private sealed class Observer(CoreClient owner) : ClientObserver
    {
        private readonly WeakReference<CoreClient> owner = new(owner);

        public void OnEvent(ClientEvent @event)
        {
            if (!owner.TryGetTarget(out var target)) return;
            CoreEvent? e = @event switch
            {
                ClientEvent.ConnectionStateChanged c => new CoreEvent.ConnectionChanged(Map(c.state)),
                ClientEvent.ShellChanged => new CoreEvent.ShellChanged(),
                ClientEvent.TimelineDelta d => new CoreEvent.TimelineChanged(d.threadId),
                ClientEvent.ApprovalRequested a => new CoreEvent.TimelineChanged(a.threadId),
                ClientEvent.NoticePosted n => new CoreEvent.Notice(n.message),
                _ => null,
            };
            if (e is not null) target.Event?.Invoke(e);
        }
    }

    private sealed class Log(Action<string> write) : Logger
    {
        void Logger.Log(LogLevel level, string message)
        {
            if (level != LogLevel.Debug) write($"core {level}: {message}");
        }
    }
}
