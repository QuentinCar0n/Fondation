using System.Text.Json;
using Fondation.App.Composer;
using Fondation.App.Core;
using Fondation.App.Settings;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>The composer on a fake daemon: drafts, menus, models, files, queue, and every way a message leaves.</summary>
public sealed class ComposerTests : IDisposable
{
    private const string Providers = """
        [{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"models":[
            {"id":"claude-opus-5-5","label":"Claude Opus 5.5","supports_fast_mode":true,"efforts":["low","medium","high"]},{"id":"claude-sonnet-5-5","label":"Claude Sonnet 5.5"}]},
         {"instance_id":"claude-work","label":"Work","driver_kind":"claude","available":true,"appearance":{"accent_color":"#dc2626"},"models":[{"id":"claude-opus-5-5","label":"Claude Opus 5.5"}]},
         {"instance_id":"codex-default","label":"Codex","driver_kind":"codex","available":true,"models":[{"id":"gpt-6","label":"GPT-6"}]}]
        """;

    private readonly TestApp app = new();
    private readonly ProviderBook providers;
    private readonly ComposerViewModel composer;
    private readonly TempFolder temp = new();

    public ComposerTests()
    {
        app.Core.Routes["GET /api/providers"] = _ => new(200, Providers);
        providers = new ProviderBook(app.Core, a => a());
        app.Give(T("a"), T("b"));
        composer = new ComposerViewModel(app.Model, providers, a => a(), temp.Path);
        app.Core.Go(CoreConnection.Online);
    }

    public void Dispose()
    {
        app.Dispose();
        temp.Dispose();
    }

    private static ThreadInfo T(string id, string status = "idle", Func<ThreadView, ThreadView>? with = null)
    {
        var view = new ThreadView(id, "p1", "Thread " + id, status, 1000) with { providerInstanceId = "claude-default", runtimeMode = "auto" };
        if (with is not null) view = with(view);
        return new ThreadInfo(view.id, view.projectId, view.title, view.status, view.updatedAtMs) { Full = view };
    }

    private void Open(string id) => app.Model.Shell.Open(id);
    private void Advanced() => app.Prefs.Set(SettingsNavViewModel.ModeKey, "advanced");
    private string? Sent(string start) => app.Core.Requests.LastOrDefault(r => r.StartsWith(start, StringComparison.Ordinal));
    private JsonElement Body(string start) => JsonDocument.Parse(Sent(start)!["POST ".Length..].Split(' ', 2)[1]).RootElement;

    [Fact]
    public void Each_thread_keeps_its_draft()
    {
        composer.Text = "a new idea";
        Assert.Equal(("a new idea", true), (app.Model.Shell.Sidebar.Draft!.Preview, app.Model.Shell.Sidebar.Draft.Selected));
        Open("a");
        Assert.Equal("", composer.Text);
        composer.Text = "for a";
        Open("b");
        Assert.Equal("", composer.Text);
        Assert.True(app.Model.Shell.Sidebar.Rows.OfType<Shell.ThreadRow>().Single(r => r.Id == "a").Face.HasDraft);
        Assert.False(app.Model.Shell.Sidebar.Draft!.Selected);
        Open("a");
        Assert.Equal("for a", composer.Text);
        app.Model.Shell.StartDraft();
        Assert.Equal("a new idea", composer.Text);
        composer.DiscardDraft();
        Assert.Null(app.Model.Shell.Sidebar.Draft);
    }

    [Fact]
    public async Task A_new_chat_is_made_by_its_first_message()
    {
        composer.Text = "  Find why the cart is empty after signing in, please  ";
        await composer.SendAsync();
        var made = Assert.Single(app.Core.Made);
        Assert.Equal(("Find why the cart is empty after signing in, ple", "p1", "claude-default", "auto", false), (made.title, made.projectId, made.provider, made.runtimeMode, made.useWorktree));
        var turn = Assert.Single(app.Core.Turns);
        Assert.Equal(("thr_new1", "default", "medium"), (turn.threadId, turn.interactionMode, turn.options.effort));
        Assert.Equal("", composer.Text);
        Assert.Equal("thr_new1", app.Model.Shell.ThreadId);
    }

    [Fact]
    public async Task A_refused_message_comes_back()
    {
        app.Core.MakeFailure = "No worktree here";
        composer.Text = "hello";
        await composer.SendAsync();
        Assert.Equal(("hello", (string?)null), (composer.Text, app.Model.Shell.ThreadId));
        Assert.Equal(("Couldn't start the chat", "No worktree here"), (app.Model.Toasts.Toasts[^1].Title, app.Model.Toasts.Toasts[^1].Description));
        Open("a");
        app.Core.TurnFailure = "Usage limit";
        composer.Text = "again";
        await composer.SendAsync();
        Assert.Equal("again", composer.Text);
        Assert.Equal(("a", "Usage limit", false), app.Model.Banners.SendFailure);
    }

    [Fact]
    public async Task Offline_the_message_waits_until_the_text_changes_or_the_daemon_is_back()
    {
        Open("a");
        app.Core.Go(CoreConnection.Offline);
        composer.Text = "hello";
        Assert.Equal("Environment disconnected", composer.Button.label);
        await composer.SendAsync();
        Assert.True(composer.Held);
        Assert.Equal([ComposerNotice.HeldSend], composer.Notices);
        Assert.Equal("Sending when ready", composer.Button.label);
        composer.Text = "hello you";
        Assert.False(composer.Held);
        await composer.SendAsync();
        app.Core.Go(CoreConnection.Online);
        await Task.Yield();
        Assert.Equal("hello you", Assert.Single(app.Core.Turns).text);
        Assert.False(composer.Held);
    }

    [Fact]
    public async Task During_a_turn_the_daemon_steers_or_queues()
    {
        app.Core.Routes["POST /api/threads/a/followup"] = _ => new(200, """{"client_msg_id":"x","mode":"steer","decided_by":"rule","reason":"a correction"}""");
        app.Give(T("a", "running"), T("b"));
        Open("a");
        Assert.True(composer.ShowsStop);
        composer.Text = "no, the other file";
        Assert.False(composer.ShowsStop);
        Assert.Equal("Steer message", composer.Button.label);
        await composer.SendAsync();
        Assert.Equal("steer", Body("POST /api/threads/a/followup").GetProperty("mode").GetString());
        composer.Text = "and then the tests";
        await composer.SendAsync(ctrl: true);
        Assert.Equal("queue", Body("POST /api/threads/a/followup").GetProperty("mode").GetString());
        Assert.Empty(app.Core.Turns);
        Assert.Equal("a", app.Model.Shell.ThreadId);

        // A daemon without the route: a message with files is queued, since a steer takes none.
        app.Core.Routes.Remove("POST /api/threads/a/followup");
        composer.Files.Set([new TurnAttachment("h", "f.txt", "text/plain", 1)]);
        composer.Text = "with a file";
        await composer.SendAsync();
        Assert.Contains("queue_turn", Sent("POST /api/dispatch"));
        // Refused: it is back.
        app.Core.Routes["POST /api/threads/a/followup"] = _ => new(409, "Not now");
        composer.Text = "again";
        await composer.SendAsync();
        Assert.Equal(("again", "Not now"), (composer.Text, app.Model.Banners.SendFailure!.Value.Message));
    }

    [Fact]
    public async Task Another_provider_picked_during_a_turn_goes_as_a_turn()
    {
        await providers.LoadAsync();
        app.Give(T("a", "running"));
        Open("a");
        composer.Models.Pick("gpt-6");
        composer.Text = "go on there";
        await composer.SendAsync();
        Assert.Equal(("codex-default", "gpt-6"), (app.Core.Turns[0].provider, app.Core.Turns[0].model));
    }

    [Fact]
    public async Task The_model_is_the_one_of_the_thread_until_another_is_picked()
    {
        await providers.LoadAsync();
        app.Give(T("a", with: t => t with { modelId = "claude-sonnet-5-5" }), T("b", with: t => t with { providerInstanceId = "claude-work", modelId = "claude-opus-5-5" }));
        Open("a");
        Assert.Equal("claude-sonnet-5-5", composer.Models.Shown);
        Assert.Equal("Sonnet 5.5, Medium", composer.Models.Description);
        composer.Models.SetEffort("max");
        composer.Models.SetFast(true);
        composer.Models.Pick("claude-opus-5-5");
        Assert.Equal("low", composer.Models.Effort == "max" ? "max" : "low");
        Assert.Contains("Fast", composer.Models.Description);
        composer.Text = "x";
        await composer.SendAsync();
        Assert.Equal(("claude-opus-5-5", true, true), (app.Core.Turns[^1].model, app.Core.Turns[^1].options.fastMode, app.Core.Turns[^1].options.thinking));
        Open("b");
        Assert.Equal("claude-work|claude-opus-5-5", composer.Models.Shown);
        Assert.Contains("Work", composer.Models.Description);
        composer.Text = "y";
        await composer.SendAsync();
        Assert.Null(app.Core.Turns[^1].model);
        Assert.Equal(["claude-opus-5-5"], composer.Models.Recents);
    }

    [Fact]
    public async Task Several_models_make_several_threads()
    {
        await providers.LoadAsync();
        composer.Models.Pick("claude-opus-5-5");
        composer.Models.ToggleSeveral("gpt-6");
        Assert.Equal("Opus 5.5, GPT-6", composer.Models.Description);
        composer.Text = "Compare";
        await composer.SendAsync();
        Assert.Equal(["Compare (Opus 5.5)", "Compare (GPT-6)"], app.Core.Made.Select(m => m.title));
        Assert.All(app.Core.Made, m => Assert.True(m.useWorktree));
        Assert.Equal(["claude-default", "codex-default"], app.Core.Turns.Select(t => t.provider));
        Assert.Empty(composer.Models.Several);
        Open("a");
        composer.Models.ToggleSeveral("gpt-6");
        Assert.Empty(composer.Models.Several);
    }

    [Fact]
    public async Task Commands_run_and_are_not_sent()
    {
        Open("a");
        composer.Text = "/clear";
        await composer.RunAsync(BuiltinCommand.Clear);
        Assert.Equal([ComposerNotice.FreshSession], composer.Notices);
        composer.Text = "start over";
        await composer.SendAsync();
        Assert.NotNull(Sent("POST /api/threads/a/fresh-session"));
        Assert.Empty(composer.Notices);
        composer.Text = "/compact";
        await composer.SendAsync();
        Assert.Contains("trigger_compaction", Sent("POST /api/dispatch"));
        composer.Text = "/side why here?";
        await composer.SendAsync();
        var side = app.Core.Made[^1];
        Assert.Equal(("why here?", true, "a"), (side.title, side.isSideChat, side.parentThreadId));
        Assert.Equal("a", app.Model.Shell.ThreadId);
        composer.Text = "/echo hi";
        await composer.SendAsync();
        Assert.Equal("/echo hi", app.Core.Turns[^1].text);
    }

    [Fact]
    public async Task Citations_and_a_reply_go_before_the_message()
    {
        Open("a");
        composer.Selection = "the old\ntext";
        composer.Cite();
        composer.Citations[0].Comment = "why?";
        composer.ReplyTo = "an answer";
        composer.Text = "Explain";
        await composer.SendAsync();
        Assert.Equal("> an answer\n\n> the old\n> text\n\nwhy?\n\nExplain", app.Core.Turns[0].text);
        Assert.Empty(composer.Citations);
        Assert.Null(composer.ReplyTo);
        composer.Selection = "that";
        composer.AskInSideChat();
        Assert.Equal("/side > that\n\n", composer.Text);
    }

    [Fact]
    public async Task Files_are_sent_at_once_and_a_failure_can_be_tried_again()
    {
        var file = temp.File("notes.md");
        await File.WriteAllTextAsync(file, "hello");
        app.Core.Routes["POST /api/assets"] = _ => new(500, "");
        await composer.Files.AddAsync([file]);
        var upload = Assert.Single(composer.Files.Uploads);
        Assert.True(upload.Failed);
        Assert.Equal("Attachment 'notes.md' failed to upload.", composer.Files.Notice);
        app.Core.Routes["POST /api/assets"] = _ => new(200, """{"hash_blake3":"h1","filename":"notes.md","mime":"text/markdown","size_bytes":5}""");
        await composer.Files.RetryAsync(upload);
        Assert.Empty(composer.Files.Uploads);
        Assert.Equal(file, composer.Files.OriginOf(Assert.Single(composer.Files.Ready)));
        Assert.True(composer.CanSend);
        await composer.SendAsync();
        Assert.Equal("h1", app.Core.Turns[0].attachments[0].hashBlake3);
        Assert.True(composer.Files.IsEmpty);

        var drawing = temp.File("logo.psd.svg");
        await File.WriteAllTextAsync(drawing, "x");
        await composer.DropAsync([temp.Path, drawing], null);
        Assert.Contains("@" + temp.Path, composer.Text);
    }

    [Fact]
    public async Task A_long_paste_is_a_file()
    {
        app.Core.Routes["POST /api/assets"] = _ => new(200, """{"hash_blake3":"h","filename":"pasted-text.txt","mime":"text/plain","size_bytes":40000}""");
        Assert.False(composer.PasteText("short"));
        Assert.True(composer.PasteText(new string('x', 40_000)));
        await Task.Yield();
        Assert.Equal("text/plain", app.Core.Sent[0].Mime);
        Assert.Equal(("Large paste attached as pasted-text.txt", "40 KB · Use Ctrl+Shift+V to keep a large paste inline."), (app.Model.Toasts.Toasts[^1].Title, app.Model.Toasts.Toasts[^1].Description));
        composer.PasteText(new string('y', 40_000));
        Assert.EndsWith("pasted-text-2.txt", app.Core.Sent[1].File);
    }

    [Fact]
    public async Task The_menu_of_the_field_follows_the_word()
    {
        Advanced();
        app.Core.Routes["GET /api/composer/catalog?project_id=p1"] = _ => new(200, """{"skills":[{"name":"deploy","description":"Ships it","scope":"project","path":"C:\\s.md"}],"commands":[]}""");
        app.Core.Routes["GET /api/projects/p1/paths?q=sr&limit=80"] = _ => new(200, """[{"path":"src","kind":"directory"},{"path":"src/main.rs","kind":"file"}]""");
        void Type(string text) { composer.Text = text; composer.Cursor = text.Length; composer.UpdateMenu(); }
        Type("/");
        Assert.Equal(8, composer.Menu.Items.Count);
        composer.Menu.Move(-1);
        Assert.Equal("deploy", composer.Menu.Current!.title);
        var (edit, _) = composer.Menu.Accept(composer.Text, composer.Menu.Current)!.Value;
        Assert.Equal("$deploy ", edit.text);
        Assert.False(composer.Menu.IsOpen);
        Type("@sr");
        Assert.Equal("Searching workspace files...", composer.Menu.Message);
        for (var i = 0; i < 50 && composer.Menu.Items.Count == 0; i++) await Task.Delay(20);
        Assert.Equal(["src", "main.rs"], composer.Menu.Items.Select(i => i.title));
        composer.Menu.Dismiss();
        composer.UpdateMenu();
        Assert.False(composer.Menu.IsOpen);
        Type("@src");
        Assert.True(composer.Menu.IsOpen);
        Type("#");
        await Task.Yield();
        Assert.Equal("Pull requests are not available for this project.", composer.Menu.Message);
    }

    [Fact]
    public async Task The_queue_is_edited_moved_and_resumed()
    {
        const string queue = """{"queued":[{"run_id":"r1","text":"one","attachments":[],"queued_at_ms":1},{"run_id":"r2","text":"/deploy","attachments":[],"queued_at_ms":2}],"can_send_now":false,"can_promote_to_steer":true,"is_held":true}""";
        app.Core.Routes["GET /api/threads/a/queue"] = _ => new(200, queue);
        app.Give(T("a", "running", t => t with { queuedTurns = 2 }));
        Open("a");
        await Task.Yield();
        Assert.True(composer.Queue.Held);
        app.Core.Routes["PATCH /api/threads/a/queue/r1"] = _ => new(200, "{}");
        composer.EditQueued(composer.Queue.Messages[0]);
        Assert.Equal(("one", "Update queued message"), (composer.Text, composer.Button.label));
        composer.Text = "one, changed";
        await composer.SendAsync();
        Assert.Contains("\"one, changed\"", Sent("PATCH /api/threads/a/queue/r1"));
        Assert.Equal("", composer.Text);
        // A command of the provider cannot join the turn: it goes first.
        await composer.SendQueuedNowAsync(composer.Queue.Messages[1]);
        Assert.Contains("\"before_run_id\":\"r1\"", Sent("POST /api/threads/a/queue/r2/move"));
        app.Core.Routes["POST /api/threads/a/queue/resume"] = _ => new(409, "Still limited");
        await composer.Queue.ResumeAsync();
        Assert.NotEqual("", composer.Queue.ResumeError);
    }

    [Fact]
    public void The_stash_swaps_with_what_is_written()
    {
        composer.Text = "first";
        composer.Stash();
        composer.Text = "second";
        Assert.Equal("first", composer.Stashed[0].text);
        composer.Restore(composer.Stashed[0].id);
        Assert.Equal(("first", "second"), (composer.Text, composer.Stashed.Single().text));
        composer.StashOpen = true;
        composer.DeleteStashed(composer.Stashed[0].id);
        Assert.False(composer.StashOpen);
    }

    [Fact]
    public async Task A_suggestion_waits_in_the_empty_field()
    {
        app.Core.Routes["GET /api/threads/a/prompt-suggestion"] = _ => new(200, """{"run_id":"r","text":"Add a test"}""");
        Open("a");
        await Task.Yield();
        Assert.Equal(("Add a test", ""), (composer.Suggestion, composer.Placeholder));
        Assert.True(composer.UseSuggestion());
        Assert.Equal("Add a test", composer.Text);
        composer.Text = "";
        Assert.Null(composer.Suggestion);
        Assert.Equal("Ask anything. @ files, / commands", composer.Placeholder);
    }

    [Fact]
    public async Task Ctrl_enter_goes_on_to_the_next_thread_and_alt_to_a_new_chat()
    {
        Open("a");
        composer.Text = "go";
        await composer.SendAsync(ctrl: true);
        Assert.Equal("b", app.Model.Shell.ThreadId);
        composer.Text = "go";
        await composer.SendAsync(ctrl: true, alt: true);
        Assert.Null(app.Model.Shell.ThreadId);
        composer.Text = "in the background";
        await composer.SendAsync(ctrl: true);
        Assert.Null(app.Model.Shell.ThreadId);
        Assert.Equal(3, app.Core.Turns.Count);
    }

    [Fact]
    public async Task A_paused_thread_goes_on_with_an_empty_field()
    {
        app.Give(T("a", "paused_usage_limit"));
        Open("a");
        Assert.Equal("Resume thread", composer.Button.label);
        await composer.SendAsync();
        Assert.Equal("Continue", app.Core.Turns[0].text);
    }

    [Fact]
    public void The_mode_is_the_one_of_the_thread()
    {
        composer.SetMode("full_access");
        app.Give(T("a", with: t => t with { runtimeMode = "supervised" }));
        Open("a");
        Assert.Equal("supervised", composer.Mode);
        app.Model.Shell.StartDraft();
        Assert.Equal("full_access", composer.Mode);
    }

    [Theory]
    [InlineData(1, "1 byte")]
    [InlineData(999, "999 bytes")]
    [InlineData(33_000, "33 KB")]
    [InlineData(1_240_000, "1.2 MB")]
    public void Sizes(long bytes, string expected) => Assert.Equal(expected, FileSize.Of(bytes));

    [Fact]
    public async Task The_previous_worktree_is_taken_again()
    {
        composer.SayPrevious();
        Assert.Equal("No previous worktree", app.Model.Toasts.Toasts[^1].Title);
        app.Give(T("a", with: t => t with { worktreePath = @"C:\trees\fix-cart", branch = "fix/cart" }), T("b"));
        app.Model.Shell.StartDraft("p1");
        composer.SetWorktree(true);
        composer.SayPrevious();
        Assert.Equal(("fix-cart", false), (composer.Picked!.Label, composer.UseWorktree));
        Assert.Equal("Previous worktree: fix-cart", app.Model.Toasts.Toasts[^1].Title);
        composer.Text = "Go on";
        await composer.SubmitAsync();
        Assert.Contains("worktree_bound", Sent("POST /api/dispatch"));
        Assert.Null(composer.Picked);
    }

    [Fact]
    public async Task Triage_goes_before_the_message_and_ends_with_it()
    {
        composer.StartTriage();
        Assert.True(composer.Triage);
        composer.Text = "The app froze";
        await composer.SubmitAsync();
        Assert.StartsWith("Triage a Fondation problem.", app.Core.Turns[^1].text);
        Assert.EndsWith("The app froze", app.Core.Turns[^1].text);
        Assert.False(composer.Triage);
    }

    [Fact]
    public async Task An_archived_thread_takes_no_message_until_it_is_back()
    {
        Open("a");
        var told = 0;
        composer.StateChanged += () => told++;
        app.Give(T("b"));
        app.Model.Shell.Sidebar.Archived = ["a"];
        Assert.True(composer.Archived);
        Assert.True(told > 0);
        app.Core.Routes["POST /api/threads/archive"] = _ => new(500, "");
        await composer.UnarchiveAsync();
        Assert.NotEqual("", composer.ArchiveError);
    }

    [Fact]
    public async Task What_is_dropped_is_named_linked_or_sent()
    {
        var folder = Directory.CreateDirectory(Path.Combine(temp.Path, "src")).FullName;
        await composer.DropAsync([folder], null);
        Assert.Equal("@" + folder, composer.Text.Trim());
        composer.Text = "";
        await composer.DropAsync([], "b");
        Assert.Equal("[Thread b](fondation://thread/b)", composer.Text.Trim());
        var file = Path.Combine(temp.Path, "log.txt");
        await File.WriteAllTextAsync(file, "log");
        await composer.DropAsync([file], null);
        Assert.Contains(app.Core.Sent, s => s.File == file);
    }

    [Fact]
    public void The_mode_picked_for_a_new_chat_is_not_taken_back_by_a_setting()
    {
        composer.SetMode("full_access");
        app.Core.Go(CoreConnection.Online);
        Assert.Equal("full_access", composer.Mode);
        Open("a");
        Assert.Equal("auto", composer.Mode);
        app.Model.Shell.StartDraft();
        Assert.Equal("full_access", composer.Mode);
    }
}
