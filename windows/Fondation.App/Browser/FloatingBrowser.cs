using Fondation.App.Browser;
using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.BrowserViews;

/// <summary>What the parts of the browser share.</summary>
internal static class BrowserParts
{
    public static PortForwards Forwards { get; } = new();

    /// <summary>Runs once the element is laid out.</summary>
    public static void DispatchLater(this AppServices services, Action run) => services.Post(() => services.Post(run));
}

/// <summary>"Float preview over chat": the page in a small window over the others, 440 by 300 (BrowserPiPPanel, BrowserMiniPlayer).</summary>
internal sealed class FloatingBrowser(AppServices services, WebProfiles profiles, Action<string> openInPanel)
{
    private Window? window;
    private WebPage? page;

    public void Toggle(string url)
    {
        if (window is not null) { window.Close(); return; }
        Show(url);
    }

    public void Close() => window?.Close();

    private void Show(string url)
    {
        var w = window = new Window { Title = Uri.TryCreate(url, UriKind.Absolute, out var u) && u.Host.Length > 0 ? u.Host : url, ExtendsContentIntoTitleBar = true };
        var view = page = new WebPage(services, profiles);
        var popped = false;
        SoftButton Pill(AppIcon icon, string name, string tip, Action run, string id) => SoftButton.OfIcon(icon, tip, run, 24, 13, "Fg").Named(name, "fd.floating." + id);
        SoftButton? pop = null;
        pop = Pill(AppIcon.Restore, Texts.Browser_PopName, Texts.Browser_Pop, () =>
        {
            if (popped) { w.Close(); return; }
            popped = true;
            Place(w, false);
            ((RoleIcon)pop!.Content).Role = AppIcon.CloseTab;
            pop.Tip(Texts.Browser_ClosePop).Named(Texts.Browser_ClosePopName);
        }, "pop");
        var tools = new Border
        {
            CornerRadius = new CornerRadius(15), Padding = new Thickness(3), Margin = new Thickness(8), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Background = Glass.Brush(),
            Child = Kit.Row(2, Pill(AppIcon.ToggleRightPanel, Texts.Browser_OpenPanelName, Texts.Browser_OpenPanel, () => { w.Close(); openInPanel(url); }, "panel"), pop, Pill(AppIcon.Close, Texts.Browser_CloseFloatName, Texts.Browser_CloseFloat, w.Close, "close")),
        };
        var bar = new Border { Height = 32, Padding = new Thickness(12, 0, 0, 0), Child = Kit.Text(w.Title, 12, "TextMuted"), Background = Tokens.Clear };
        var room = new PageRoom(view, tools);
        room.PointerEntered += (_, _) => tools.Opacity = 1;
        room.PointerExited += (_, _) => { if (!tools.Child.IsFocused()) tools.Opacity = 0; };
        tools.GotFocus += (_, _) => tools.Opacity = 1;
        w.Content = Kit.Stack(0, ("Auto", bar), ("*", room)).With(g => g.Background = Tokens.Brush("Canvas")).Named(Texts.Browser_Floating, "fd.floating");
        w.SetTitleBar(bar);
        w.AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "Fondation.ico"));
        services.Theme.Attach(w);
        Place(w, true);
        w.Closed += (_, _) => { view.Close(); if (window == w) (window, page) = (null, null); };
        view.Open(url);
        // The chat keeps the keyboard.
        w.AppWindow.Show(false);
    }

    /// <summary>At the bottom right of the screen and over the others, or a window like another.</summary>
    private static void Place(Window w, bool over)
    {
        if (w.AppWindow.Presenter is OverlappedPresenter p) (p.IsAlwaysOnTop, p.IsMinimizable, p.IsMaximizable) = (over, !over, !over);
        w.AppWindow.IsShownInSwitchers = !over;
        if (!over) { w.Activate(); return; }
        var scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(w)) / 96.0;
        var (width, height) = ((int)(440 * scale), (int)(332 * scale));
        var area = DisplayArea.Primary.WorkArea;
        w.AppWindow.MoveAndResize(new(area.X + area.Width - width - (int)(20 * scale), area.Y + area.Height - height - (int)(20 * scale), width, height));
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(nint window);
}

file static class FocusOf
{
    /// <summary>The keyboard is in it.</summary>
    public static bool IsFocused(this UIElement element)
    {
        if (element.XamlRoot is null) return false;
        for (var at = Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(element.XamlRoot) as DependencyObject; at is not null; at = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(at)) if (at == element) return true;
        return false;
    }
}

/// <summary>A page with its buttons over it. A screen reader finds nothing after a web page, so the buttons are said first.</summary>
internal sealed partial class PageRoom : GroupView
{
    private readonly WebPage page;

    public PageRoom(WebPage page, UIElement tools)
    {
        this.page = page;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        Content = new Grid { Background = Tokens.Clear, Children = { page, tools } };
    }

    protected override IList<Microsoft.UI.Xaml.Automation.Peers.AutomationPeer> Arrange(IList<Microsoft.UI.Xaml.Automation.Peers.AutomationPeer> held) =>
        page.WebPeer is { } web && held.Contains(web) ? [.. held.Where(p => p != web), web] : held;
}

/// <summary>"This website needs you", in the timeline: what the page asks, and who drives it (BrowserInterventionCard).</summary>
internal sealed partial class InterventionRow : UserControl, ITimelineRow
{
    private readonly RowContext context;
    private readonly ServerBrowserModel server;
    private string shown = "?";

    public InterventionRow(RowContext context, ServerBrowserModel server)
    {
        (this.context, this.server) = (context, server);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Update(context.Item);
    }

    public void Update(Core.TimelineEntry item)
    {
        var json = context.Page?.Model.ItemJson(item.Id) ?? "";
        if (json == shown) return;
        shown = json;
        if (Rust.BrowserInterventionCard(json) is not { } c) { Content = null; return; }
        var reasons = new WrapRow(6);
        foreach (var r in c.reasons) reasons.Children.Add(new Border { CornerRadius = new CornerRadius(10), Padding = new Thickness(8, 3, 8, 3), Background = Tokens.Brush("NeedsYou", 0.14), Child = Kit.Text(r, 11, "Fg", FontWeights.Medium) });
        var buttons = c.tabId is not { } tab || context.ReadOnly ? null : Kit.Row(8, SoftButton.Action(Texts.Browser_TakeControl, () => _ = server.ControlAsync(tab, true), prominent: true).Colors("NeedsYou", "Fg06").With(b => { foreach (var t in ((StackPanel)b.Content).Children.OfType<TextBlock>()) t.Foreground = Tokens.Brush("OnNeedsYou"); }).Id("fd.browser.intervention.take"),
            SoftButton.Action(Texts.Browser_HandBack, () => _ = server.ControlAsync(tab, false)).Id("fd.browser.intervention.release"));
        var card = Kit.Box(Kit.Column(10, Kit.Row(8, Kit.Icon(c.isResolved ? AppIcon.ShieldCheck : AppIcon.Shield, 16, c.isResolved ? "FgMuted" : "NeedsYou"), Kit.Text(c.title, 14, "Fg", FontWeights.Medium).Heading(3)),
            c.page is { } page ? Kit.Text(page, 12, "FgMuted") : null, c.reasons.Count == 0 ? null : reasons, buttons), "CardBg", "SurfaceBorder", 12, new Thickness(14));
        if (!c.isResolved) card.BorderBrush = Tokens.Brush("NeedsYou", 0.45);
        Content = card.Named(c.title, "fd.browser.intervention");
    }
}
