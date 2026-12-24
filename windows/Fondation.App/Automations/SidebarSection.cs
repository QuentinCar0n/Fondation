using Fondation.App.Automations;
using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;

namespace Fondation.App.AutomationViews;

/// <summary>"Automations" of the sidebar, above the bots: a row for each, and "+" for the templates (AutomationsSidebarSection).</summary>
internal sealed partial class SidebarSection : GroupView
{
    private readonly AppServices services;
    private readonly AutomationsModel model;
    private readonly StackPanel rows = new();
    private readonly TextBlock stopped = Kit.Text(Texts.Automation_Stopped, 11, "DiffRed", FontWeights.Medium).Tip(Texts.Automation_StoppedTip);
    private string? drawn;
    private CancellationTokenSource? follow;

    public SidebarSection(AppServices services, AutomationsModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var add = SoftButton.OfIcon(AppIcon.Add, Texts.Automation_New, () => services.Shell.Overlays.Show(TemplateGallery.Id), 18, 12, "TextMuted").Id("fd.automations.new");
        var head = Kit.Line(6, ("*", Kit.Text(Texts.Automation_Title, 12, "TextMuted", FontWeights.Medium).Heading(2)), ("Auto", stopped), ("Auto", add)).With(g => { g.MinHeight = 26; g.Padding = new Thickness(18, 0, 14, 0); });
        Content = Kit.Column(0, head, rows).Pad(0, 0, 0, 6);
        this.Named(Texts.Automation_Title, "fd.automations");
        void Page(object? _, System.ComponentModel.PropertyChangedEventArgs e) { if (e.PropertyName is nameof(ShellViewModel.Page) or nameof(ShellViewModel.PageArgument)) Draw(); }
        this.While(() =>
        {
            model.Changed += Draw;
            services.Shell.PropertyChanged += Page;
            _ = model.FollowAsync((follow = new()).Token);
            Draw();
        }, () =>
        {
            model.Changed -= Draw;
            services.Shell.PropertyChanged -= Page;
            follow?.Cancel();
        });
        Draw();
    }

    private void Draw()
    {
        this.Shown(model.Shown);
        stopped.Shown(model.View.stopped);
        var active = services.Shell.Page == PageIds.Automation ? services.Shell.PageArgument : null;
        var state = active + "|" + string.Join('|', model.View.automations.Select(a => (a.id, a.name, a.glyph, a.enabled, a.running, a.needsReview, model.Pill(a), string.Join(',', a.tint))));
        if (state == drawn) return;
        drawn = state;
        rows.Children.Clear();
        foreach (var a in model.View.automations) rows.Children.Add(Row(a, a.id == active));
    }

    private SoftButton Row(Automation a, bool active)
    {
        var pill = model.Pill(a);
        FrameworkElement mark = a.needsReview > 0 ? Pieces.ReviewBadge(a.needsReview)
            : a.running ? Pieces.Ring(12).Tip(Texts.Automation_Running)
            : new Ellipse { Width = 7, Height = 7, Fill = Tokens.Brush(a.enabled ? "AutoOk" : "TextDim"), VerticalAlignment = VerticalAlignment.Center }.Tip(a.enabled ? Texts.Automation_On : Texts.Automation_Off);
        var row = SoftButton.OfRow(Kit.Line(8, ("Auto", Pieces.Glyph(a.glyph, a.tint, 18, !a.enabled)),
            ("*", Kit.Text(a.name, 13.5, active ? "Fg" : a.enabled ? "Text" : "TextMuted", active ? FontWeights.Medium : FontWeights.Normal)), ("Auto", mark)), () => services.Shell.ShowPage(PageIds.Automation, a.id), 30);
        row.Padding = new Thickness(8, 0, 10, 0);
        row.Margin = new Thickness(10, 0, 10, 0);
        row.Colors(active ? "FgActive" : null, "Fg04");
        AutomationProperties.SetItemStatus(row, active ? "selected" : "");
        return row.Tip(pill).Named($"{a.name}, {pill}{(a.needsReview > 0 ? ", " + Texts.Automation_ToReview.Fill(("n", a.needsReview)) : "")}", "fd.automation." + a.id);
    }
}

/// <summary>"New automation": the templates (AutomationTemplateGallery).</summary>
internal sealed partial class TemplateGallery : GroupView
{
    public const string Id = "automation.gallery";
    private readonly AppServices services;
    private readonly AutomationsModel model;
    private readonly Grid cards = new() { ColumnSpacing = 10, RowSpacing = 10 };
    private readonly TextBlock error = Kit.Text("", 12, "DiffRed", wrap: true).Shown(false);
    private bool creating;

    public TemplateGallery(AppServices services, AutomationsModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        for (var i = 0; i < 3; i++) cards.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var close = SoftButton.OfIcon(AppIcon.Close, Texts.Automation_Close, Close, 24, 12, "TextMuted").Id("fd.automations.gallery.close");
        AutomationProperties.SetLiveSetting(error, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        var body = Kit.Column(14,
            Kit.Line(8, ("*", Kit.Column(3, Kit.Text(Texts.Automation_New, 17, "Fg", FontWeights.SemiBold).Heading(1), Kit.Text(Texts.Automation_NewDetail, 12.5, "TextMuted", wrap: true))), ("Auto", close.With(c => c.VerticalAlignment = VerticalAlignment.Top))),
            cards, error);
        Content = Kit.Box(new ScrollViewer { Content = body, Padding = new Thickness(22) }, "Canvas", "Border", 12);
        Width = 660;
        Margin = new Thickness(16);
        this.Named(Texts.Automation_New, "fd.automations.gallery");
        this.While(() => { model.Changed += Draw; _ = model.LoadTemplatesAsync(); }, () => model.Changed -= Draw);
        Loaded += (_, _) => close.Focus(FocusState.Programmatic);
        Draw();
    }

    private void Close() => services.Shell.Overlays.Close(Id);

    private void Draw()
    {
        cards.Children.Clear();
        cards.RowDefinitions.Clear();
        var list = model.Templates;
        for (var i = 0; i < list.Count; i++)
        {
            if (i % 3 == 0) cards.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var card = Card(list[i]);
            Grid.SetColumn(card, i % 3);
            Grid.SetRow(card, i / 3);
            cards.Children.Add(card);
        }
    }

    private SoftButton Card(AutomationTemplate t)
    {
        FrameworkElement? mark = !t.available ? new Border { CornerRadius = new CornerRadius(9), Padding = new Thickness(7, 2, 7, 2), Background = Tokens.Brush("Pill"), VerticalAlignment = VerticalAlignment.Top, Child = Kit.Text(Texts.Automation_Soon, 10.5, "TextMuted", FontWeights.SemiBold) }
            : creating ? Pieces.Ring(16).With(r => r.VerticalAlignment = VerticalAlignment.Top) : null;
        var card = new SoftButton
        {
            MinHeight = 150, Padding = new Thickness(14), CornerRadius = new CornerRadius(12), HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsEnabled = t.available, Opacity = t.available ? 1 : 0.62,
            Content = Kit.Stack(0,
                ("Auto", Kit.Line(8, ("*", Pieces.Glyph(t.glyph, t.tint, 30, !t.available).With(g => g.HorizontalAlignment = HorizontalAlignment.Left)), ("Auto", mark)).Pad(0, 0, 0, 9)),
                ("Auto", Kit.Text(t.name, 13, "Fg", FontWeights.SemiBold, wrap: true)),
                ("*", Kit.Text(t.summary, 11.5, "TextMuted", wrap: true).With(x => { x.LineHeight = 17; x.VerticalAlignment = VerticalAlignment.Top; }).Pad(0, 4, 0, 9)),
                ("Auto", Kit.Text(t.meta, 10.5, "TextDim", wrap: true))),
        }.Colors("CardBg", "Fg04", "Hairline").Does(() => _ = CreateAsync(t));
        if (t.available)
        {
            card.PointerEntered += (_, _) => card.BorderBrush = Tokens.Brush("AutoPink", 0.6);
            card.PointerExited += (_, _) => card.BorderBrush = Tokens.Brush("Hairline");
        }
        var tip = (t.available ? Texts.Automation_CreateTip : Texts.Automation_SoonTip).Fill(("name", t.name));
        AutomationProperties.SetHelpText(card, t.summary);
        return card.Tip(tip).Named(tip, "fd.automations.template." + t.id);
    }

    private async Task CreateAsync(AutomationTemplate t)
    {
        if (creating) return;
        creating = true;
        Draw();
        var (id, why) = await model.CreateAsync(t.id);
        creating = false;
        error.Text = why;
        error.Shown(why.Length > 0);
        Draw();
        if (id is null) return;
        Close();
        services.Shell.ShowPage(PageIds.Automation, id);
    }
}
