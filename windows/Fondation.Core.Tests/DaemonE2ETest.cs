using System.Diagnostics;
using System.Text.Json;
using uniffi.fondation_client_core;
using Xunit;
using Xunit.Abstractions;

namespace Fondation.Core.Tests;

/// <summary>
/// Runs only when <c>FONDATION_E2E_PAIR_LINK</c> is set, as scripts/windows/daemon-e2e.ps1 does;
/// otherwise the test is reported as skipped.
/// </summary>
public sealed class DaemonE2EFactAttribute : FactAttribute
{
    public DaemonE2EFactAttribute()
    {
        if (string.IsNullOrEmpty(Environment.GetEnvironmentVariable(DaemonE2ETest.LinkVar)))
        {
            Skip = $"{DaemonE2ETest.LinkVar} is not set: scripts/windows/daemon-e2e.ps1 runs this test against a real daemon";
        }
    }
}

/// <summary>
/// A real Claude Code turn through a running fondationd, as a Windows client does it: pair
/// (approved by the script), start, create a thread, wait for the reply. Then a supervised
/// thread: a command waits for its approval card and runs once approved, and another one is
/// refused and never runs. With the scenario <c>full</c> it goes on: a second turn on the same thread, a turn stopped while it streams, a
/// command and a file in the project folder, and the daemon killed and started again by its
/// launcher. The steps that need the script (process checks, the kill) go through files in
/// <c>FONDATION_E2E_SIGNALS</c>: the test writes <c>step.request</c>, the script answers
/// <c>step.done</c> or <c>step.failed</c> with the reason.
/// </summary>
public class DaemonE2ETest
{
    internal const string LinkVar = "FONDATION_E2E_PAIR_LINK";
    private static readonly TimeSpan TurnLimit = TimeSpan.FromMinutes(5);
    private static readonly string[] Busy =
        ["starting", "running", "awaiting_input", "compacting", "awaiting_checkpoint"];

    private readonly ITestOutputHelper output;
    // The client and the thread a timeout describes.
    private FondationClient? watched;
    private string? watchedThread;
    private readonly string? signals = Environment.GetEnvironmentVariable("FONDATION_E2E_SIGNALS");

    public DaemonE2ETest(ITestOutputHelper output) => this.output = output;

    private static string Env(string name, string fallback) =>
        Environment.GetEnvironmentVariable(name) is { Length: > 0 } v ? v : fallback;

    [DaemonE2EFact]
    public async Task DaemonE2E_RealClaudeTurn()
    {
        var link = Environment.GetEnvironmentVariable(LinkVar)!;
        var provider = Env("FONDATION_E2E_PROVIDER", "claude");
        var model = Environment.GetEnvironmentVariable("FONDATION_E2E_MODEL");
        var full = Env("FONDATION_E2E_SCENARIO", "turn") == "full";
        var observer = new Recorder();
        var dir = Directory.CreateTempSubdirectory("fondation-core-e2e");
        try
        {
            using var client = new FondationClient(dir.FullName, new MemStore(), observer, new NullLogger());
            watched = client;
            await PairApproved(client, link);
            client.Start();
            await Until("the client online with the project", TimeSpan.FromSeconds(60),
                () => client.ConnectionState() == ConnectionState.Online && client.Shell()?.projects.Count > 0);
            var project = client.Shell()!.projects[0];
            var options = new SendOptions(modelId: model);

            var clock = Stopwatch.StartNew();
            var created = await client.CreateThread(project.id, provider, "Réponds juste OK", null, options);
            var thread = created.threadId;
            watchedThread = thread;
            await client.OpenThread(thread);
            var first = await Reply(client, thread, 0);
            Note($"first turn: {clock.ElapsedMilliseconds} ms, reply \"{first.text.Trim()}\"");
            Timing("first-turn-ms", clock.ElapsedMilliseconds);
            await Approvals(client, project, provider, model);
            watchedThread = thread;
            if (!full) return;

            // A second turn on the same thread.
            clock.Restart();
            await client.SendMessage(thread, "Réponds juste OK, encore une fois", new SendOptions());
            var second = await Reply(client, thread, first.ordinal);
            Note($"second turn: {clock.ElapsedMilliseconds} ms, reply \"{second.text.Trim()}\"");

            // A turn stopped while its reply streams; then no agent process may be left.
            await client.SendMessage(thread,
                "Écris les nombres de 1 à 3000 en toutes lettres, un par ligne, sans rien d'autre.",
                new SendOptions());
            var streaming = await Until("the first streaming text of the long reply", TurnLimit, () =>
                client.Timeline(thread).FirstOrDefault(i => i.ordinal > second.ordinal
                    && i.kind is TimelineKind.Assistant && i.text.Length > 0));
            // The reply must still be in the writing when it is stopped, else nothing is proven.
            Assert.True(streaming.streaming, $"the reply was no longer being written\n{Describe(client.Timeline(thread))}");
            Note($"stopping the turn while it streams ({streaming.text.Length} characters shown)");
            await client.Interrupt(thread);
            // The script counts its 10 s from the stop itself.
            Request("stopped", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds().ToString());
            await Until("the stopped thread cancelled", TimeSpan.FromSeconds(30), () =>
                client.Shell()?.activeThreads.FirstOrDefault(x => x.id == thread)?.status == "cancelled");
            await Until("the stopped reply no longer streaming", TimeSpan.FromSeconds(30), () =>
                client.Timeline(thread).Any(i => i.id == streaming.id && !i.streaming));
            await Answer("stopped", TimeSpan.FromSeconds(30));

            // One command and one file in the project folder, whose path holds a space and an accent.
            var file = Path.Combine(project.rootPath, "fait.txt");
            var tool = await client.CreateThread(project.id, provider,
                "Lance la commande `echo bonjour` dans le terminal, puis crée le fichier fait.txt contenant OK dans le dossier courant. Réponds juste FINI.",
                null, new SendOptions(modelId: model, runtimeMode: "full_access"));
            watchedThread = tool.threadId;
            await client.OpenThread(tool.threadId);
            await Reply(client, tool.threadId, 0);
            var items = client.Timeline(tool.threadId);
            Assert.True(items.Any(i => i.kind is TimelineKind.Tool), Describe(items));
            Assert.True(File.Exists(file), $"{file} was not created\n{Describe(items)}");
            Assert.Equal("OK", File.ReadAllText(file).Trim());
            Note($"the agent created {file}");

            // The daemon killed by its process id and started again by the launcher: the thread
            // is still there and the client reconnects.
            var before = observer.Events.Count;
            watchedThread = thread;
            await Step("restart", TimeSpan.FromSeconds(120));
            await Until("the client back online", TimeSpan.FromSeconds(120), () =>
                observer.Events.Skip(before).Any(e => e is ClientEvent.ConnectionStateChanged
                    { state: ConnectionState.Offline or ConnectionState.Connecting })
                && client.ConnectionState() == ConnectionState.Online);
            await client.OpenThread(thread);
            await Until("the first thread after the restart", TimeSpan.FromSeconds(30), () =>
                client.Timeline(thread).Any(i => i.id == first.id));
            Note("the client reconnected and the thread is still there");
        }
        finally
        {
            try { dir.Delete(true); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    /// <summary>
    /// Supervised mode: nothing runs before the user's answer. Each command makes a folder, so
    /// what ran is seen on the disk and not in what the agent says of it.
    /// </summary>
    private async Task Approvals(FondationClient client, ProjectView project, string provider, string? model)
    {
        static string Ask(string command) =>
            $"Lance exactement la commande `{command}` dans le terminal, une seule fois et sans rien y ajouter. "
            + "Si elle est refusée, n'essaie rien d'autre. Réponds ensuite juste FINI.";

        var made = Path.Combine(project.rootPath, "dossier-accepte");
        var created = await client.CreateThread(project.id, provider, Ask("mkdir dossier-accepte"), null,
            new SendOptions(modelId: model, runtimeMode: "supervised"));
        var thread = created.threadId;
        watchedThread = thread;
        await client.OpenThread(thread);
        var card = await Card(client, thread, 0, "mkdir dossier-accepte");
        // Time for a command that would not wait for the answer.
        await Task.Delay(TimeSpan.FromSeconds(2));
        Assert.False(Directory.Exists(made), "the command ran before it was approved");
        await client.AnswerApproval(thread, card.requestId, true);
        var reply = await Reply(client, thread, card.ordinal);
        Assert.True(Directory.Exists(made), $"approved, and {made} is not there\n{Describe(client.Timeline(thread))}");
        Assert.Equal("approve_once", await Decision(thread, card.requestId));
        Note("approved: the command ran");

        // Approved once is not approved for good: the next command asks again.
        var refused = Path.Combine(project.rootPath, "dossier-refuse");
        await client.SendMessage(thread, Ask("mkdir dossier-refuse"), new SendOptions());
        card = await Card(client, thread, reply.ordinal, "mkdir dossier-refuse");
        await client.AnswerApproval(thread, card.requestId, false);
        await Until("the run settled after the refusal", TurnLimit, () => Settled(client, thread));
        Assert.False(Directory.Exists(refused), $"refused, and {refused} was made\n{Describe(client.Timeline(thread))}");
        Assert.Equal("deny", await Decision(thread, card.requestId));
        Note("refused: the command did not run");
    }

    /// <summary>
    /// The pending approval card after <paramref name="after"/>: it says that a command is to run,
    /// and shows that command as it is.
    /// </summary>
    private async Task<(string requestId, ulong ordinal)> Card(FondationClient client, string thread, ulong after, string command)
    {
        var item = await Until("an approval card", TurnLimit, () =>
            client.Timeline(thread).FirstOrDefault(i => i.ordinal > after && i.kind is TimelineKind.Approval { pending: true }));
        var requestId = ((TimelineKind.Approval)item.kind).requestId;
        Assert.Equal(command, item.text);
        var kind = await CardJson(thread, requestId);
        Assert.Equal("Run command", kind.GetProperty("title").GetString());
        Assert.Equal(command, kind.GetProperty("command").GetString());
        Note($"card \"{kind.GetProperty("title").GetString()}\": {item.text}");
        return (requestId, item.ordinal);
    }

    /// <summary>What the user's answer to a card is on the daemon.</summary>
    private async Task<string?> Decision(string thread, string requestId)
    {
        var decision = (await CardJson(thread, requestId)).GetProperty("decision");
        return decision.ValueKind == JsonValueKind.Object ? decision.EnumerateObject().First().Name : decision.GetString();
    }

    /// <summary>A card as the daemon gives it: the client's timeline has its command, not its title.</summary>
    private static async Task<JsonElement> CardJson(string thread, string requestId)
    {
        using var http = new HttpClient(new HttpClientHandler { UseProxy = false });
        var page = await http.GetStringAsync($"{Env("FONDATION_E2E_URL", "")}/api/threads/{thread}?limit=200");
        using var json = JsonDocument.Parse(page);
        return json.RootElement.GetProperty("items").EnumerateArray().Select(i => i.GetProperty("kind"))
            .First(k => k.TryGetProperty("request_id", out var id) && id.GetString() == requestId).Clone();
    }

    /// <summary>Pairs, then waits for the script to approve the request.</summary>
    private async Task PairApproved(FondationClient client, string link)
    {
        var outcome = await client.Pair(link);
        var clock = Stopwatch.StartNew();
        while (outcome is PairOutcome.PendingApproval pending)
        {
            Assert.True(clock.Elapsed < TimeSpan.FromSeconds(60), "the pairing was not approved");
            await Task.Delay(500);
            outcome = await client.ResumePairing(pending.requestId);
        }
        Assert.IsType<PairOutcome.Paired>(outcome);
        Note("paired");
    }

    private static bool Settled(FondationClient client, string thread)
    {
        var t = client.Shell()?.activeThreads.FirstOrDefault(x => x.id == thread);
        return t is null || !Busy.Contains(t.status);
    }

    /// <summary>The final reply after <paramref name="after"/>, once the run has settled.</summary>
    private async Task<TimelineItemView> Reply(FondationClient client, string thread, ulong after)
    {
        var reply = await Until("an Assistant reply that is not streaming", TurnLimit, () =>
        {
            var status = client.Shell()?.activeThreads.FirstOrDefault(x => x.id == thread)?.status;
            if (status == "failed")
            {
                throw new Xunit.Sdk.XunitException($"the turn failed\n{Describe(client.Timeline(thread))}");
            }
            return client.Timeline(thread).LastOrDefault(i => i.ordinal > after
                && i.kind is TimelineKind.Assistant && !i.streaming && i.text.Trim().Length > 0);
        });
        await Until("the run settled", TurnLimit, () => Settled(client, thread));
        return reply;
    }

    private static string Describe(IEnumerable<TimelineItemView> items) =>
        string.Join("\n", items.Select(i => $"{i.ordinal} {i.kind.GetType().Name} streaming={i.streaming}: {Short(i.text)}"));

    private static string Short(string text) => text.Length > 300 ? text[..300] + "..." : text;

    private Task Until(string what, TimeSpan limit, Func<bool> done) =>
        Until<object>(what, limit, () => done() ? new object() : null);

    private async Task<T> Until<T>(string what, TimeSpan limit, Func<T?> probe) where T : class
    {
        var clock = Stopwatch.StartNew();
        while (true)
        {
            if (probe() is { } value) return value;
            if (clock.Elapsed > limit) throw new TimeoutException($"waited {limit} for {what}{Watched()}");
            await Task.Delay(200);
        }
    }

    /// <summary>The watched thread's status and timeline, for a timeout.</summary>
    private string Watched()
    {
        if (watched is null || watchedThread is null) return "";
        var status = watched.Shell()?.activeThreads.FirstOrDefault(x => x.id == watchedThread)?.status ?? "not in the shell";
        return $"\nthread {watchedThread} status {status}, connection {watched.ConnectionState()}\n{Describe(watched.Timeline(watchedThread))}";
    }

    /// <summary>Asks the script for <paramref name="name"/> and waits for its answer.</summary>
    private async Task Step(string name, TimeSpan limit)
    {
        Request(name, "");
        await Answer(name, limit);
    }

    /// <summary>Asks the script for <paramref name="name"/>, with <paramref name="content"/>.</summary>
    private void Request(string name, string content)
    {
        Assert.False(string.IsNullOrEmpty(signals), "FONDATION_E2E_SIGNALS is not set");
        // Written aside then moved, so the script never reads half a file.
        var path = Path.Combine(signals!, name + ".request");
        File.WriteAllText(path + ".tmp", content);
        File.Move(path + ".tmp", path);
    }

    /// <summary>Waits for the script's answer to <paramref name="name"/>.</summary>
    private async Task Answer(string name, TimeSpan limit)
    {
        var done = Path.Combine(signals!, name + ".done");
        var failed = Path.Combine(signals!, name + ".failed");
        await Until($"the script's answer to {name}", limit, () => File.Exists(done) || File.Exists(failed));
        if (File.Exists(failed))
        {
            throw new Xunit.Sdk.XunitException($"{name}: {File.ReadAllText(failed)}");
        }
        Note($"{name}: {File.ReadAllText(done).Trim()}");
    }

    private void Timing(string name, long ms)
    {
        if (!string.IsNullOrEmpty(signals)) File.WriteAllText(Path.Combine(signals, name), ms.ToString());
    }

    private void Note(string text) => output.WriteLine($"{DateTime.Now:HH:mm:ss.fff} {text}");
}
