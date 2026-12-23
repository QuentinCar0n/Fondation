using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Animation;

namespace Fondation.App.Conversation;

/// <summary>The account of the thread does not answer, or answers again: a card at the top right (ProviderStatusBanner).</summary>
internal sealed partial class ProviderBanner : UserControl
{
    private readonly AppServices services;
    private readonly ProviderWatch watch;
    private string drawn = "";

    public ProviderBanner(AppServices services)
    {
        (this.services, watch) = (services, services.Conversation.Providers);
        IsTabStop = false;
        (HorizontalAlignment, VerticalAlignment, Margin) = (HorizontalAlignment.Right, VerticalAlignment.Top, new Thickness(0, 12, 16, 0));
        Transitions = Motion.Reduced ? [] : [new EntranceThemeTransition { FromVerticalOffset = -16, FromHorizontalOffset = 0 }];
        watch.Changed += Draw;
        services.Facts.Changed += Draw;
        Draw();
    }

    private void Draw()
    {
        var (down, ready) = (watch.Down, watch.ShowsReady ? watch.Ready : null);
        var now = $"{down?.Id}{down?.Signature} {ready?.Id} {watch.Refreshing}";
        if (now == drawn) return;
        drawn = now;
        this.Shown(down is not null || ready is not null);
        Content = down is not null ? Down(down) : ready is not null ? Ready(ready) : null;
    }

    private static Border Card(ProviderState p, StackPanel words, string close, Action shut) => new Border
    {
        Width = 340, Padding = new Thickness(14), CornerRadius = new CornerRadius(14), Background = Glass.Brush(), BorderBrush = Tokens.Brush("Fg", 0.1), BorderThickness = new Thickness(1),
        Child = Kit.Line(12, ("Auto", ProviderMark.Of(p.Driver, 22).With(m => m.VerticalAlignment = VerticalAlignment.Top)), ("*", words),
            ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Provider_Dismiss, shut, 20, 11).Named(close).With(b => b.VerticalAlignment = VerticalAlignment.Top))),
    }.With(b => Motion.Shadow(b, 32)).Id("fd.provider.banner");

    private Border Down(ProviderState p)
    {
        string With(string text) => text.Contains("{label}") ? text.Fill(("label", p.Label)) : text;
        var installed = p.Version is not null;
        void Shut() => watch.Dismiss(p);
        var open = SoftButton.Action(With(installed ? Texts.Provider_Open : Texts.Provider_SetUp), () => services.OpenSettings("providers"), prominent: true, height: 26);
        var refresh = installed ? SoftButton.Action(watch.Refreshing ? Texts.Provider_Refreshing : Texts.Provider_Refresh, () => _ = watch.RefreshAsync(), height: 26, icon: AppIcon.Refresh).Named(With(Texts.Provider_RefreshLabel)) : null;
        if (refresh is not null) refresh.IsEnabled = !watch.Refreshing;
        var later = Rows.Link(Texts.Provider_NotNow, Shut).Named(With(installed ? Texts.Provider_DismissError : Texts.Provider_DismissSetup));
        return Card(p, Kit.Column(10, Kit.Column(3, Kit.Text(With(installed ? Texts.Provider_Unavailable : Texts.Provider_NotSetUp), 13.5, "Fg", FontWeights.SemiBold, wrap: true),
            Kit.Text(installed ? Texts.Provider_UnavailableDetail : Texts.Provider_NotSetUpDetail, 12.5, "FgMuted", wrap: true)), new WrapRow(8).Fill([open, refresh, later])), With(Texts.Provider_CloseNotice), Shut);
    }

    private Border Ready(ProviderState p)
    {
        var clock = DispatcherQueue.CreateTimer();
        (clock.Interval, clock.IsRepeating) = (TimeSpan.FromSeconds(6), false);
        clock.Tick += (_, _) => { if (watch.Ready == p) watch.CloseReady(); };
        clock.Start();
        var title = Kit.Row(5, Kit.Icon(AppIcon.CheckCircle, 13, "Done").With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled), Kit.Text(Texts.Provider_Ready.Fill(("label", p.Label)), 13.5, "Fg", FontWeights.SemiBold));
        return Card(p, Kit.Column(3, title, Kit.Text(p.Version is { } v ? Texts.Provider_ReadyVersion.Fill(("version", v)) : Texts.Provider_ReadyDetail, 12.5, "FgMuted", wrap: true)),
            Texts.Provider_DismissReady.Fill(("label", p.Label)), watch.CloseReady);
    }
}
