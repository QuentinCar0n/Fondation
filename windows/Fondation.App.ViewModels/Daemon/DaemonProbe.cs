using System.Net;
using System.Net.Sockets;
using System.Text.Json;

namespace Fondation.App.Daemon;

/// <summary>What answers on 127.0.0.1:port, asked without any credential.</summary>
public abstract record ProbeResult
{
    /// <summary>A Fondation daemon, with its environment id.</summary>
    public sealed record Healthy(string EnvironmentId) : ProbeResult;
    /// <summary>Something else answers there.</summary>
    public sealed record Foreign : ProbeResult;
    /// <summary>The port accepts connections but gave no answer in time.</summary>
    public sealed record Unresponsive : ProbeResult;
    public sealed record NotListening : ProbeResult;
}

public static class DaemonProbe
{
    // The system proxy would send 127.0.0.1 through it too.
    private static readonly HttpClient Http = new(new SocketsHttpHandler { UseProxy = false, AllowAutoRedirect = false })
    {
        Timeout = Timeout.InfiniteTimeSpan,
    };

    public static Uri Url(int port) => new($"http://127.0.0.1:{port}");

    public static async Task<ProbeResult> ProbeAsync(int port, TimeSpan timeout, CancellationToken stop = default)
    {
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(stop);
        limit.CancelAfter(timeout);
        try
        {
            using var r = await Http.GetAsync(new Uri(Url(port), "/api/health"), limit.Token).ConfigureAwait(false);
            if (!r.IsSuccessStatusCode) return new ProbeResult.Foreign();
            using var json = JsonDocument.Parse(await r.Content.ReadAsStringAsync(limit.Token).ConfigureAwait(false));
            return json.RootElement.ValueKind == JsonValueKind.Object
                && json.RootElement.TryGetProperty("environment_id", out var id) && id.GetString() is { } value
                ? new ProbeResult.Healthy(value)
                : new ProbeResult.Foreign();
        }
        catch (OperationCanceledException) when (!stop.IsCancellationRequested) { return new ProbeResult.Unresponsive(); }
        catch (JsonException) { return new ProbeResult.Foreign(); }
        catch (HttpRequestException e) when (e.InnerException is SocketException { SocketErrorCode: SocketError.ConnectionRefused })
        {
            return new ProbeResult.NotListening();
        }
        catch (HttpRequestException) { return new ProbeResult.Foreign(); }
    }

    /// <summary>
    /// What listens on <paramref name="port"/> is the daemon of <paramref name="folder"/>: the
    /// folder's lock is held, and it answers with the identity kept there. An identity alone proves
    /// nothing, a daemon tells it to everyone.
    /// </summary>
    public static async Task<bool> IsDaemonOfAsync(DaemonFolder folder, int port, CancellationToken stop = default) =>
        folder.IsLocked && folder.EnvironmentId is { } own
        && await ProbeAsync(port, TimeSpan.FromSeconds(3), stop).ConfigureAwait(false) is ProbeResult.Healthy h
        && h.EnvironmentId == own;

    /// <summary><paramref name="preferred"/> when nothing holds it, else a port Windows gives.</summary>
    public static int FreePort(int preferred) => TryBind(preferred) ?? TryBind(0) ?? preferred;

    private static int? TryBind(int port)
    {
        var l = new TcpListener(IPAddress.Loopback, port) { ExclusiveAddressUse = true };
        try
        {
            l.Start();
            return ((IPEndPoint)l.LocalEndpoint).Port;
        }
        catch (SocketException) { return null; }
        finally { l.Stop(); }
    }
}
