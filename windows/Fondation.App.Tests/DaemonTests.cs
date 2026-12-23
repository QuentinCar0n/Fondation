using Fondation.App.Daemon;
using Xunit;

namespace Fondation.App.Tests;

public sealed class DaemonTests : IDisposable
{
    private readonly TempFolder temp = new();
    private readonly FakeHost host = new();
    private int? port;

    private string Data => temp.File("données");

    public DaemonTests()
    {
        host.Variables["FONDATION_DAEMON_DATA_DIR"] = Data;
        // Any file: the fake host starts nothing.
        host.Variables["FONDATION_DEV_DAEMON"] = temp.File("fondationd.exe");
        File.WriteAllText(temp.File("fondationd.exe"), "");
    }

    public void Dispose() => temp.Dispose();

    private DaemonSupervisor Make() => new(host, () => port, p => port = p, _ => { })
    {
        AnswerLimit = TimeSpan.FromMilliseconds(400),
        StartLimit = TimeSpan.FromSeconds(5),
        PollEvery = TimeSpan.FromMilliseconds(20),
    };

    [Fact]
    public async Task A_running_daemon_is_adopted_with_its_token()
    {
        using var daemon = new FakeDaemon(Data);
        var s = Make();
        var end = await s.EnsureAsync();
        Assert.Equal(daemon.Port, end!.BaseUrl.Port);
        Assert.Equal("token-of-the-folder", end.ApiToken);
        Assert.Equal(DaemonState.Running, s.Status.State);
        Assert.Equal(0, host.Starts);
        Assert.Equal(daemon.Port, port);
        Assert.DoesNotContain("token-of-the-folder", end.ToString());
        Assert.All(daemon.Requests, r => Assert.DoesNotContain("Authorization", r, StringComparison.OrdinalIgnoreCase));
    }

    [Fact]
    public async Task A_program_with_another_identity_never_gets_the_token()
    {
        using var other = new FakeDaemon(Data, answersAs: "env_other");
        var s = Make();
        Assert.Null(await s.EnsureAsync());
        Assert.Equal(DaemonState.Busy, s.Status.State);
        Assert.Equal(0, host.Starts);
    }

    [Fact]
    public async Task The_right_identity_without_the_lock_is_not_trusted()
    {
        using var daemon = new FakeDaemon(temp.File("elsewhere"));
        Directory.CreateDirectory(Data);
        foreach (var f in new[] { "identity.json", "daemon.json" }) File.Copy(temp.File($"elsewhere/{f}"), Path.Combine(Data, f));
        Assert.False(await DaemonProbe.IsDaemonOfAsync(new DaemonFolder(Data), daemon.Port));
        Assert.True(await DaemonProbe.IsDaemonOfAsync(new DaemonFolder(temp.File("elsewhere")), daemon.Port));
    }

    [Fact]
    public async Task A_daemon_that_listens_and_stays_silent_is_not_doubled()
    {
        using var daemon = new FakeDaemon(Data, answers: false);
        var s = Make();
        Assert.Null(await s.EnsureAsync());
        Assert.Equal(DaemonState.Busy, s.Status.State);
        Assert.Equal(0, host.Starts);
    }

    [Fact]
    public async Task A_daemon_that_is_starting_is_waited_for()
    {
        using var daemon = new FakeDaemon(Data, listens: false);
        var ensure = Make().EnsureAsync();
        await Task.Delay(200);
        Assert.False(ensure.IsCompleted);
        daemon.WriteSidecar();
        Assert.NotNull(await ensure);
        Assert.Equal(0, host.Starts);
    }

    [Fact]
    public async Task Without_a_daemon_one_is_started_once_for_all_callers()
    {
        FakeDaemon? daemon = null;
        var process = new FakeProcess();
        host.OnStart = (dir, _) => { daemon = new FakeDaemon(dir); return process; };
        var s = Make();
        var ends = await Task.WhenAll(s.EnsureAsync(), s.EnsureAsync());
        Assert.All(ends, Assert.NotNull);
        Assert.Equal(1, host.Starts);
        s.Shutdown();
        Assert.True(process.Killed);
        daemon!.Dispose();
    }

    [Fact]
    public async Task An_adopted_daemon_stays_when_the_app_quits_and_an_owned_one_that_ends_is_announced()
    {
        FakeDaemon? daemon = null;
        var process = new FakeProcess();
        host.OnStart = (dir, _) => { daemon = new FakeDaemon(dir); return process; };
        var s = Make();
        var ended = 0;
        s.OwnedExited += () => ended++;
        await s.EnsureAsync();
        daemon!.Dispose();
        process.Exit(1);
        Assert.Equal(1, ended);
        s.Shutdown();
        Assert.False(process.Killed);
    }

    [Theory]
    [InlineData(77, "Other accounts of this PC can write to")]
    [InlineData(1, "code 1")]
    public async Task A_start_that_fails_says_why(int code, string reason)
    {
        var process = new FakeProcess();
        process.Exit(code);
        host.OnStart = (_, _) => process;
        var s = Make();
        Assert.Null(await s.EnsureAsync());
        Assert.Equal(DaemonState.Failed, s.Status.State);
        Assert.Contains(reason, s.Status.Detail);
    }

    [Fact]
    public async Task A_child_turned_away_by_another_daemon_leaves_the_place_to_it()
    {
        FakeDaemon? daemon = null;
        host.OnStart = (dir, _) =>
        {
            daemon = new FakeDaemon(dir);
            var p = new FakeProcess();
            p.Exit(75);
            return p;
        };
        Assert.NotNull(await Make().EnsureAsync());
        daemon!.Dispose();
    }

    [Fact]
    public async Task The_logon_task_goes_before_a_daemon_of_the_app()
    {
        host.Variables.Remove("FONDATION_DAEMON_DATA_DIR");
        host.Task = new LogonTask(Data, 7433);
        FakeDaemon? daemon = null;
        host.OnRunTask = () => { daemon = new FakeDaemon(Data); return true; };
        Assert.NotNull(await Make().EnsureAsync());
        Assert.Equal(0, host.Starts);
        daemon!.Dispose();
    }

    [Fact]
    public async Task No_program_to_start_is_said()
    {
        File.Delete(temp.File("fondationd.exe"));
        var s = Make();
        Assert.Null(await s.EnsureAsync());
        Assert.Equal(DaemonState.NotFound, s.Status.State);
    }

    [Fact]
    public async Task An_explicit_daemon_gets_only_the_token_named_for_it()
    {
        host.Variables.Remove("FONDATION_DAEMON_DATA_DIR");
        host.Variables["FONDATION_DAEMON_URL"] = "http://127.0.0.1:9";
        Assert.Null((await Make().EnsureAsync())!.ApiToken);
        File.WriteAllText(temp.File("token"), " abc \n");
        host.Variables["FONDATION_DAEMON_TOKEN_FILE"] = temp.File("token");
        Assert.Equal("abc", (await Make().EnsureAsync())!.ApiToken);
    }

    [Theory]
    [InlineData("""up --data-dir "C:\Zoé d\data" --port 7500""", @"C:\Zoé d\data", 7500)]
    [InlineData("""up --data-dir "C:\d\\" --port=7501 --share""", @"C:\d\", 7501)]
    [InlineData("up", null, null)]
    public void The_arguments_of_the_logon_task_are_read(string line, string? dir, int? port) =>
        Assert.Equal(new LogonTask(dir, port), LogonTask.Parse(line));

    [Fact]
    public async Task The_logon_task_is_made_and_removed_with_the_folder_and_the_port()
    {
        using var temp = new TempFolder();
        var program = temp.File("fondationd.exe");
        File.WriteAllText(program, "");
        var host = new FakeHost { Variables = { ["FONDATION_DEV_DAEMON"] = program } };
        host.OnService = verb => { host.Task = verb == "install" ? new LogonTask(null, null) : null; return 0; };
        var s = new DaemonSupervisor(host, () => 7480, _ => { }, _ => { });
        Assert.True(s.CanKeepReachable && !s.IsKeptReachable);
        Assert.Equal("", await s.KeepReachableAsync(true));
        Assert.True(s.IsKeptReachable);
        Assert.Equal($"install --port 7480 --data-dir {s.DataDirectory}", Assert.Single(host.Services));
        Assert.Equal("", await s.KeepReachableAsync(false));
        host.OnService = _ => 5;
        Assert.Equal("The background daemon did not start. See fondationd.log.", await s.KeepReachableAsync(true));
        host.Variables["FONDATION_DAEMON_DATA_DIR"] = temp.Path;
        Assert.Equal("Available in the installed Fondation app only.", await s.KeepReachableAsync(true));
    }

    [Fact]
    public void A_release_forgets_the_hooks_of_the_tests()
    {
        string[] names = ["PATH", "FONDATION_DAEMON_URL", "FONDATION_APP_DIR", "FONDATION_X"];
        Assert.Equal(["FONDATION_APP_DIR", "FONDATION_X"], Fondation.App.Settings.EnvironmentGuard.ToForget(names, false));
        Assert.Empty(Fondation.App.Settings.EnvironmentGuard.ToForget(names, true));
    }
}
