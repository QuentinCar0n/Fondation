using Fondation.App.Composer;
using Fondation.App.Core;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>The actions of a project: kept, changed, run by a key, and approved before they start a worktree.</summary>
public sealed class ProjectScriptsTests : IDisposable
{
    private readonly TestApp app = new();
    private readonly TempFolder temp = new();
    private readonly ComposerViewModel composer;

    public ProjectScriptsTests()
    {
        app.Core.Routes["GET /api/providers"] = _ => new(200, """[{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"models":[{"id":"claude-opus-5-5","label":"Claude Opus 5.5"}]}]""");
        app.Give(TestApp.T("a"));
        composer = new ComposerViewModel(app.Model, new ProviderBook(app.Core, a => a()), a => a(), temp.Path);
        app.Core.Go(CoreConnection.Online);
    }

    private ProjectScripts Scripts => composer.Scripts;

    public void Dispose()
    {
        app.Dispose();
        temp.Dispose();
    }

    [Fact]
    public void Actions_are_kept_in_their_order_as_the_Mac_writes_them()
    {
        Scripts.Put("p1", new ProjectScript("S1", "Dev server", "npm run dev") { Keybinding = "ctrl+shift+u", PreviewUrl = "http://localhost:3000" });
        Scripts.Put("p1", new ProjectScript("S2", "Install", "npm ci") { RunOnWorktreeCreate = true });
        Assert.Contains("\"previewURL\":\"http://localhost:3000\"", app.Prefs.Text("fondation.projectScripts.p1"));
        Scripts.Put("p1", Scripts.Of("p1")[0] with { Name = "Server" });
        Scripts.Move("p1", "S2", 0);
        Assert.Equal(["Install", "Server"], Scripts.Of("p1").Select(s => s.Name));
        Assert.Equal(["S2"], Scripts.ForWorktrees("p1").Select(s => s.Id));
        Assert.Empty(Scripts.Of("p2"));
        Scripts.Remove("p1", "S2");
        Assert.Single(Scripts.Of("p1"));
    }

    [Fact]
    public void The_key_of_an_action_runs_it_in_its_project()
    {
        Scripts.Put("p1", new ProjectScript("S1", "Dev server", "npm run dev") { Keybinding = "ctrl+shift+u" });
        app.Model.Shell.Open("a");
        Assert.Equal("script.S1.run", app.Model.Keys.CommandOf("ctrl+shift+u", []));
    }

    [Fact]
    public async Task Commands_of_a_worktree_are_asked_once_for_each_wording()
    {
        var project = app.Model.Shell.Projects[0];
        var asked = 0;
        var answer = false;
        Scripts.Ask = (_, commands) => { asked++; Assert.Equal(["npm ci"], commands); return Task.FromResult(answer); };
        ProjectScript[] list = [new("S2", "Install", "npm ci")];
        Assert.True(await Scripts.MayRunAsync(project, []));
        Assert.False(await Scripts.MayRunAsync(project, list));
        answer = true;
        Assert.True(await Scripts.MayRunAsync(project, list));
        Assert.True(await Scripts.MayRunAsync(project, list));
        Assert.Equal(2, asked);
    }

    [Fact]
    public async Task A_refused_command_gives_the_message_back_and_makes_no_thread()
    {
        app.Model.Shell.StartDraft("p1");
        Scripts.Put("p1", new ProjectScript("S2", "Install", "npm ci") { RunOnWorktreeCreate = true });
        composer.SetWorktree(true);
        composer.Text = "Do it";
        await composer.SubmitAsync();
        Assert.Equal("Do it", composer.Text);
        Assert.Empty(app.Core.Made);
        Scripts.Ask = (_, _) => Task.FromResult(true);
        await composer.SubmitAsync();
        Assert.Single(app.Core.Made);
    }
}
