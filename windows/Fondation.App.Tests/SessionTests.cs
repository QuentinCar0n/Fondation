using Fondation.App.Core;
using Fondation.App.Daemon;
using Fondation.App.Shell;
using Xunit;

namespace Fondation.App.Tests;

public sealed class SessionTests : IDisposable
{
    private readonly TempFolder temp = new();
    private readonly FakeHost host = new();
    private readonly FakeCore core = new();

    public SessionTests()
    {
        host.Variables["FONDATION_DAEMON_DATA_DIR"] = temp.File("data");
        host.Variables["FONDATION_DEV_DAEMON"] = temp.File("fondationd.exe");
        File.WriteAllText(temp.File("fondationd.exe"), "");
    }

    public void Dispose() => temp.Dispose();

    private AppSession Make() => new(core, new DaemonSupervisor(host, () => null, _ => { }, _ => { })
    {
        PollEvery = TimeSpan.FromMilliseconds(20),
        StartLimit = TimeSpan.FromSeconds(5),
    }, _ => { })
    {
        LostAfter = TimeSpan.FromMilliseconds(300),
        RetryUnit = TimeSpan.FromMilliseconds(10),
    };

    private static async Task Until(Func<bool> done)
    {
        for (var i = 0; i < 500; i++) { if (done()) return; await Task.Delay(20); }
        Assert.Fail("waited 10 s");
    }

    [Fact]
    public async Task A_daemon_that_dies_is_started_again_and_the_core_follows_it()
    {
        FakeDaemon? daemon = null;
        FakeProcess? process = null;
        host.OnStart = (dir, _) => { daemon = new FakeDaemon(dir); return process = new FakeProcess(); };
        using var session = Make();
        session.Start();
        await Until(() => core.Connects.Count == 1);
        Assert.Equal(LinkPhase.Connected, session.Link.Phase);
        Assert.Equal("token-of-the-folder", core.Connects[0].Token);
        var first = daemon!.Port;
        daemon.Dispose();
        core.Go(CoreConnection.Offline);
        Assert.Equal(LinkPhase.Reconnecting, session.Link.Phase);
        process!.Exit(1);
        await Until(() => core.Connects.Count == 2);
        Assert.Equal(2, host.Starts);
        Assert.NotEqual(first, core.Connects[1].Url.Port);
        daemon.Dispose();
    }

    [Fact]
    public async Task An_adopted_daemon_that_goes_silent_is_looked_for_again()
    {
        using var daemon = new FakeDaemon(temp.File("data"));
        using var session = Make();
        session.Start();
        await Until(() => core.Connects.Count == 1);
        core.Go(CoreConnection.Offline);
        await Until(() => core.Connects.Count == 2);
        Assert.Equal(0, host.Starts);
    }

    [Fact]
    public async Task A_daemon_that_keeps_failing_waits_for_the_user()
    {
        host.OnStart = (_, _) => { var p = new FakeProcess(); p.Exit(3); return p; };
        using var session = Make();
        session.Start();
        await Until(() => host.Starts == 9);
        Assert.Equal(LinkPhase.Unavailable, session.Link.Phase);
        await Task.Delay(500);
        Assert.Equal(9, host.Starts);
        session.Retry();
        await Until(() => host.Starts > 9);
    }

    [Fact]
    public async Task Versions_that_do_not_match_are_not_tried_again()
    {
        using var daemon = new FakeDaemon(temp.File("data"));
        using var session = Make();
        session.Start();
        await Until(() => core.Connects.Count == 1);
        core.Go(CoreConnection.Incompatible);
        await Task.Delay(700);
        Assert.Single(core.Connects);
        Assert.Equal(LinkPhase.Unavailable, session.Link.Phase);
    }
}
