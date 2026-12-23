using System.Collections.Concurrent;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.Core.Tests;

/// <summary>The generic calls, byte transfers, sockets and thread calls across the FFI, against a small server.</summary>
public class GenericCallsTest
{
    private static readonly List<QueryItem> NoQuery = [];

    private sealed class Progress : TransferObserver
    {
        public ConcurrentQueue<(TransferPhase, ulong)> Steps { get; } = new();
        public void OnProgress(TransferPhase phase, ulong done, ulong? total) => Steps.Enqueue((phase, done));
    }

    private sealed class SocketLog : SocketObserver
    {
        public ConcurrentQueue<SocketMessage> Messages { get; } = new();
        public TaskCompletionSource<ushort?> Closed { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public void OnMessage(SocketMessage message) => Messages.Enqueue(message);
        public void OnClosed(ushort? code, string reason) => Closed.TrySetResult(code);
    }

    [Fact]
    public async Task GenericCallsBytesAndSocketsCrossTheFfi()
    {
        var dir = Directory.CreateTempSubdirectory("fondation-core-generic");
        try
        {
            using var daemon = new FakeDaemon();
            using var client = new FondationClient(dir.FullName, new MemStore(), new Recorder(), new NullLogger());
            await client.Attach(daemon.Url, "0123456789abcdef");
            Assert.Equal("Fake", client.Shell()!.environment!.name);
            await JsonCalls(client);
            await ByteCalls(client, dir.FullName);
            await Socket(client);
            await Threads(client, dir.FullName);
        }
        finally
        {
            try { dir.Delete(true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    private static async Task JsonCalls(FondationClient client)
    {
        var echo = await client.Request(RequestMethod.Post, "/api/echo", [new QueryItem("q", "a b&c")],
            """{"x":"é"}""", new RequestOptions());
        Assert.Equal((ushort)200, echo.status);
        Assert.Equal("""{"x":"é"}""", echo.bodyJson);
        Assert.Null(echo.bodyText);
        var refusal = await Assert.ThrowsAsync<ClientException.Server>(
            () => client.Request(RequestMethod.Get, "/api/refuse", NoQuery, null, new RequestOptions()));
        Assert.Equal("busy", refusal.detail);
        var any = await client.Request(RequestMethod.Get, "/api/refuse", NoQuery, null, new RequestOptions(anyStatus: true));
        Assert.Equal("busy", any.bodyText);
        await Assert.ThrowsAsync<ClientException.Server>(
            () => client.Request(RequestMethod.Get, "/api/../x", NoQuery, null, new RequestOptions()));
    }

    private static async Task ByteCalls(FondationClient client, string dir)
    {
        var bytes = Enumerable.Range(0, 200_000).Select(i => (byte)(i % 251)).ToArray();
        var source = Path.Combine(dir, "up.bin");
        File.WriteAllBytes(source, bytes);
        var progress = new Progress();
        var up = await client.RequestBytes(RequestMethod.Post, "/api/echo", NoQuery,
            new RequestBody.File("application/octet-stream", source), new BytesOptions(), new Transfer(progress));
        Assert.Equal(bytes, up.data);
        Assert.Contains((TransferPhase.Sending, 200_000ul), progress.Steps);
        var file = await client.RequestBytes(RequestMethod.Get, "/api/big", NoQuery, null,
            new BytesOptions(folder: Path.Combine(dir, "down")), null);
        Assert.Null(file.data);
        Assert.Equal(FakeDaemon.Big, new FileInfo(file.filePath!).Length);
        var cancelled = new Transfer(null);
        cancelled.Cancel();
        await Assert.ThrowsAsync<ClientException.Cancelled>(
            () => client.RequestBytes(RequestMethod.Get, "/api/big", NoQuery, null, new BytesOptions(), cancelled));
    }

    private static async Task Socket(FondationClient client)
    {
        var log = new SocketLog();
        using var socket = await client.OpenSocket("/api/ws", NoQuery, new SocketOptions(slowRule: SlowRule.Wait), log);
        socket.SendText("ping");
        // The server repeats the message, then closes with its own code.
        Assert.Equal((ushort)4001, await log.Closed.Task.WaitAsync(TimeSpan.FromSeconds(10)));
        Assert.Equal(SocketState.Closed, socket.State());
        Assert.Equal(new SocketMessage.Text("ping"), Assert.Single(log.Messages));
    }

    private static async Task Threads(FondationClient client, string dir)
    {
        client.SubscribeEvents(["bot.*"]);
        client.MarkThreadUnread("t");
        Assert.True(client.IsThreadUnread("t", 1));
        Assert.Empty(client.OpenThreads());
        Assert.Null(client.ThreadPage("t"));
        await Assert.ThrowsAsync<ClientException.ThreadClosed>(() => client.LoadEarlier("t"));
        // An empty folder names no daemon on this port.
        await Assert.ThrowsAsync<ClientException.InvalidState>(() => client.AttachLocal(7480, dir));
    }
}
