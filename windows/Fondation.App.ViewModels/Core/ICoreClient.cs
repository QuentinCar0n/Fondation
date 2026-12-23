namespace Fondation.App.Core;

/// <summary>Where the client stands with its daemon (the core's ConnectionState).</summary>
public enum CoreConnection { Offline, Connecting, Online, Revoked, Incompatible, SignInRequired, AccountRootChanged }

public sealed record ProjectInfo(string Id, string Name, string RootPath)
{
    /// <summary>The built-in project of the threads without a project.</summary>
    public const string NoProjectId = "prj_no_project";

    /// <summary>The hidden project of a bot: never shown as a project.</summary>
    public static bool IsBotProject(string? id) => id?.StartsWith("prj_bot_", StringComparison.Ordinal) == true;
}

public sealed record ThreadInfo(string Id, string? ProjectId, string Title, string Status, long UpdatedAtMs);

public sealed record ShellInfo(
    string EnvironmentName, IReadOnlyList<ProjectInfo> Projects, IReadOnlyList<ThreadInfo> Threads, ulong SettledCount);

public enum TimelineRole { User, Assistant, Tool, Approval, Question, Other }

public sealed record TimelineEntry(string Id, ulong Ordinal, TimelineRole Role, string Text, bool Streaming)
{
    /// <summary>
    /// The item type the timeline rows are registered under. The core gives a role only: until it gives the
    /// type of the item, these are the types that can be told.
    /// </summary>
    public string Type { get; init; } = Role switch
    {
        TimelineRole.User => "user_message",
        TimelineRole.Assistant => "assistant_message",
        TimelineRole.Tool => "tool",
        TimelineRole.Approval => "approval_request",
        TimelineRole.Question => "user_input_request",
        _ => "other",
    };
}

public abstract record CoreEvent
{
    public sealed record ConnectionChanged(CoreConnection State) : CoreEvent;
    public sealed record ShellChanged : CoreEvent;
    public sealed record TimelineChanged(string ThreadId) : CoreEvent;
    public sealed record Notice(string Message) : CoreEvent;
}

/// <summary>
/// The core as the app sees it. The generated bindings stay behind <see cref="CoreClient"/>: a page
/// that needs one more call adds it here, and the tests have a fake.
/// </summary>
public interface ICoreClient : IDisposable
{
    /// <summary>Raised on a thread of the core, never on the UI thread.</summary>
    event Action<CoreEvent>? Event;

    CoreConnection Connection { get; }

    /// <summary>The last shell known, from the cache before any connection.</summary>
    ShellInfo? Shell { get; }

    /// <summary>
    /// Points the client at a daemon with the API token of this PC, then follows it live. Throws
    /// when the first load fails; the client stays attached and retries by itself.
    /// </summary>
    Task ConnectLocalAsync(Uri baseUrl, string? apiToken);

    /// <summary>Stops following the daemon; the client stays usable from its cache.</summary>
    void Disconnect();

    Task OpenThreadAsync(string threadId);

    /// <summary>The daemon the client is attached to, or null.</summary>
    Uri? BaseUrl { get; }

    /// <summary>
    /// Any route of the daemon, with the credential of the connection. Never throws: no answer is status 0.
    /// The routes several areas use are in <see cref="CoreCalls"/>.
    /// </summary>
    Task<CoreAnswer> RequestAsync(string method, string path, string? json = null, CancellationToken stop = default);

    IReadOnlyList<TimelineEntry> Timeline(string threadId);
}
