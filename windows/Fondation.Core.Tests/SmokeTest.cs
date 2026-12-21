using System.Collections.Concurrent;
using System.Diagnostics;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.Core.Tests;

internal sealed class MemStore : SecureStore
{
    private readonly ConcurrentDictionary<string, string> map = new();
    public string? Get(string key) => map.TryGetValue(key, out var v) ? v : null;
    public void Set(string key, string value) => map[key] = value;
    public void Remove(string key) => map.TryRemove(key, out _);
}

internal sealed class Recorder : ClientObserver
{
    public ConcurrentQueue<ClientEvent> Events { get; } = new();
    public void OnEvent(ClientEvent @event) => Events.Enqueue(@event);
}

internal sealed class NullLogger : Logger
{
    public void Log(LogLevel level, string message) { }
}

public class SmokeTest
{
    [Fact]
    public async Task AttachUnreachableThrowsNetwork()
    {
        var observer = new Recorder();
        var dir = Directory.CreateTempSubdirectory("fondation-core-smoke");
        try
        {
            using var client = new FondationClient(dir.FullName, new MemStore(), observer, new NullLogger());
            await Check(client, observer);
        }
        finally
        {
            try { dir.Delete(true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    private static async Task Check(FondationClient client, Recorder observer)
    {
        var failure = await Assert.ThrowsAsync<ClientException.Network>(
            () => client.Attach("http://127.0.0.1:1", null));
        Assert.False(string.IsNullOrEmpty(failure.detail), "empty Network detail");

        // A failed attach leaves the client Offline. The transport stays installed (the client
        // remains attached), so Start() below runs on it and retries the shell load.
        Assert.Equal(ConnectionState.Offline, client.ConnectionState());

        // Start() on the transport kept by the failed attach goes Connecting, then back Offline
        // once the connection fails; delivery is asynchronous, so poll with a deadline.
        var before = observer.Events.Count;
        client.Start();
        var clock = Stopwatch.StartNew();
        bool Seen() => observer.Events.Skip(before).Any(e =>
            e is ClientEvent.ConnectionStateChanged c
            && (c.state == ConnectionState.Offline || c.state == ConnectionState.Connecting));
        while (!Seen() && clock.Elapsed < TimeSpan.FromSeconds(5)) await Task.Delay(25);
        Assert.True(Seen(), "no ConnectionStateChanged(Offline|Connecting)");
        client.Stop();
        Assert.Equal(ConnectionState.Offline, client.ConnectionState());
    }

    // Compile-time check that the FFI of the earlier tasks is in the bindings; never run.
    private static async Task Surface(FondationClient c)
    {
        await c.Pair("fondation://pair");
        await c.OpenThread("t");
        await c.SendMessage("t", "hi", new SendOptions());
        await c.AccountSignOut();
    }
}
