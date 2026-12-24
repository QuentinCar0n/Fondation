using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using uniffi.fondation_client_core;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Notices;

/// <summary>The bell beside the name of the app, with the number of things that wait for a person (NoticeInboxButton).</summary>
internal sealed partial class Bell : UserControl
{
    /// <summary>White on the usual red is hard to read at this size.</summary>
    private const uint Red = 0xB00010;

    public Bell(NoticesModel model)
    {
        IsTabStop = false;
        var icon = Kit.Icon(AppIcon.Bell, 16, "Fg");
        var count = Kit.Text("", 10, "Fg", FontWeights.Bold).Digits().With(t => { t.Foreground = Tokens.Fixed(0xFFFFFF); t.IsTextScaleFactorEnabled = false; t.HorizontalAlignment = HorizontalAlignment.Center; });
        var badge = new Border
        {
            MinWidth = 16, Height = 16, CornerRadius = new CornerRadius(8), Padding = new Thickness(4, 0, 4, 0), Background = Tokens.Fixed(Red), Child = count, IsHitTestVisible = false,
            HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, -1, -3, 0),
        }.Decorative();
        var button = new SoftButton { Width = 28, Height = 28, Content = icon }.Colors(null, "FgHover").Does(() => model.ShowInbox(!model.InboxOpen)).Tip(Texts.Notice_Title).Named(Texts.Notice_Title, "fd.bell");
        Content = new Grid { Width = 28, Height = 28, VerticalAlignment = VerticalAlignment.Center, Children = { button, badge } };
        uint? shown = null;
        void Draw()
        {
            var n = model.NeedsYou;
            if (n == shown) return;
            badge.Shown(n > 0);
            count.Text = Math.Min(n, 99).ToString();
            AutomationProperties.SetFullDescription(button, n > 0 ? Texts.Notice_Waiting.Fill(("n", n)) : "");
            button.State(n > 0 ? Texts.Notice_Waiting.Fill(("n", n)) : "");
            if (shown is not null && !Motion.Reduced) Bounce(icon);
            shown = n;
        }
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
    }

    private static void Bounce(FrameworkElement icon)
    {
        icon.RenderTransformOrigin = new(0.5, 0.5);
        var scale = new ScaleTransform();
        icon.RenderTransform = scale;
        foreach (var axis in new[] { "ScaleX", "ScaleY" }) Motion.To(scale, axis, 1, TimeSpan.FromMilliseconds(420), 1.35, ease: new BackEase { Amplitude = 0.6, EasingMode = EasingMode.EaseOut });
    }
}

/// <summary>
/// Over the window (NoticeSurfaceHost): the request that came first at the top, and the panel of the notifications under
/// the bell. A click beside the panel, or Escape, closes it.
/// </summary>
internal sealed partial class NoticeHost : Grid
{
    private readonly NoticesModel model;
    private readonly ContentPresenter banner = new() { MaxWidth = 460, Margin = new Thickness(12, 10, 12, 0), VerticalAlignment = VerticalAlignment.Top, HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly Border veil = new() { Background = Tokens.Clear };
    private readonly Border panel;
    private readonly InboxView inbox;
    private Control? before;
    private string drawn = "";

    public NoticeHost(AppServices services, NoticesModel model)
    {
        this.model = model;
        inbox = new InboxView(model);
        panel = new Border
        {
            Width = 380, MaxHeight = 540, CornerRadius = new CornerRadius(20), Background = Glass.Brush(), BorderBrush = Tokens.Brush("GlassBorder"), BorderThickness = new Thickness(1), HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(80, 46, 12, 12), Child = inbox, RenderTransform = new ScaleTransform(), RenderTransformOrigin = new(0, 0),
        }.With(b => Motion.Shadow(b, 48));
        veil.Tapped += (_, _) => model.ShowInbox(false);
        Children.Add(banner);
        Children.Add(veil);
        Children.Add(panel);
        veil.Shown(false);
        panel.Shown(false);
        // From the whole window: the button that had the keyboard goes with its request.
        KeyEventHandler escape = (_, e) =>
        {
            if (e.Key != VirtualKey.Escape || !model.InboxOpen || VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot).Any(p => p.Child is MenuFlyoutPresenter)) return;
            model.ShowInbox(false);
            e.Handled = true;
        };
        UIElement? root = null;
        this.While(() => { model.Changed += Draw; root = XamlRoot.Content; root.AddHandler(PreviewKeyDownEvent, escape, false); Draw(); }, () => { model.Changed -= Draw; root?.RemoveHandler(PreviewKeyDownEvent, escape); });
        services.Shell.PropertyChanged += (_, e) => { if (e.PropertyName is nameof(ShellViewModel.ThreadId) or nameof(ShellViewModel.Page)) model.ShowInbox(false); };
    }

    private void Draw()
    {
        var open = model.InboxOpen;
        if (open != (panel.Visibility == Visibility.Visible))
        {
            veil.Shown(open);
            panel.Shown(open);
            if (open)
            {
                before = FocusManager.GetFocusedElement(XamlRoot) as Control;
                Motion.FadeIn(panel);
                if (!Motion.Reduced) foreach (var axis in new[] { "ScaleX", "ScaleY" }) Motion.To(panel.RenderTransform, axis, 1, TimeSpan.FromMilliseconds(200), 0.96);
                DispatcherQueue.TryEnqueue(inbox.TakeFocus);
            }
            else before?.Focus(FocusState.Programmatic);
        }
        var list = open ? [] : model.Requests.Banners;
        var first = list.Count > 0 ? list[0] : null;
        var state = first is null ? "" : $"{first}|{list.Count}|{model.Requests.IsAnswering(first)}|{model.Requests.ErrorOf(first)}";
        if (state == drawn) return;
        var comes = drawn.Length == 0;
        drawn = state;
        banner.Content = first is null ? null : new RequestNoticeCard(model, first, banner: true, list.Count - 1);
        if (!comes || Motion.Reduced) return;
        var move = new TranslateTransform();
        banner.RenderTransform = move;
        Motion.To(move, "Y", 0, TimeSpan.FromMilliseconds(400), -80, ease: new BackEase { Amplitude = 0.2, EasingMode = EasingMode.EaseOut });
        Motion.FadeIn(banner);
    }
}

/// <summary>"Notifications": what needs a person, then what happened (NoticeInboxPanel, NoticeInbox).</summary>
internal sealed partial class InboxView : GroupView
{
    private const int MostRecent = 30;
    private readonly NoticesModel model;
    private readonly StackPanel body = new() { Spacing = 16, Padding = new Thickness(16) };
    private readonly SoftButton close;
    private string drawn = "";

    public InboxView(NoticesModel model)
    {
        this.model = model;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        SoftButton more = null!;
        more = SoftButton.OfIcon(AppIcon.More, Texts.Notice_More, () =>
        {
            var read = NoticeLook.Item(Texts.Notice_MarkAllRead, model.MarkAllRead);
            read.IsEnabled = model.Unread > 0;
            new MenuFlyout { Items = { read, NoticeLook.Item(Texts.Notice_ClearRecent, model.ClearRecent, destructive: true) } }.ShowAt(more);
        }, 24, 15).Id("fd.inbox.more");
        close = SoftButton.OfIcon(AppIcon.Close, Texts.Notice_Close, () => model.ShowInbox(false), 24, 12).Id("fd.inbox.close");
        var head = Kit.Line(4, ("*", Kit.Text(Texts.Notice_Title, 15, "Fg", FontWeights.SemiBold).Heading(1)), ("Auto", more), ("Auto", close)).With(g => g.Margin = new Thickness(16, 14, 16, 4));
        Content = Kit.Stack(0, ("Auto", head), ("*", new ScrollViewer { Content = body, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto }));
        this.Named(Texts.Notice_Title, "fd.inbox");
        AutomationProperties.SetIsDialog(this, true);
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
    }

    public void TakeFocus() => close.Focus(FocusState.Programmatic);

    private void Draw()
    {
        if (!model.InboxOpen) return;
        var requests = model.Requests;
        // Requests first, then states: the connection.
        var pending = requests.Pending.OrderBy(n => n.kind == AppNoticeKind.Connection).ToList();
        var open = model.OpenRequests;
        var recent = requests.Recent;
        var history = model.History.Where(r => r.resolved || r.category is not (NoticeCategory.Approval or NoticeCategory.Question)).Take(MostRecent).ToList();
        var state = string.Join('\n', pending.Select(n => $"{n}{requests.IsAnswering(n)}{requests.ErrorOf(n)}").Concat(open.Select(r => $"{r}")).Append("-").Concat(recent.Select(n => $"{n}")).Concat(history.Select(r => $"{r}")));
        if (state == drawn && body.Children.Count > 0) return;
        drawn = state;
        body.Children.Clear();
        if (pending.Count == 0 && open.Count == 0)
        {
            body.Children.Add(Kit.Column(6, Kit.Icon(AppIcon.CheckCircle, 26).With(i => i.HorizontalAlignment = HorizontalAlignment.Center), Kit.Text(Texts.Notice_Nothing, 14, "Fg", FontWeights.SemiBold).With(t => t.HorizontalAlignment = HorizontalAlignment.Center),
                Kit.Text(Texts.Notice_NothingDetail, 12.5, "FgMuted", wrap: true).With(t => t.TextAlignment = TextAlignment.Center)).Pad(0, 18, 0, 18).Id("fd.inbox.nothing"));
        }
        else
        {
            body.Children.Add(Section(Texts.Notice_NeedsYou, [.. pending.Select(n => new RequestNoticeCard(model, n)), .. open.Select(r => Kit.Box(NoticeRow.Of(model, r), "Fg04", radius: 14, padding: new Thickness(8, 0, 8, 0)))]));
        }
        if (recent.Count == 0 && history.Count == 0) return;
        body.Children.Add(Section(Texts.Notice_Recent, [.. recent.Select(n => new RequestNoticeCard(model, n)), Kit.Column(0, [.. history.Select(r => NoticeRow.Of(model, r))]).Pad(8, 0, 8, 0)]));
    }

    private static StackPanel Section(string title, IEnumerable<UIElement> rows) =>
        Kit.Column(8, [Kit.Text(title.ToUpper(System.Globalization.CultureInfo.CurrentCulture), 12, "FgMuted", FontWeights.SemiBold).Named(title).Heading(2), .. rows]);
}

/// <summary>The toasts, in the bottom right corner (ToastHost), and over them the notices while no composer is on screen.</summary>
internal sealed partial class ToastHost : UserControl
{
    public ToastHost(AppServices services)
    {
        var center = services.Toasts;
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Right;
        VerticalAlignment = VerticalAlignment.Bottom;
        Margin = new Thickness(0, 0, 16, 16);
        var list = new StackPanel { Spacing = 8 };
        if (!Motion.Reduced) list.ChildrenTransitions = [new AddDeleteThemeTransition(), new RepositionThemeTransition()];
        var notices = new LimitedStack(most: 5) { Width = 356 };
        Content = Kit.Column(8, notices, list);
        var cards = new Dictionary<Toast, FrameworkElement>();
        center.Toasts.CollectionChanged += (_, _) =>
        {
            foreach (var gone in cards.Keys.Except(center.Toasts).ToList()) { list.Children.Remove(cards[gone]); cards.Remove(gone); }
            foreach (var t in center.Toasts) if (!cards.ContainsKey(t)) list.Children.Add(cards[t] = Card(center, t));
        };
        if (services.Notices is not { } model) return;
        List<NoticeRecord> drawn = [];
        void Draw()
        {
            // Over a page, or beside a panel that fills the window, there is no composer.
            var hidden = services.Shell.Page is null && services.Shell.Panel is not { Open: true, Maximized: true };
            var next = hidden ? [] : model.Banners.Select(b => b.record).ToList();
            if (next.SequenceEqual(drawn)) return;
            drawn = next;
            notices.Set([.. next.Select(r => ((FrameworkElement)new NoticeBannerView(model, r), Rust.NoticeStackPriority(r.priority)))]);
        }
        model.Changed += Draw;
        services.Shell.PropertyChanged += (_, e) => { if (e.PropertyName is nameof(ShellViewModel.Page) or nameof(ShellViewModel.Panel)) Draw(); };
        Draw();
    }

    private static Border Card(ToastCenter center, Toast toast)
    {
        var title = Kit.Text("", 13, "TextStrong", FontWeights.Medium, wrap: true);
        var words = Kit.Text("", 12, "FgMuted", wrap: true);
        var mark = new ContentPresenter { Width = 16, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 0, 0) };
        var lines = Kit.Column(2).Shown(false);
        var toggle = SoftButton.Ghost(toast.ShowDetails, text: "Fg").Pad(-6, 0, 0, 0).Id("fd.toast.details");
        toggle.HorizontalAlignment = HorizontalAlignment.Left;
        toggle.Does(() =>
        {
            var open = lines.Visibility == Visibility.Collapsed;
            lines.Shown(open);
            var next = open ? toast.HideDetails : toast.ShowDetails;
            ((TextBlock)((StackPanel)toggle.Content).Children[0]).Text = next;
            toggle.Named(next);
        });
        SoftButton Button(ToastAction a, bool primary) => SoftButton.Action(a.Title, () => { a.Run(); center.Close(toast); }, primary, height: 26);
        var buttons = Kit.Row(6, [.. toast.Extra.Select(a => Button(a, false)), toast.Secondary is { } s ? Button(s, false) : null, toast.Action is { } p ? Button(p, true) : null]);
        buttons.HorizontalAlignment = HorizontalAlignment.Right;
        var card = Kit.Box(Kit.Column(8, Kit.Line(8, ("Auto", mark), ("*", Kit.Column(3, title, words, toggle, lines)),
            ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Toast_Close, () => center.Close(toast), 18, 10).With(b => b.VerticalAlignment = VerticalAlignment.Top))),
            buttons.Children.Count == 0 ? null : buttons), "Popover", "Hairline", 10, new Thickness(12)).With(b => { b.Width = 356; Motion.Shadow(b, 40); });
        void Say()
        {
            title.Text = toast.Heading;
            words.Text = toast.Description ?? "";
            words.Shown(words.Text.Length > 0);
            var (icon, tint) = toast.Kind switch
            {
                ToastKind.Success => (AppIcon.CheckCircle, "Done"), ToastKind.Warning => (AppIcon.Warning, "Amber"), ToastKind.Error => (AppIcon.Error, "Removed"), _ => (AppIcon.Info, "FgMuted"),
            };
            mark.Content = toast.Kind == ToastKind.Loading ? new ProgressRing { Width = 14, Height = 14, MinWidth = 0, MinHeight = 0 }
                : Kit.Icon(icon, 14, tint).With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled);
            card.Named(Texts.Toast_Label.Fill(("title", toast.Heading)), "fd.toast");
            toggle.Shown(toast.Details.Count > 0);
            lines.Children.Clear();
            foreach (var d in toast.Details) lines.Children.Add(Kit.Text(d, 11, "FgMuted", wrap: true, mono: true));
        }
        toast.PropertyChanged += (_, _) => Say();
        Say();
        AutomationProperties.SetLiveSetting(title, toast.Kind == ToastKind.Error ? AutomationLiveSetting.Assertive : AutomationLiveSetting.Polite);
        return card;
    }
}
