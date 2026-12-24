using Fondation.App.Core;
using Fondation.App.Notices;
using Fondation.App.Shell;
using uniffi.fondation_client_core;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>The notices on a fake daemon and a fake Windows: what reaches the banner, the notification, the bell, the other devices.</summary>
public sealed class NoticesTests : IDisposable
{
    private sealed class FakeSystem : INoticeSystem
    {
        public bool Allowed { get; set; } = true;
        public bool Active { get; set; } = true;
        public List<(SystemNotice Notice, int Buttons)> Shown { get; } = [];
        public List<string> Withdrawn { get; } = [];
        public int Sounds, Fronts;
        public uint Count { get; private set; }
        public bool Confirms { get; set; } = true;
        public List<string> Asked { get; } = [];

        void INoticeSystem.Show(SystemNotice notice, IReadOnlyList<SystemNoticeButton> buttons) => Shown.Add((notice, buttons.Count));
        public void Withdraw(IReadOnlyList<string> ids) => Withdrawn.AddRange(ids);
        public void PlaySound() => Sounds++;
        public void Badge(uint count) => Count = count;
        public void OpenSettings() { }
        public Task<bool> ConfirmOwnerAsync(string reason) { Asked.Add(reason); return Task.FromResult(Confirms); }
        public void BringToFront() => Fronts++;
    }

    private readonly TestApp app = new();
    private readonly FakeSystem system = new();
    private readonly NoticesModel model;

    public NoticesTests()
    {
        app.Core.Go(CoreConnection.Online);
        model = new NoticesModel(app.Model, system);
        Give(("a", "idle"), ("b", "running"));
    }

    public void Dispose()
    {
        model.Dispose();
        app.Dispose();
    }

    private void Give(params (string Id, string Status)[] threads) => app.Give([.. threads.Select(t => new ThreadInfo(t.Id, "p1", "Thread " + t.Id, t.Status, 1000)
    {
        Full = new ThreadView(t.Id, "p1", "Thread " + t.Id, t.Status, 1000) with { runId = "r1", runDurationMs = 62_000, pendingRequestKind = t.Status == "awaiting_input" ? "user_input" : null },
    })]);

    [Fact]
    public void A_turn_that_ends_in_another_thread_shows_a_banner_and_is_read_with_the_thread()
    {
        Give(("a", "idle"), ("b", "completed"));
        var r = Assert.Single(model.Banners).record;
        Assert.Equal(("Thread b", "Finished in 1m 2s", "b"), (r.title, r.body, r.threadId));
        Assert.Equal((1u, 1u, 0u), (model.Unread, system.Count, model.NeedsYou));
        Assert.Empty(system.Shown);
        app.Model.Shell.Open("b");
        Assert.Empty(model.Banners);
        Assert.Equal((0u, 0u), (model.Unread, system.Count));
        Assert.Equal(["b"], app.Core.Presence.Read);
    }

    [Fact]
    public void The_thread_on_screen_and_the_first_list_say_nothing()
    {
        app.Model.Shell.Open("b");
        Give(("a", "idle"), ("b", "completed"));
        Assert.Empty(model.Banners);
        Assert.Equal(0u, model.Unread);
    }

    [Fact]
    public void Behind_other_windows_the_mode_decides()
    {
        system.Active = false;
        Give(("a", "idle"), ("b", "completed"));
        Assert.Equal((0, 0, 1), (system.Shown.Count, system.Sounds, app.Core.Presence.Refreshes));
        app.Prefs.Set(NoticesModel.ModeKey, "sound");
        Give(("a", "running"), ("b", "running"));
        Give(("a", "completed"), ("b", "running"));
        Assert.Equal((0, 1), (system.Shown.Count, system.Sounds));
        app.Prefs.Set(NoticesModel.ModeKey, "notifications-and-sound");
        Give(("a", "idle"), ("b", "awaiting_input"));
        var n = Assert.Single(system.Shown).Notice;
        Assert.Equal(("attention:b", "Needs your answer", true, NoticeInterruption.TimeSensitive), (n.id, n.body, n.sound, n.interruption));
        // Answered: the notification leaves, and the bell with it.
        Assert.Equal(1u, model.NeedsYou);
        Give(("a", "idle"), ("b", "running"));
        Assert.Contains("attention:b", system.Withdrawn);
        Assert.Equal(0u, model.NeedsYou);
    }

    [Fact]
    public void A_switch_that_is_off_and_a_silenced_thread_stay_quiet()
    {
        app.Prefs.Set("pref.notify.turnFinished", false);
        Give(("a", "idle"), ("b", "completed"));
        Assert.Empty(model.Banners);
        app.Prefs.Set("pref.notify.turnFinished", true);
        Give(("a", "running"), ("b", "completed"));
        Give(("a", "completed"), ("b", "completed"));
        model.Silence(Assert.Single(model.Banners).record);
        Assert.Empty(model.Banners);
        Assert.True(model.IsSilenced("a"));
        model.Unsilence("a");
        Assert.False(model.IsSilenced("a"));
        app.Prefs.Set(NoticesModel.BadgeKey, false);
        Assert.Equal(0u, system.Count);
    }

    [Fact]
    public void Another_device_in_use_gets_the_alert_and_what_it_read_leaves_here()
    {
        app.Prefs.Set(NoticesModel.ModeKey, "notifications");
        system.Active = false;
        app.Core.Presence.Next = new([new("dev-1", "ios", true, null)], [], false);
        Give(("a", "idle"), ("b", "completed"));
        Assert.Empty(system.Shown);
        Assert.Equal((1u, "ios"), (model.Unread, Assert.Single(model.Peers).platform));
        app.Core.Presence.Next = new([], [new("b", DateTimeOffset.UtcNow.AddMinutes(1).ToUnixTimeMilliseconds())], false);
        model.ActivationChanged();
        Assert.Equal(0u, model.Unread);
    }

    [Fact]
    public void The_sound_keeps_the_notifications_as_they_are()
    {
        Assert.Equal(["sound", "notifications-and-sound", "off", "notifications"],
            [NoticesModel.WithSound("off", true), NoticesModel.WithSound("notifications", true), NoticesModel.WithSound("sound", false), NoticesModel.WithSound("notifications-and-sound", false)]);
    }

    [Fact]
    public async Task Pull_requests_speak_from_the_second_list_on()
    {
        string List(string checks) => $$"""{"viewer":"me","items":[{"repository":"o/shop","number":7,"title":"Fix the cart","project_id":"p1","author":"me","checks_state":"{{checks}}","viewer_review_requested":false}]}""";
        app.Core.Routes["GET /api/mobile/pull-requests?state=open&limit=30"] = _ => new(200, List("pending"));
        await model.ReadPullRequestsAsync();
        Assert.Empty(model.History);
        app.Core.Routes["GET /api/mobile/pull-requests?state=open&limit=30"] = _ => new(200, List("failing"));
        await model.ReadPullRequestsAsync();
        var r = Assert.Single(model.History);
        Assert.Equal(("#7 Fix the cart", "Checks failed"), (r.title, r.body));
    }

    private const string Pairs = """{"requests":[{"id":"q1","device":"Pixel 9","verification_code":"120-554","remaining_ms":60000}]}""";

    [Fact]
    public async Task A_device_is_let_in_once_the_owner_confirmed()
    {
        model.Requests.TakePairs(Pairs);
        var n = Assert.Single(model.Requests.Banners);
        Assert.Equal(("Pixel 9 wants to connect to Desk", "Approve only if it shows code 120-554.", 1u), (n.title, n.body, model.NeedsYou));
        system.Confirms = false;
        await model.Requests.AnswerAsync(n.id, "approve");
        Assert.Equal("approve Pixel 9 to connect to this PC", Assert.Single(system.Asked));
        Assert.Equal("Not confirmed. Nothing was sent.", model.Requests.ErrorOf(n));
        Assert.DoesNotContain(app.Core.Requests, r => r.Contains("/pair/"));

        system.Confirms = true;
        await model.Requests.AnswerAsync(n.id, "approve");
        Assert.Equal("That did not go through. Try again.", model.Requests.ErrorOf(n));
        app.Core.Routes["POST /api/pair/requests/q1/approve"] = _ => new(200, "{}");
        await model.Requests.AnswerAsync(n.id, "approve");
        Assert.Empty(model.Requests.Pending);
        Assert.Equal("Allowed", Rust.AppNoticeOutcome(Assert.Single(model.Requests.Recent)));
        model.ClearRecent();
        Assert.Empty(model.Requests.Recent);
    }

    [Fact]
    public void A_device_decided_elsewhere_leaves_and_its_notification_answers_the_same_way()
    {
        system.Active = false;
        model.Requests.TakePairs(Pairs);
        Assert.Equal(2, Assert.Single(system.Shown).Buttons);
        Assert.True(model.Requests.FromSystem("pair:q1", null));
        app.Core.Routes["POST /api/pair/requests/q1/deny"] = _ => new(200, "{}");
        var deny = Rust.AppNoticeKinds().Find(k => k.kind == AppNoticeKind.PairingRequest)!.systemButtons.Find(b => b.title == "Not now")!;
        Assert.False(model.Requests.FromSystem("pair:q1", deny.identifier));
        Assert.Equal("Declined", Rust.AppNoticeOutcome(Assert.Single(model.Requests.Recent)));

        model.Requests.TakePairs(Pairs.Replace("q1", "q2"));
        model.Requests.TakePairs("""{"requests":[]}""");
        Assert.Empty(model.Requests.Pending);
        Assert.Contains("pair:q2", system.Withdrawn);
    }

    [Fact]
    public async Task A_device_of_the_account_waits_until_someone_decides()
    {
        AccountDevice Device(string id, string status, bool current = false) => new(id, "iPad", "ios", status, "442-118", 1, null, null, current);
        var asked = new List<(string, bool)>();
        Task<bool> Answer(string id, bool yes) { asked.Add((id, yes)); return Task.FromResult(true); }
        model.Requests.TakeDevices([Device("d1", "pending"), Device("d2", "approved"), Device("d3", "pending", true)], Answer);
        var n = Assert.Single(model.Requests.Pending);
        Assert.Equal(("iPad wants to join your Fondation account", "Approve only if it shows code 442-118."), (n.title, n.body));
        system.Confirms = true;
        await model.Requests.AnswerAsync(n.id, "approve");
        Assert.Equal(("d1", true), Assert.Single(asked));
        model.Requests.TakeDevices([Device("d4", "pending")], Answer);
        Assert.Single(model.Requests.Pending);
        model.Requests.TakeDevices([], Answer);
        Assert.Empty(model.Requests.Pending);
    }

    [Fact]
    public async Task A_lost_connection_is_in_the_inbox_until_it_is_back()
    {
        model.Requests.Patience = TimeSpan.FromMilliseconds(5);
        app.Core.Go(CoreConnection.Offline);
        app.Core.Give(app.Core.Shell!);
        app.Model.Session.Retry();
        for (var i = 0; i < 100 && model.Requests.Pending.Count == 0; i++) await Task.Delay(10);
        var n = Assert.Single(model.Requests.Pending);
        Assert.Equal("Desk is unreachable", n.title);
        Assert.Empty(model.Requests.Banners);
        await model.Requests.AnswerAsync(n.id, "retry");
        Assert.Single(model.Requests.Pending);
        app.Core.Go(CoreConnection.Online);
        app.Core.Give(app.Core.Shell!);
        Assert.Empty(model.Requests.Pending);
        Assert.Equal("Back online", Rust.AppNoticeOutcome(Assert.Single(model.Requests.Recent)));
    }

    [Fact]
    public async Task Slow_requests_show_one_toast_that_leaves_with_them()
    {
        var toasts = new DaemonToasts(app.Model, new ProviderBook(app.Core, a => a()), () => true);
        SlowRequests At(uint ms, bool given = false) => Rust.SlowRequests([new("api/shell", ms, given)], "Desk", 2_000, 10_000);
        toasts.Show(At(2_340));
        toasts.Show(At(3_000));
        var t = Assert.Single(app.Model.Toasts.Toasts);
        Assert.Equal(("Some requests are slow", "GET /api/shell  3000 ms"), (t.Title, Assert.Single(t.Details)));
        toasts.Show(At(10_100, true));
        Assert.Equal("Fondation on Desk was too busy to answer.", Assert.Single(app.Model.Toasts.Toasts).Title);
        await toasts.ProbeAsync();
        Assert.Empty(app.Model.Toasts.Toasts);
    }

    [Fact]
    public async Task A_provider_updated_since_the_last_start_is_told_once()
    {
        string Provider(string version) => $$"""[{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"version":"{{version}}","models":[]}]""";
        async Task Launch(string version)
        {
            app.Core.Routes["GET /api/providers"] = _ => new(200, Provider(version));
            var book = new ProviderBook(app.Core, a => a());
            using var stop = new CancellationTokenSource();
            new DaemonToasts(app.Model, book, () => false).Start(stop.Token);
            await book.LoadAsync();
            await book.LoadAsync();
            stop.Cancel();
        }
        await Launch("2.1.0");
        Assert.Empty(app.Model.Toasts.Toasts);
        await Launch("2.2.0");
        Assert.Equal("Claude Code updated: 2.2.0", Assert.Single(app.Model.Toasts.Toasts).Title);
    }
}
