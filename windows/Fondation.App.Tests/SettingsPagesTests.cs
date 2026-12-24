using Fondation.App.Core;
using Fondation.App.Settings;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>What the pages of the settings keep, and where.</summary>
public sealed class SettingsPagesTests
{
    private const string Merged = "/api/kv/settings.autoSettleMerged", Mine = "/api/kv/settings.project.p1.autoSettleMerged";

    [Fact]
    public async Task A_project_replaces_the_value_of_the_machine_and_gives_it_back()
    {
        using var t = new TestApp(online: true);
        t.Give();
        t.Core.Routes["GET " + Merged] = _ => new(200, "false");
        t.Core.Routes["PUT " + Mine] = _ => new(200, "");
        t.Core.Routes["DELETE " + Mine] = _ => new(200, "");
        var value = new ScopedValue(t.Model, "autoSettleMerged", "true");
        await value.LoadAsync();
        Assert.Equal((false, true), (value.On, value.IsSet));

        t.Model.Scope.Set("p1");
        await value.LoadAsync();
        Assert.Equal((false, false), (value.On, value.IsSet));
        await value.SetAsync(true);
        Assert.Contains($"PUT {Mine} true", t.Core.Requests);
        Assert.Equal((true, true), (value.On, value.IsSet));
        Assert.Equal("p1", Assert.Single(t.Model.Overrides.Of("autoSettleMerged")).Id);

        await value.ResetAsync();
        Assert.Equal((false, false), (value.On, value.IsSet));
        Assert.Empty(t.Model.Overrides.Of("autoSettleMerged"));
    }

    [Fact]
    public async Task A_machine_that_cannot_be_read_keeps_what_is_shown()
    {
        using var t = new TestApp(online: true);
        var value = new ScopedValue(t.Model, "autoSettleMerged", "true");
        t.Core.Routes["GET " + Merged] = _ => new(200, "false");
        await value.LoadAsync();
        t.Core.Routes["GET " + Merged] = _ => new(0, "");
        await value.LoadAsync();
        Assert.False(value.On);
        // None there: the usual value.
        t.Core.Routes["GET " + Merged] = _ => new(404, "");
        await value.LoadAsync();
        Assert.True(value.On);
    }

    [Theory]
    [InlineData("\"7\"", 7)]
    [InlineData("\"\"", null)]
    [InlineData("null", null)]
    [InlineData("12.4", 12)]
    [InlineData("\"400\"", 90)]
    [InlineData("-3", 1)]
    [InlineData("{}", 7)]
    public void Days_of_auto_settle(string json, int? days) => Assert.Equal(days, AutoSettle.Days(json));

    [Fact]
    public void The_snooze_choices_are_edited_and_come_back()
    {
        using var t = new TestApp();
        var options = new SnoozeOptions(t.Model.Prefs);
        Assert.Equal(5, options.List.Count);
        Assert.False(options.Changed);
        options.Add();
        options.Set(2, o => o.At(9 * 60 + 5));
        Assert.Equal(("today", "09:05"), (options.List[2].When, options.List[2].Time));
        var wednesday = new DateTime(2026, 12, 23, 10, 0, 0);
        // This morning is over: it is in no menu now.
        Assert.Equal("Menu now: In 1 hour · In 3 hours · Tomorrow · In 1 day · Next week · Indefinitely", options.MenuNow(wednesday));
        Assert.Equal(("In 3 hours", "13"), options.List[1].Preview(wednesday, d => d.Hour.ToString()));
        Assert.Equal(("Next week", "Mon 9"), options.List[4].Preview(wednesday, d => d.Hour.ToString()));
        for (var i = 0; i < 5; i++) options.Add();
        Assert.Equal(SnoozeOptions.Most, options.List.Count);
        options.RemoveAt(0);
        Assert.Equal(7, options.List.Count);
        options.Reset();
        Assert.Equal(5, options.List.Count);
    }

    [Fact]
    public async Task The_model_of_the_titles_is_sent_once_for_quick_changes()
    {
        using var t = new TestApp(online: true);
        t.Core.Routes["GET /api/kv/text_generation_model"] = _ => new(200, """{"instructions":"Short"}""");
        var title = new TitleModel(t.Model) { Wait = TimeSpan.FromMilliseconds(30) };
        await title.LoadAsync();
        Assert.Equal(("", "Short"), (title.Selection, title.Instructions));
        await Task.WhenAll(title.SelectAsync("off"), title.SelectAsync("claude/opus"));
        Assert.Equal("claude/opus", title.Selection);
        var sent = Assert.Single(t.Core.Requests, r => r.StartsWith("PUT /api/kv/text_generation_model"));
        Assert.Contains("\"model\":\"opus\"", sent);
        Assert.Contains("Short", sent);
    }

    [Fact]
    public async Task The_defaults_come_back_on_the_device_and_when_asked_on_the_machine()
    {
        using var t = new TestApp(online: true);
        var defaults = new DeviceDefaults(t.Model);
        SettingsGroup[] general = [SettingsMap.Group("general")!], look = [SettingsMap.Group("appearance")!];
        Assert.False(defaults.Changed(general));
        t.Model.Prefs.Set("pref.confirmUnpin", true);
        t.Model.Prefs.Set("pref.appearance.themeDark", "sage");
        t.Model.Prefs.Set("pref.threads.defaultWorkspace", "worktree");
        Assert.True(defaults.Changed(general) && defaults.Changed(look));
        Assert.EndsWith(" Changed: Theme mix, New thread mode.", defaults.Message());
        t.Model.Scope.Set("p1");
        await defaults.RestoreAsync(false);
        Assert.False(defaults.Changed(general) || defaults.Changed(look));
        Assert.True(t.Model.Scope.IsAll);
        Assert.DoesNotContain(t.Core.Requests, r => r.StartsWith("PUT /api/settings"));
        await defaults.RestoreAsync(true);
        Assert.Contains(t.Core.Requests, r => r.StartsWith("PUT /api/settings") && r.Contains("\"worktree_cleanup_after_days\":14"));
    }

    [Fact]
    public async Task The_servers_of_the_machine_and_of_the_agents()
    {
        using var t = new TestApp(online: true);
        using var home = new TempFolder();
        Directory.CreateDirectory(home.File(".codex"));
        File.WriteAllText(home.File(@".codex\config.toml"), "[mcp_servers.github]\ncommand = \"npx\"\nargs = [\"-y\", \"gh\"]\n");
        File.WriteAllText(home.File(".claude.json"), """{"mcpServers":{"github":{"command":"npx","args":["-y","gh"]},"docs":{"url":"https://d"}}}""");
        t.Core.Routes["GET /api/mcp-servers"] = _ => new(200, """[{"name":"files","transport":"stdio","command_or_url":"npx","args":[],"enabled":true}]""");
        t.Core.Routes["POST /api/mcp-servers"] = _ => new(403, "");
        var model = new McpServersModel(t.Model) { Home = home.Path };
        await model.LoadAsync();
        await model.ScanAsync();
        Assert.Equal(["files"], model.Names);
        Assert.Equal(["Claude", "Codex"], model.Agents);
        Assert.Equal(["docs", "github"], model.Found!.Select(f => f.name));
        await model.EnableAsync(model.Groups![0].servers[0], false);
        Assert.Contains(t.Core.Requests, r => r.StartsWith("POST /api/mcp-servers") && r.Contains("\"enabled\":false"));
        // The refusal is told.
        Assert.Equal("Could not save files", t.Model.Toasts.Toasts[^1].Title);
        await model.SignOutAsync("files");
        Assert.Equal("Couldn't sign out of files.", model.Notice);
    }

    [Fact]
    public async Task An_import_takes_the_preferences_of_the_desktop_and_gives_them_back()
    {
        using var t = new TestApp(online: true);
        const string Entries = """[{"source":"a","source_key":"wrap","source_value":true,"target":"mac_pref","key":"pref.appearance.wordWrap","value":true,"status":"client"},{"target":"ios_pref","key":"x","value":1,"status":"client"}]""";
        t.Core.Routes["POST /api/import/settings"] = body => new(200, $$"""{"import_id":"i1","dry_run":{{(body!.Contains("true") ? "true" : "false")}},"applied":3,"source_dir":"C:/x","entries":{{Entries}}}""");
        t.Core.Routes["POST /api/import/settings/undo"] = _ => new(200, """{"restored":["a","b"]}""");
        var import = new SettingsImport(t.Model);
        var plan = await import.PreviewAsync();
        Assert.Equal(["apply", "client"], import.Rows(plan!).Select(r => r.Status));

        t.Core.Routes["GET /api/kv/import.source.clientPrefs"] = _ => new(200, """{"import_id":"i1","mac":{"pref.appearance.wordWrap":true}}""");
        await import.ImportAsync();
        Assert.Equal("3 environment values, 1 app preferences imported.", import.Result);
        Assert.True(t.Model.Prefs.Bool("pref.appearance.wordWrap"));
        Assert.Equal("unchanged", import.Rows(plan!)[0].Status);

        t.Core.Routes["GET /api/kv/import.source.clientPrefs"] = _ => new(200, """{"import_id":"i2","undo":true}""");
        await import.UndoAsync();
        Assert.Equal("Undone: 2 environment values, 1 app preferences restored.", import.Result);
        Assert.False(t.Model.Prefs.Bool("pref.appearance.wordWrap"));
    }

    [Theory]
    [InlineData(5, "5 seconds ago")]
    [InlineData(3600, "1 hour ago")]
    [InlineData(172_800, "2 days ago")]
    [InlineData(0, "now")]
    public void Ages(long seconds, string said) => Assert.Equal(said, Ago.Long(0, seconds * 1000));
}
