using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Animation;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Shell;

/// <summary>
/// What is open over the window, one above the other, each with its veil. A click on the veil or Escape
/// closes the one on top; the keyboard stays in it, and goes back where it was.
/// </summary>
public sealed partial class OverlayHost : Grid
{
    private readonly AppServices services;
    private readonly Overlays overlays;
    private readonly Dictionary<string, (Grid View, Control? Before)> shown = [];

    public OverlayHost(AppServices services)
    {
        this.services = services;
        overlays = services.Shell.Overlays;
        overlays.Changed += _ => Show();
        KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Escape || overlays.Top is not { } top) return;
            overlays.Close(top);
            e.Handled = true;
        };
    }

    /// <summary>The window behind is blurred on the Mac under the palette and Add project. Here the veil alone does it.</summary>
    private void Show()
    {
        foreach (var gone in shown.Keys.Where(id => !overlays.IsOpen(id)).ToList())
        {
            var (view, before) = shown[gone];
            shown.Remove(gone);
            Children.Remove(view);
            if (shown.Count == 0) before?.Focus(FocusState.Programmatic);
        }
        foreach (var (id, argument) in overlays.Open)
        {
            if (shown.ContainsKey(id) || services.Registry.OverlayOf(id) is not { } spec) continue;
            var before = FocusManager.GetFocusedElement(XamlRoot) as Control;
            var view = Frame(id, spec, argument);
            shown[id] = (view, before);
            Children.Add(view);
        }
        for (var i = 0; i < overlays.Open.Count; i++) if (shown.TryGetValue(overlays.Open[i].Id, out var s)) Canvas.SetZIndex(s.View, i);
    }

    private Grid Frame(string id, OverlaySpec spec, object? argument)
    {
        var content = (FrameworkElement)spec.Create(services, argument);
        var veil = new Border { Background = spec.Frame switch { OverlayFrame.Sheet => Tokens.Brush("SheetScrim"), OverlayFrame.Full => Tokens.Brush("Canvas"), _ => Tokens.Brush("PaletteScrim") } }.Decorative();
        if (spec.Frame != OverlayFrame.Full) veil.Tapped += (_, _) => overlays.Close(id);
        var layer = new Grid { TabFocusNavigation = KeyboardNavigationMode.Cycle, Children = { veil, content } };
        switch (spec.Frame)
        {
            case OverlayFrame.Sheet: content.HorizontalAlignment = HorizontalAlignment.Center; content.VerticalAlignment = VerticalAlignment.Center; break;
            case OverlayFrame.Palette: content.HorizontalAlignment = HorizontalAlignment.Center; content.VerticalAlignment = VerticalAlignment.Top; break;
            case OverlayFrame.Dialog: content.HorizontalAlignment = HorizontalAlignment.Center; content.VerticalAlignment = VerticalAlignment.Center; break;
        }
        void Fit()
        {
            if (spec.Frame == OverlayFrame.Sheet)
            {
                content.Width = Math.Max(0, Math.Min(double.IsNaN(content.MaxWidth) ? 1280 : Math.Min(1280, content.MaxWidth), ActualWidth - 80));
                content.Height = Math.Max(0, Math.Min(960, ActualHeight - 120));
            }
            // A quarter of the window above, unless the box would not fit under it.
            else if (spec.Frame == OverlayFrame.Palette) content.Margin = new Thickness(0, Math.Max(16, Math.Min(Math.Round(ActualHeight * 0.25), ActualHeight - content.ActualHeight - 16)), 0, 0);
        }
        void Resized(object _, SizeChangedEventArgs __) => Fit();
        layer.While(() => { SizeChanged += Resized; content.SizeChanged += Resized; Fit(); }, () => { SizeChanged -= Resized; content.SizeChanged -= Resized; });
        AutomationProperties.SetIsDialog(content, true);
        if (spec.Frame == OverlayFrame.Sheet && !Motion.Reduced) { layer.Opacity = 0; layer.Loaded += (_, _) => Motion.FadeIn(layer); }
        return layer;
    }
}

/// <summary>The toasts, in the bottom right corner (ToastHost).</summary>
public sealed partial class ToastHost : UserControl
{
    public ToastHost(ToastCenter center)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Right;
        VerticalAlignment = VerticalAlignment.Bottom;
        Margin = new Thickness(0, 0, 16, 16);
        var list = new StackPanel { Spacing = 8 };
        if (!Motion.Reduced) list.ChildrenTransitions = [new AddDeleteThemeTransition(), new RepositionThemeTransition()];
        Content = list;
        var cards = new Dictionary<Toast, FrameworkElement>();
        center.Toasts.CollectionChanged += (_, _) =>
        {
            foreach (var gone in cards.Keys.Except(center.Toasts).ToList()) { list.Children.Remove(cards[gone]); cards.Remove(gone); }
            foreach (var t in center.Toasts) if (!cards.ContainsKey(t)) list.Children.Add(cards[t] = Card(center, t));
        };
    }

    private static Border Card(ToastCenter center, Toast toast)
    {
        var title = Kit.Text("", 13, "TextStrong", FontWeights.Medium, wrap: true);
        var words = Kit.Text("", 12, "FgMuted", wrap: true);
        var mark = new ContentPresenter { Width = 16, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 0, 0) };
        StackPanel? details = null;
        if (toast.Details.Count > 0)
        {
            var lines = Kit.Column(2, [.. toast.Details.Select(d => Kit.Text(d, 11, "FgMuted", wrap: true, mono: true))]).Shown(false);
            var toggle = SoftButton.Ghost(toast.ShowDetails, text: "Fg");
            toggle.Does(() =>
            {
                var open = lines.Visibility == Visibility.Collapsed;
                lines.Shown(open);
                ((TextBlock)((StackPanel)toggle.Content).Children[0]).Text = open ? toast.HideDetails : toast.ShowDetails;
            });
            details = Kit.Column(2, toggle.Pad(-6, 0, 0, 0), lines);
        }
        SoftButton Button(ToastAction a, bool primary) => SoftButton.Action(a.Title, () => { a.Run(); center.Close(toast); }, primary, height: 26);
        var buttons = Kit.Row(6, [.. toast.Extra.Select(a => Button(a, false)), toast.Secondary is { } s ? Button(s, false) : null, toast.Action is { } p ? Button(p, true) : null]);
        buttons.HorizontalAlignment = HorizontalAlignment.Right;
        var card = Kit.Box(Kit.Column(8, Kit.Line(8, ("Auto", mark), ("*", Kit.Column(3, title, words, details)),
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
        }
        toast.PropertyChanged += (_, _) => Say();
        Say();
        AutomationProperties.SetLiveSetting(title, toast.Kind == ToastKind.Error ? Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Assertive : Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        return card;
    }
}

/// <summary>"Hold Ctrl+Q or press twice to quit": a capsule at 22 percent of the height, never in the way.</summary>
public sealed partial class QuitHint : UserControl
{
    public QuitHint(QuitGuard guard)
    {
        IsTabStop = false;
        IsHitTestVisible = false;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Top;
        var text = Kit.Text("", 14, "Canvas", FontWeights.Medium).Id("fd.quit.hint");
        AutomationProperties.SetLiveSetting(text, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Assertive);
        Content = new Border { CornerRadius = new CornerRadius(22), Background = Tokens.Brush("Fg", 0.95), Padding = new Thickness(32, 12, 32, 12), Child = text };
        this.While(() => { XamlRoot.Changed += Sized; Fit(); }, () => { });
        void Sized(XamlRoot _, XamlRootChangedEventArgs __) => Fit();
        void Fit() => Margin = new Thickness(0, Math.Round((XamlRoot?.Size.Height ?? 0) * 0.22), 0, 0);
        void Show()
        {
            Fit();
            this.Shown(guard.Hint is not null);
            if (guard.Hint is { } hint) text.Text = hint;
        }
        guard.PropertyChanged += (_, _) => Show();
        Show();
    }
}

/// <summary>The banners above the composer, and the line of a connection that is lost.</summary>
public sealed partial class ThreadBanners : UserControl
{
    public ThreadBanners(AppServices services)
    {
        IsTabStop = false;
        var (model, shell) = (services.Banners, services.Shell);
        var stack = new LimitedStack();
        var line = new ContentPresenter { HorizontalAlignment = HorizontalAlignment.Center };
        Content = Kit.Column(6, line, stack);
        var clock = DispatcherQueue.CreateTimer();
        clock.Tick += (_, _) => model.Refresh();
        var late = DispatcherQueue.CreateTimer();
        late.Interval = TimeSpan.FromSeconds(3);
        late.IsRepeating = false;
        late.Tick += (_, _) => line.Content = new StatusCapsule(StatusCapsule.Kind.Progress, Texts.Connection_Reconnecting.Fill(("machine", shell.MachineName)), action: (Texts.Connection_Retry, services.Session.Retry))
            .Tip(shell.Link.Detail).Named(Texts.Connection_ReconnectingLabel.Fill(("machine", shell.MachineName)), "fd.connection.capsule");
        void Link()
        {
            if (shell.Link.Phase == LinkPhase.Connected) { late.Stop(); line.Content = null; }
            else if (line.Content is null && !late.IsRunning) late.Start();
        }
        void Draw()
        {
            stack.Set([.. model.Banners.Select(b => ((FrameworkElement)new ShellBanner(b, a => _ = model.RunAsync(a), () => model.Dismiss(b)), (int)b.priority))]);
            if (model.Clock == TimeSpan.Zero) { clock.Stop(); return; }
            clock.Interval = model.Clock;
            clock.Start();
        }
        shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.Link)) Link(); };
        model.Changed += Draw;
        Link();
        Draw();
    }
}
