using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Platform;
using Fondation.App.Settings;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>Projects, machines, storage, hosts: what the system pages of the settings do.</summary>
public sealed class SystemSettingsTests
{
    private static ProjectInfo Project(string root) => new("p1", "web-shop", root);

    [Fact]
    public async Task A_project_is_changed_one_field_at_a_time_and_a_refusal_is_told()
    {
        using var t = new TestApp(online: true);
        var model = new ProjectSettings(t.Model, Project(@"C:\web"));
        Assert.True(await model.RenameAsync(" Shop "));
        var sent = Assert.Single(t.Core.Requests, r => r.Contains("update_project"));
        Assert.Contains("\"name\":\"Shop\"", sent);
        Assert.Contains("\"default_branch\":null", sent);
        Assert.False(await model.RenameAsync("  "));
        Assert.Equal("Project title cannot be empty", t.Model.Toasts.Toasts[^1].Title);
        t.Core.Routes["POST /api/dispatch"] = _ => new(403, "");
        Assert.False(await model.RemoveAsync());
        Assert.Equal(("Failed to remove project", "This connection cannot change projects."), (t.Model.Toasts.Toasts[^1].Title, t.Model.Toasts.Toasts[^1].Description));
    }

    [Fact]
    public async Task Actions_come_from_the_file_of_the_project_and_stay_when_they_cannot_be_saved()
    {
        using var t = new TestApp(online: true);
        using var folder = new TempFolder();
        File.WriteAllText(folder.File("fondation.json"), """{"actions":[{"name":"Lint","run":"npm run lint","shortcut":"ctrl+l"}],"scripts":[{"command":"npm test","runOnSettle":true,"previewUrl":"http://localhost:1"},{"name":"empty"}]}""");
        var model = new ProjectSettings(t.Model, Project(folder.Path));
        var all = model.Importable();
        Assert.Equal(["Lint", "npm test"], all.Select(a => a.Name));
        Assert.Equal((true, "http://localhost:1"), (all[1].RunOnSettle, all[1].PreviewUrl));
        t.Core.Routes["PUT /api/kv/project-actions.p1"] = _ => new(403, "");
        await model.SaveActionsAsync([all[0]]);
        Assert.True(model.ReadOnly);
        Assert.Equal("npm test", Assert.Single(model.Importable()).Command);
        // An object gives one action for each key, in order.
        File.WriteAllText(folder.File("fondation.json"), """{"scripts":{"b":"two","a":"one","c":3}}""");
        Assert.Equal(["a", "b"], ProjectSettings.Declared(folder.Path).Select(a => a.Name));
    }

    [Fact]
    public void Folders_of_a_project_are_full_paths_once_each()
    {
        using var t = new TestApp();
        using var folder = new TempFolder();
        Directory.CreateDirectory(folder.File("other"));
        Directory.CreateDirectory(folder.File("Oslo"));
        File.WriteAllText(folder.File("a.code-workspace"), """{"folders":[{"path":"other"},{"path":"."},{"path":"gone"},],}""");
        var model = new ProjectSettings(t.Model, Project(folder.Path));
        Assert.Equal([folder.File("other")], model.Suggested());
        Assert.False(model.AddFolder("other"));
        Assert.False(model.AddFolder(folder.Path + "\\"));
        Assert.True(model.AddFolder(folder.File("other") + "\\"));
        Assert.False(model.AddFolder(folder.File("OTHER")));
        Assert.Empty(model.Suggested());
        Assert.Equal([folder.File("Oslo"), folder.File("other")], ProjectSettings.Browse(folder.Path + "/o"));
        model.RemoveFolder(folder.File("other"));
        Assert.Empty(model.Folders);
    }

    [Fact]
    public void Pictures_of_a_project_without_what_is_built()
    {
        using var folder = new TempFolder();
        foreach (var f in new[] { "logo.png", @"src\assets\icon.svg", @"node_modules\x.png", @".git\y.png", @"a\b\c\d\deep.png", "notes.txt" })
        {
            Directory.CreateDirectory(Path.GetDirectoryName(folder.File(f))!);
            File.WriteAllText(folder.File(f), "");
        }
        Assert.Equal(["logo.png", @"src\assets\icon.svg"], ProjectSettings.Images(folder.Path));
    }

    [Fact]
    public async Task A_machine_is_linked_by_its_link_once_the_other_side_approves()
    {
        using var t = new TestApp(online: true);
        var model = new LinkedMachines(t.Model) { Pause = TimeSpan.FromMilliseconds(5), Limit = TimeSpan.FromSeconds(5) };
        Assert.Equal("Enter a backend host and pairing code.", await model.AddAsync("https://x"));
        Assert.Equal("Failed to add backend.", await model.AddAsync("fondation://pair?env=e1"));
        var asked = 0;
        t.Core.Routes["POST /api/peers"] = _ => ++asked < 3 ? new(202, """{"request_id":"r1"}""") : new(200, "{}");
        Assert.Null(await model.AddAsync("fondation://pair?env=e1&endpoint=http%3A%2F%2Fstudio.local%3A7433&pk=abc#secret"));
        var last = t.Core.Requests.Last(r => r.StartsWith("POST /api/peers"));
        Assert.Contains("\"name\":\"studio.local\"", last);
        Assert.Contains("\"pairing_secret\":\"secret\"", last);
        Assert.Contains("\"request_id\":\"r1\"", last);
        t.Core.Routes["POST /api/peers"] = _ => new(200, """{"credential":"refused","detail":"Too late"}""");
        Assert.Equal("Too late", await model.AddAsync("fondation://pair?env=e1&endpoint=http://a"));
        var quick = new LinkedMachines(t.Model) { Pause = TimeSpan.FromMilliseconds(5), Limit = TimeSpan.FromMilliseconds(20) };
        t.Core.Routes["POST /api/peers"] = _ => new(202, """{"request_id":"r1"}""");
        Assert.Equal("The other machine did not approve this link in time.", await quick.AddAsync("fondation://pair?env=e1&endpoint=http://a"));
    }

    [Fact]
    public void Names_weights_and_rights_of_the_machines_are_of_this_device()
    {
        using var t = new TestApp();
        var look = new MachineLook(t.Prefs, "env_9");
        look.Rename("Studio", "mac-1");
        Assert.Equal("Studio", look.Name("mac-1"));
        look.Rename("mac-1", "mac-1");
        Assert.Equal("mac-1", look.Name("mac-1"));
        Assert.True(look.Enabled);
        Assert.Equal("laptop", look.Icon);
        Assert.Equal(50, MachineRules.Weight(t.Prefs, "a"));
        t.Prefs.Set(MachineRules.Weights, """{"a":10,"b":70,"c":0}""");
        Assert.Equal([25, 100, 0], new[] { "a", "b", "c" }.Select(i => MachineRules.Weight(t.Prefs, i)));
        MachineRules.SetRight(t.Prefs, "a", "read-write");
        Assert.Equal(("read-write", "off"), (MachineRules.Right(t.Prefs, "a"), MachineRules.Right(t.Prefs, "b")));
        MachineRules.SetRight(t.Prefs, "a", "off");
        Assert.Equal("{}", t.Prefs.Text(MachineRules.Routing));
        Assert.Contains("\"url\": \"http://x/mcp\"", McpSnippet.Of("http://x/mcp"));
    }

    [Fact]
    public void Hosts_of_ssh_without_the_patterns()
    {
        using var home = new TempFolder();
        Assert.Empty(LinkedMachines.SshHosts(home.Path));
        Directory.CreateDirectory(home.File(".ssh"));
        File.WriteAllText(home.File(@".ssh\config"), "Host studio mini\n  User me\nhost *.lan !x\nHost studio\n");
        Assert.Equal(["studio", "mini"], LinkedMachines.SshHosts(home.Path));
    }

    [Theory]
    [InlineData("app.log.1", true)]
    [InlineData("fondationd.log.3", true)]
    [InlineData("fondationd.log.gz", true)]
    [InlineData("server.trace.1.ndjson", true)]
    [InlineData("server.trace.ndjson.1", true)]
    [InlineData("app.log", false)]
    [InlineData("server.trace.ndjson", false)]
    [InlineData("state.sqlite", false)]
    [InlineData("backup.1", false)]
    public void Old_logs(string name, bool old) => Assert.Equal(old, StorageCleanup.IsOldLog(name));

    [Fact]
    public async Task The_clean_up_takes_only_what_is_old_and_of_a_rule_that_is_on()
    {
        using var t = new TestApp(online: true);
        using var folder = new TempFolder();
        Directory.CreateDirectory(folder.File(@"shots\one"));
        File.WriteAllText(folder.File(@"shots\one\a.png"), "12345");
        File.WriteAllText(folder.File(@"shots\new.png"), "1");
        foreach (var f in new[] { "app.log", "app.log.1", "app.log.2" }) File.WriteAllText(folder.File(f), "1234567890");
        var old = DateTime.UtcNow.AddDays(-40);
        Directory.SetLastWriteTimeUtc(folder.File(@"shots\one"), old);
        File.SetLastWriteTimeUtc(folder.File("app.log"), old);
        File.SetLastWriteTimeUtc(folder.File("app.log.1"), old);
        var model = new StorageCleanup(t.Model) { BrowserFolder = folder.File("shots"), LogFolders = [folder.Path] };
        t.Prefs.Set(StorageCleanup.LogsKey, 30);
        await model.RunAsync();
        Assert.False(File.Exists(folder.File("app.log.1")));
        Assert.True(File.Exists(folder.File("app.log")) && File.Exists(folder.File("app.log.2")) && Directory.Exists(folder.File(@"shots\one")));
        Assert.Equal("1 removed, 1 kept", t.Prefs.Text(StorageCleanup.LastKey));
        Assert.Contains(t.Core.Requests, r => r.StartsWith("POST /api/diagnostics/reclaim"));
        t.Prefs.Set(StorageCleanup.BrowserKey, 30);
        await model.RunAsync();
        Assert.False(Directory.Exists(folder.File(@"shots\one")));
        Assert.Equal((1, 1, 5L), (model.Last!.Browser.Removed, model.Last.Browser.Kept, model.Last.Browser.Bytes));
        Assert.Equal("Last run 1 minute ago. 5 bytes recovered.", model.LastText(model.Last.FinishedAtMs + 60_000));
    }

    [Fact]
    public void Background_work_follows_the_profile_and_the_state_of_the_PC()
    {
        using var t = new TestApp();
        BackgroundActivity.Host front = new(true, false, false, false), battery = front with { OnBattery = true }, locked = front with { Locked = true };
        bool[] Now() => [.. new[] { front, battery, locked }.Select(h => BackgroundActivity.Allows(t.Prefs, h))];
        Assert.Equal([true, true, false], Now());
        t.Prefs.Set(BackgroundActivity.ProfileKey, "saver");
        Assert.Equal([true, false, false], Now());
        t.Prefs.Set(BackgroundActivity.ProfileKey, "advanced");
        Assert.Equal([true, true, false], Now());
        t.Prefs.Set(BackgroundActivity.PolicyKey, "performance");
        Assert.Equal([true, true, true], Now());
        t.Prefs.Set(BackgroundActivity.ActiveKey, 1);
        Assert.Equal(TimeSpan.FromSeconds(5), BackgroundActivity.Interval(t.Prefs, true));
        Assert.True(BackgroundActivity.IsChanged(t.Prefs));
        BackgroundActivity.Reset(t.Prefs);
        Assert.False(BackgroundActivity.IsChanged(t.Prefs));
    }

    [Fact]
    public void Accounts_are_read_from_what_the_program_says()
    {
        const string Said = "gh version 2.60.0\nLogged in to github.com account octo (keyring)\nLogged in to github.com account second (keyring)\nLogged in to git.corp.example account me (oauth)";
        Assert.Equal(["github.com", "git.corp.example"], SourceHosts.SignedHosts(Said));
        Assert.Equal(["octo", "second", "me"], SourceHosts.Logins(Said));
        Assert.Equal(["github", "origin", "gitlab", "gitcafe", "forgejo", "bitbucket", "azure", "linear", "jira"], SourceHosts.All.Select(h => h.Id));
    }

    [Fact]
    public async Task Review_guides_are_sent_once_with_the_models_that_are_on()
    {
        using var t = new TestApp(online: true);
        t.Core.Routes["PUT /api/review-guides/settings"] = _ => new(500, "");
        t.Prefs.Set(ReviewGuides.Model, "claude/opus");
        t.Prefs.Set(ReviewGuides.WriterOn, true);
        t.Prefs.Set(ReviewGuides.Writer, "codex/fast");
        var push = new ReviewGuides(t.Model) { Wait = TimeSpan.FromMilliseconds(20) };
        await Task.WhenAll(push.PushAsync(), push.PushAsync());
        var sent = Assert.Single(t.Core.Requests, r => r.StartsWith("PUT /api/review-guides"));
        Assert.Contains("\"model\":null,\"writerModel\":\"codex/fast\"", sent);
        Assert.Equal("Source control writer model not saved", t.Model.Toasts.Toasts[^1].Title);
    }

    [Fact]
    public async Task Archived_threads_come_back_or_say_why_not()
    {
        using var t = new TestApp(online: true);
        t.Core.Routes["GET /api/threads/archived"] = _ => new(200, """{"thread_ids":[],"threads":[]}""");
        var model = new ArchivedThreads(t.Model);
        await model.LoadAsync();
        Assert.Empty(model.Threads!);
        t.Core.Routes["POST /api/threads/archive"] = _ => new(200, """{"done":["a"],"failures":[{"thread_id":"b","error":"Running"}]}""");
        await model.RestoreAsync([TestApp.T("a").Full, TestApp.T("b").Full]);
        var toasts = t.Model.Toasts.Toasts.Select(x => (x.Title, x.Description)).ToList();
        Assert.Contains(("Could not unarchive thread", "Running"), toasts);
        Assert.Contains(toasts, x => x.Title == "Thread unarchived");
    }

    [Theory]
    [InlineData("My Work", "my-work")]
    [InlineData("été", "onepassword")]
    [InlineData("--", "onepassword")]
    [InlineData("Work", "work-3")]
    public void Ids_of_secret_providers(string label, string id) => Assert.Equal(id, SecretProviders.NewId(label, ["work", "work-2"]));

    [Fact]
    public void Device_hosts_are_checked_before_they_are_saved()
    {
        var gateway = new DeviceHostEntry("simlock", "Office", "https://g.ts.net:4700");
        Assert.Null(gateway.Problem());
        Assert.Equal("Give the host a label.", (gateway with { Label = " " }).Problem());
        foreach (var bad in new[] { "g.ts.net", "ftp://g", "https://g/path" }) Assert.StartsWith("Enter the gateway's origin", (gateway with { Origin = bad }).Problem());
        Assert.Equal("Keep the limits within the ranges shown.", (gateway with { MaxLeases = 21 }).Problem());
        Assert.Equal("Up to 1 device at once, each released after 60 min", (gateway with { MaxLeases = 1 }).Summary);
        Assert.Equal("Up to 2 sessions at once, each stopped after 60 min or 10 idle min", new DeviceHostEntry("expo").Summary);
        // An older entry without some fields.
        Assert.Equal((2, true), JsonSerializer.Deserialize<DeviceHostEntry>("""{"id":"x","kind":"expo"}""") is { } e ? (e.MaxConcurrentSessions, e.Enabled) : default);
    }

    [Fact]
    public async Task The_token_of_a_device_host_stays_out_of_the_copy_on_this_device()
    {
        using var t = new TestApp(online: true);
        t.Core.Routes["PUT /api/kv/deviceHosts"] = _ => new(200, "");
        var model = new DeviceHostList(t.Model);
        await model.PutAsync(new("simlock", "Office", "https://g", "secret-token"));
        Assert.Single(model.List);
        Assert.Null(t.Model.Data.Cached("deviceHosts"));
        t.Core.Routes["PUT /api/kv/deviceHosts"] = _ => new(403, "");
        await model.RemoveAsync(model.List[0].Id);
        Assert.Single(model.List);
    }

    [Fact]
    public void Sources_over_ssh_never_become_an_option()
    {
        var ssh = SshSource.Read("ssh://me@studio.local:2222")!;
        Assert.Equal(["-i", @"C:\k", "-o", "IdentitiesOnly=yes", "-p", "2222", "me@studio.local"], ssh.Arguments(@"C:\k").Skip(6).Take(7));
        Assert.Null(SshSource.Read("ssh://-oProxyCommand=x@h"));
        Assert.Null(SshSource.Read("https://h"));
    }

    [Fact]
    public async Task The_agents_and_the_macs_over_ssh_are_told_to_the_machine()
    {
        using var t = new TestApp(online: true);
        t.Core.Routes["GET /api/kv/devices.agent_access"] = _ => new(200, "false");
        t.Core.Routes["PUT /api/kv/devices.agent_access"] = _ => new(200, "");
        t.Core.Routes["PUT /api/kv/devices.sources"] = _ => new(200, "");
        var sync = new DeviceSync(t.Model);
        await sync.LoadAsync();
        Assert.False(t.Prefs.Bool(DeviceSync.AccessPref));
        Assert.DoesNotContain(t.Core.Requests, r => r.StartsWith("PUT /api/kv/devices"));
        t.Prefs.Set(DeviceSync.AccessPref, true);
        await sync.PushAccessAsync();
        Assert.Contains("PUT /api/kv/devices.agent_access true", t.Core.Requests);
        t.Prefs.Set(DeviceSync.SourcesPref, """["ssh://me@studio"]""");
        await sync.PushSourcesAsync();
        await sync.PushSourcesAsync();
        Assert.Single(t.Core.Requests, r => r == """PUT /api/kv/devices.sources [{"source":"ssh://me@studio","identity":null}]""");
    }

    [Fact]
    public void Checkouts_of_git_and_the_one_that_is_chosen()
    {
        using var t = new TestApp();
        var all = Checkouts.Read("worktree C:/web\nHEAD 1\nbranch refs/heads/main\n\nworktree C:/wt/fix\nHEAD 2\ndetached\n\n");
        Assert.Equal([(@"C:\web", "main", true), (@"C:\wt\fix", "fix", false)], all.Select(c => (c.Path, c.Title, c.IsMain)));
        Checkouts.Choose(t.Prefs, "p1", @"C:\wt\fix");
        Assert.Equal((@"C:\wt\fix", null), (Checkouts.Chosen(t.Prefs, "p1"), Checkouts.Chosen(t.Prefs, "p2")));
        Checkouts.Choose(t.Prefs, "p1", null);
        Assert.Null(Checkouts.Chosen(t.Prefs, "p1"));
    }

    [Fact]
    public void A_program_of_the_terminal_is_found_and_run()
    {
        Assert.Null(ConsoleProgram.Find("no-such-program-here"));
        Assert.False(ConsoleProgram.Run("no-such-program-here").Ok);
        var (ok, output) = ConsoleProgram.Run("cmd", "/c", "echo", "hello");
        Assert.True(ok);
        Assert.Contains("hello", output);
    }
}
