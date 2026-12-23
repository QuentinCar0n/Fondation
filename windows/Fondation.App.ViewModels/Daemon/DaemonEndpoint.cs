namespace Fondation.App.Daemon;

/// <summary>The daemon of this PC: where it listens, and the API token its local clients send.</summary>
public sealed class DaemonEndpoint(Uri baseUrl, string? apiToken)
{
    public Uri BaseUrl { get; } = baseUrl;

    public string? ApiToken { get; } = apiToken;

    /// <summary>Never the token: this text goes to logs.</summary>
    public override string ToString() => ApiToken is null ? $"{BaseUrl} (no token)" : BaseUrl.ToString();
}

public enum DaemonState
{
    /// <summary>Being looked for or started.</summary>
    Starting,
    Running,
    /// <summary>It owns the data folder and listens, but answers too slowly: nothing else is started.</summary>
    Busy,
    /// <summary>No fondationd.exe to start.</summary>
    NotFound,
    Failed,
}

public sealed record DaemonStatus(DaemonState State, string Detail);
