using Fondation.App.Composer;
using Fondation.App.Core;
using Fondation.App.Surfaces;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>What the user wrote is never lost: it stays on the disk until the daemon has it, comes back when it does not, and runs once when it is sent again.</summary>
public sealed class LostAnswerTests : IDisposable
{
    private readonly TestApp app = new();
    private readonly ComposerViewModel composer;
    private readonly TempFolder temp = new();

    public LostAnswerTests()
    {
        app.Core.Routes["GET /api/providers"] = _ => new(200, """[{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"models":[{"id":"claude-opus-5-5","label":"Claude Opus 5.5"}]}]""");
        var providers = new ProviderBook(app.Core, a => a());
        app.Give(T("a"), T("b"));
        composer = new ComposerViewModel(app.Model, providers, a => a(), temp.Path);
        app.Core.Go(CoreConnection.Online);
    }

    public void Dispose()
    {
        app.Dispose();
        temp.Dispose();
    }

    private static ThreadInfo T(string id, string status = "idle")
    {
        var view = new ThreadView(id, "p1", "Thread " + id, status, 1000) with { providerInstanceId = "claude-default", runtimeMode = "auto" };
        return new ThreadInfo(view.id, view.projectId, view.title, view.status, view.updatedAtMs) { Full = view };
    }

    private void Open(string id) => app.Model.Shell.Open(id);
    private string? Draft(string thread) => Rust.ThreadDraft(app.Prefs.State, thread)?.text;

    private void NoAnswer(bool of = true)
    {
        app.Core.FailureStatus = 0;
        app.Core.TurnFailure = of ? "No answer" : null;
    }

    [Fact]
    public async Task The_same_message_sent_again_keeps_its_ids()
    {
        Open("a");
        NoAnswer();
        composer.Text = "run the tests";
        await composer.SendAsync();
        Assert.Equal("run the tests", composer.Text);
        await composer.SendAsync();
        Assert.Equal(("run_1", "key_1"), (app.Core.Turns[1].runId, app.Core.Turns[1].idempotencyKey));
        composer.Text = "run all the tests";
        NoAnswer(false);
        await composer.SendAsync();
        Assert.Equal((null, null), (app.Core.Turns[2].runId, app.Core.Turns[2].idempotencyKey));
        Assert.Equal("", composer.Text);
        // The daemon has it: the same words are a new message.
        composer.Text = "run all the tests";
        await composer.SendAsync();
        Assert.Null(app.Core.Turns[3].idempotencyKey);
    }

    [Fact]
    public async Task A_refused_message_has_new_ids()
    {
        Open("a");
        app.Core.TurnFailure = "Usage limit";
        composer.Text = "hello";
        await composer.SendAsync();
        await composer.SendAsync();
        Assert.Null(app.Core.Turns[1].idempotencyKey);
    }

    [Fact]
    public async Task A_new_chat_without_an_answer_is_made_once()
    {
        app.Core.FailureStatus = 0;
        app.Core.MakeFailure = "No answer";
        composer.Text = "hello";
        await composer.SendAsync();
        Assert.Equal("hello", composer.Text);
        app.Core.MakeFailure = null;
        await composer.SendAsync();
        Assert.Equal(("thr_new1", "k1"), (app.Core.Made[1].threadId, app.Core.Made[1].idempotencyKey));
        Assert.Equal("thr_new1", Assert.Single(app.Core.Turns).threadId);
    }

    [Fact]
    public async Task A_message_during_a_turn_goes_again_under_its_own_id()
    {
        app.Give(T("a", "running"), T("b"));
        Open("a");
        app.Core.Routes["POST /api/threads/a/followup"] = _ => new(0, "");
        composer.Text = "the other file";
        await composer.SendAsync();
        Assert.Equal("the other file", composer.Text);
        await composer.SendAsync();
        var sent = Assert.Single(app.Core.Requests, r => r.StartsWith("POST /api/threads/a/followup", StringComparison.Ordinal));
        var key = Assert.Single(app.Core.Turns).idempotencyKey;
        Assert.StartsWith("fu_", key);
        Assert.Contains(key!, sent);
    }

    [Fact]
    public async Task A_message_on_its_way_is_on_the_disk()
    {
        var gate = new TaskCompletionSource();
        app.Core.Gate = gate.Task;
        Open("a");
        composer.Text = "keep me";
        var sending = composer.SendAsync();
        Assert.Equal(("", "keep me"), (composer.Text, Draft("a")));
        gate.SetResult();
        await sending;
        Assert.True(string.IsNullOrEmpty(Draft("a")));
    }

    [Fact]
    public async Task On_another_page_it_waits_in_the_draft_of_its_thread()
    {
        var gate = new TaskCompletionSource();
        app.Core.Gate = gate.Task;
        Open("a");
        NoAnswer();
        composer.Text = "for a";
        var sending = composer.SendAsync();
        Open("b");
        composer.Text = "for b";
        gate.SetResult();
        await sending;
        Assert.Equal(("for b", "for a"), (composer.Text, Draft("a")));
        Open("a");
        Assert.Equal("for a", composer.Text);
    }

    [Fact]
    public async Task It_comes_back_before_what_was_typed_since()
    {
        var gate = new TaskCompletionSource();
        app.Core.Gate = gate.Task;
        Open("a");
        NoAnswer();
        composer.Text = "first";
        var sending = composer.SendAsync();
        composer.Text = "second";
        gate.SetResult();
        await sending;
        Assert.StartsWith("first", composer.Text);
        Assert.EndsWith("second", composer.Text);
    }

    [Fact]
    public async Task A_change_of_a_queued_message_the_daemon_refused_is_not_lost()
    {
        app.Core.Routes["GET /api/threads/a/queue"] = _ => new(200, """{"queued":[{"run_id":"r1","text":"one","attachments":[],"queued_at_ms":1}],"can_send_now":false,"can_promote_to_steer":true,"is_held":true}""");
        app.Core.Routes["PATCH /api/threads/a/queue/r1"] = _ => new(500, "busy");
        app.Give(T("a", "running"));
        Open("a");
        await Task.Yield();
        composer.EditQueued(composer.Queue.Messages[0]);
        composer.Text = "one, changed";
        await composer.SendAsync();
        Assert.Equal(("one, changed", "r1"), (composer.Text, composer.Queue.Editing?.runId));
    }

    [Fact]
    public async Task The_side_chat_and_its_message_are_made_once()
    {
        Open("a");
        var side = new SideChatModel(app.Model);
        app.Core.FailureStatus = 0;
        app.Core.MakeFailure = "No answer";
        side.SetText("why?");
        await side.SendAsync();
        Assert.Equal("why?", side.Text);
        app.Core.MakeFailure = null;
        NoAnswer();
        await side.SendAsync();
        Assert.Equal(("thr_new1", "k1"), (app.Core.Made[1].threadId, app.Core.Made[1].idempotencyKey));
        Assert.Equal("why?", side.Text);
        NoAnswer(false);
        await side.SendAsync();
        Assert.Equal(2, app.Core.Made.Count);
        Assert.Equal(("key_1", ""), (app.Core.Turns[1].idempotencyKey, side.Text));
    }
}
