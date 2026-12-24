using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;
using Rows = Fondation.App.Conversation.Rows;

namespace Fondation.App.Notices;

/// <summary>What the views of the notices share: tints, menus, dates.</summary>
internal static class NoticeLook
{
    public static string Tint(NoticeCategory c) => c switch
    {
        NoticeCategory.TurnFinished => "Done", NoticeCategory.Failed or NoticeCategory.Error => "Removed", NoticeCategory.HostHealth => "Amber", _ => "Working",
    };

    public static string Tint(AppNoticeKind k) => k switch
    {
        AppNoticeKind.RemoteDesktopConsent or AppNoticeKind.Connection or AppNoticeKind.ExtensionStopped => "ToneWarning",
        AppNoticeKind.RunFinished => "Done", AppNoticeKind.RunFailed => "Removed", AppNoticeKind.Info => "FgMuted", _ => "Accent",
    };

    public static string Age(long at) => Rust.NoticeAge(at, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());

    /// <summary>An icon in a round of its own tint.</summary>
    public static Border Round(string symbol, string tint, double size, double icon, double opacity) => new Border
    {
        Width = size, Height = size, CornerRadius = new CornerRadius(size / 2), Background = Tokens.Brush(tint, opacity), VerticalAlignment = VerticalAlignment.Top,
        Child = Rows.Symbol(symbol, icon, tint).With(i => i.HorizontalAlignment = HorizontalAlignment.Center),
    }.Decorative();

    public static MenuFlyoutItem Item(string text, Action run, bool destructive = false)
    {
        var item = new MenuFlyoutItem { Text = text };
        if (destructive) item.Foreground = Tokens.Brush("ToneDanger");
        item.Click += (_, _) => run();
        return item;
    }

    public static void OnMenu(this FrameworkElement view, Func<MenuFlyout> make) => view.ContextRequested += (_, e) =>
    {
        e.Handled = true;
        make().ShowAt(view, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Position = e.TryGetPosition(view, out var p) ? p : null });
    };
}

/// <summary>A notice above the composer: one line, Open, a cross (NoticeBanner).</summary>
internal sealed partial class NoticeBannerView : GroupView
{
    public NoticeBannerView(NoticesModel model, NoticeRecord r)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var info = Rust.NoticeCategoryInfo(r.category);
        var tint = NoticeLook.Tint(r.category);
        var times = r.count < 2 ? null : Kit.Box(Kit.Text($"×{r.count}", 11, "FgMuted", FontWeights.SemiBold).Digits(), "Pill", radius: 8, padding: new Thickness(5, 0, 5, 0)).With(b => b.Height = 16)
            .Named(Texts.Notice_Times.Fill(("n", r.count)));
        var open = r.threadId is null ? null : new SoftButton
        {
            MinHeight = 24, CornerRadius = new CornerRadius(6), Padding = new Thickness(9, 0, 9, 0), Content = Kit.Text(Texts.Notice_Open, 12, "Fg", FontWeights.Medium),
        }.Colors("Pill", "Fg06").Does(() => model.Open(r)).Named(Texts.Notice_OpenThread, "fd.notice.open");
        var line = Kit.Line(8, ("16", Rows.Symbol(info.symbol, 13, tint)),
            ("*", Kit.Line(6, ("Auto", Kit.Text(r.title, 13, "TextStrong", FontWeights.Medium).With(t => t.MaxWidth = 420)), ("*", r.body.Length == 0 ? new Border() : Kit.Text(r.body, 12, "FgMuted")), ("Auto", times))),
            ("Auto", open), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Notice_Dismiss, () => model.CloseBanner(r), 22, 10).Named(Texts.Notice_DismissNotice, "fd.notice.dismiss")));
        Content = new Grid
        {
            Children =
            {
                // The tint over the canvas: the timeline does not show through.
                Kit.Box(null, "Canvas", radius: 10),
                new Border
                {
                    CornerRadius = new CornerRadius(10), Background = Tokens.Brush(tint, 0.08), BorderBrush = Tokens.Brush(tint, 0.25), BorderThickness = new Thickness(1), MinHeight = 36, Padding = new Thickness(12, 0, 6, 0), Child = line,
                },
            },
        };
        this.OnMenu(() =>
        {
            var menu = new MenuFlyout { Items = { NoticeLook.Item(Texts.Notice_MuteHour, () => model.MuteForAnHour(r)) } };
            if (r.threadId is not null) menu.Items.Add(NoticeLook.Item(Texts.Notice_Silence, () => model.Silence(r)));
            return menu;
        });
        AutomationProperties.SetLiveSetting(this, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        this.Named($"{info.label}: {r.title}. {r.body}", "fd.notice.banner");
    }
}

/// <summary>A line of the history: a click opens the thread (NoticeHistoryRow).</summary>
internal static class NoticeRow
{
    public static SoftButton Of(NoticesModel model, NoticeRecord r)
    {
        var info = Rust.NoticeCategoryInfo(r.category);
        var tint = NoticeLook.Tint(r.category);
        var title = Rust.NoticeDisplayTitle(r);
        var words = r.body.Length == 0 ? info.label : r.body;
        var dot = new Ellipse { Width = 7, Height = 7, Fill = r.read ? Tokens.Clear : Tokens.Brush("Working"), VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 6, 0, 0) };
        var row = SoftButton.OfRow(Kit.Line(10, ("Auto", NoticeLook.Round(info.symbol, tint, 24, 13, 0.14)),
            ("*", Kit.Column(2, Kit.Line(6, ("*", Kit.Text(title, 13, "TextStrong", r.read ? FontWeights.Normal : FontWeights.SemiBold)), ("Auto", Kit.Text(NoticeLook.Age(r.lastAtMs), 11, "FgMuted"))),
                Kit.Text(words, 12, "FgMuted", wrap: true).With(t => { t.MaxLines = 2; t.TextTrimming = TextTrimming.CharacterEllipsis; }))), ("Auto", dot)), () => model.Open(r));
        row.Padding = new Thickness(4, 8, 4, 8);
        row.Named($"{title}, {words}, {NoticeLook.Age(r.lastAtMs)}", "fd.notice.row").State(r.read ? "" : Texts.Notice_Unread);
        if (r.threadId is not null) AutomationProperties.SetHelpText(row, Texts.Notice_OpensThread);
        row.OnMenu(() =>
        {
            var menu = new MenuFlyout { Items = { NoticeLook.Item(r.read ? Texts.Notice_MarkUnread : Texts.Notice_MarkRead, () => model.SetRead(r, !r.read)) } };
            if (r.threadId is { } id)
            {
                menu.Items.Add(model.IsSilenced(id) ? NoticeLook.Item(Texts.Notice_Unsilence, () => model.Unsilence(id)) : NoticeLook.Item(Texts.Notice_Silence, () => model.Silence(r)));
            }
            menu.Items.Add(NoticeLook.Item(Texts.Notice_Delete, () => model.Remove(r), destructive: true));
            return menu;
        });
        return row;
    }
}

/// <summary>The history, newest first, with a line between two (NoticeHistoryList).</summary>
internal sealed partial class NoticeHistory : UserControl
{
    private readonly StackPanel rows = new();
    private readonly NoticesModel model;
    private readonly int most;
    private List<NoticeRecord> drawn = [];

    public NoticeHistory(NoticesModel model, int most)
    {
        (this.model, this.most) = (model, most);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Content = rows;
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
    }

    private void Draw()
    {
        var list = model.History.Take(most).ToList();
        if (rows.Children.Count > 0 && list.SequenceEqual(drawn)) return;
        drawn = list;
        rows.Children.Clear();
        if (list.Count == 0)
        {
            rows.Children.Add(Kit.Column(6, Kit.Icon(AppIcon.BellOff, 20).With(i => i.HorizontalAlignment = HorizontalAlignment.Center), Kit.Text(Texts.Notice_None, 13, "Fg", FontWeights.Medium).With(t => t.HorizontalAlignment = HorizontalAlignment.Center),
                Kit.Text(Texts.Notice_NoneDetail, 12, "FgMuted", wrap: true).With(t => t.TextAlignment = TextAlignment.Center)).Pad(12, 24, 12, 24).Id("fd.notice.none"));
            return;
        }
        for (var i = 0; i < list.Count; i++)
        {
            if (i > 0) rows.Children.Add(Kit.Rule("Divider"));
            rows.Children.Add(NoticeRow.Of(model, list[i]));
        }
    }
}

/// <summary>A notice with buttons, at the top of the window or in the inbox (AppNoticeCard).</summary>
internal sealed partial class RequestNoticeCard : GroupView
{
    public RequestNoticeCard(NoticesModel notices, AppNotice n, bool banner = false, int more = 0)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var model = notices.Requests;
        var info = model.KindOf(n);
        var busy = model.IsAnswering(n);
        var words = Kit.Column(2, Kit.Text(n.title, 13.5, "Fg", FontWeights.SemiBold, wrap: true), n.body.Length == 0 ? null : Kit.Text(n.body, 12.5, "FgMuted", wrap: true),
            model.ErrorOf(n) is { } error ? Kit.Text(error, 12, "ToneDanger", wrap: true).Id("fd.notice.error") : null, Rust.AppNoticeOutcome(n) is { } outcome ? Kit.Text(outcome, 12, "FgMuted", FontWeights.Medium).Id("fd.notice.outcome") : null);
        UIElement end = banner
            ? Kit.Row(4, more == 0 ? null : new SoftButton { MinHeight = 20, CornerRadius = new CornerRadius(10), Padding = new Thickness(7, 0, 7, 0), Content = Kit.Text($"+{more}", 11, "Fg", FontWeights.Bold).Digits() }
                .Colors("Fg08", "Fg14").Does(() => notices.ShowInbox(true)).Named(Texts.Notice_MoreIn.Fill(("n", more)), "fd.notice.moreIn"),
                SoftButton.OfIcon(AppIcon.Close, Texts.Notice_LaterTip, () => model.HideBanner(n.id), 22, 11).Named(Texts.Notice_Later, "fd.notice.later")).With(r => r.VerticalAlignment = VerticalAlignment.Top)
            : Kit.Text(NoticeLook.Age(n.resolvedAtMs ?? n.createdAtMs), 11, "FgMuted").With(t => t.VerticalAlignment = VerticalAlignment.Top);
        StackPanel? buttons = null;
        if (n.state == AppNoticeState.Pending && n.actions.Count > 0)
        {
            buttons = Kit.Row(8, busy ? new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 } : null);
            foreach (var a in Rust.NoticeActionsInOrder(n.actions)) buttons.Children.Add(Button(a, () => _ = model.AnswerAsync(n.id, a.id), !busy));
            buttons.HorizontalAlignment = HorizontalAlignment.Right;
        }
        var all = Kit.Column(10, Kit.Line(10, ("Auto", NoticeLook.Round(info.symbol, NoticeLook.Tint(n.kind), 30, 15, 0.15)), ("*", words), ("Auto", end)), buttons);
        Content = banner
            ? new Border { CornerRadius = new CornerRadius(22), Padding = new Thickness(14), Background = Glass.Brush(), BorderBrush = Tokens.Brush("GlassBorder"), BorderThickness = new Thickness(1), Child = all }.With(b => Motion.Shadow(b, 32))
            : new Border { CornerRadius = new CornerRadius(14), Padding = new Thickness(12), Background = Tokens.Brush("Fg04"), Child = all };
        this.Named($"{info.label}. {n.title}", banner ? "fd.notice.request.banner" : "fd.notice.request");
        if (banner) AutomationProperties.SetLiveSetting(this, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Assertive);
    }

    private static SoftButton Button(AppNoticeAction a, Action run, bool enabled)
    {
        var primary = a.role == AppNoticeRole.Primary;
        var b = new SoftButton
        {
            MinHeight = 30, CornerRadius = new CornerRadius(15), Padding = new Thickness(14, 0, 14, 0), IsEnabled = enabled, Opacity = enabled ? 1 : 0.5,
            Content = Kit.Text(a.title, 13, primary ? "OnAccent" : a.role == AppNoticeRole.Destructive ? "ToneDanger" : "Fg", FontWeights.Medium),
        };
        return b.Colors(primary ? "Accent" : "Fg08", primary ? "Fg06" : "Fg14").Does(run).Named(a.title, "fd.notice.action." + a.id);
    }
}
