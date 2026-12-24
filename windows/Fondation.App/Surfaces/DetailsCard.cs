using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace Fondation.App.Surfaces;

/// <summary>The button of the card, at the right of the title of a thread.</summary>
internal sealed partial class DetailsButton : UserControl
{
    public DetailsButton(AppServices services, DetailsModel model)
    {
        IsTabStop = false;
        var button = SoftButton.OfIcon(AppIcon.ThreadDetails, services.Keys.WithHint(Texts.Thread_Details, "threadPanel.toggle"), model.Toggle).Named(Texts.Thread_Details, "fd.details.toggle");
        Content = button;
        void Draw()
        {
            button.Background = model.Shown ? Tokens.Brush("FgActive") : Tokens.Clear;
            button.State(model.Shown ? Texts.Question_Selected : "");
        }
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
    }

    /// <summary>Where the card hangs while the panel is open.</summary>
    public static FrameworkElement? Current { get; private set; }

    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        Current = this;
    }
}

/// <summary>
/// Where the card stands: at the top right of the conversation, or under its button while the right panel is open
/// (EnvCardPeek). There a click beside it and Escape close it, unless it is pinned.
/// </summary>
internal sealed partial class DetailsHost : Grid
{
    private const double Edge = 12, Under = 7;
    private readonly DetailsModel model;
    private readonly DetailsCard card;
    private readonly Grid place;
    private readonly SoftButton pin;
    private readonly Border veil = new() { Background = Tokens.Clear };
    private bool shown;

    public DetailsHost(AppServices services, DetailsModel model)
    {
        this.model = model;
        card = new DetailsCard(services, model);
        pin = new SoftButton { Width = 22, Height = 22, CornerRadius = new CornerRadius(11), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, -8, -8, 0) }
            .Colors(null, "Fg06", "Border").Does(model.Pin);
        place = new Grid { HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Children = { card, pin }, RenderTransform = new TranslateTransform() };
        veil.Tapped += (_, _) => model.Close();
        Children.Add(veil);
        Children.Add(place);
        KeyEventHandler escape = (_, e) =>
        {
            if (e.Key != VirtualKey.Escape || !model.Peeking || services.Shell.Overlays.Top is not null || VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot).Any(p => p.Child is not ToolTip)) return;
            model.Close();
            e.Handled = true;
        };
        UIElement? root = null;
        SizeChanged += (_, _) => Place();
        this.While(() => { model.Changed += Draw; root = XamlRoot.Content; root.AddHandler(PreviewKeyDownEvent, escape, false); Draw(); }, () => { model.Changed -= Draw; root?.RemoveHandler(PreviewKeyDownEvent, escape); });
    }

    private void Draw()
    {
        veil.Shown(model.Peeking && !model.Pinned);
        pin.Shown(model.Peeking);
        pin.Content = Kit.Icon(AppIcon.Pin, 11, model.Pinned ? "Accent" : "FgMuted").With(i => i.IconVariant = model.Pinned ? FluentIcons.Common.IconVariant.Filled : FluentIcons.Common.IconVariant.Regular);
        pin.Background = Glass.Brush();
        pin.Tip(model.Pinned ? Texts.Details_UnpinTip : Texts.Details_PinTip).Named(model.Pinned ? Texts.Details_Unpin : Texts.Details_Pin, "fd.envcard.pin");
        place.Shown(model.Shown);
        Place();
        if (model.Shown == shown) return;
        shown = model.Shown;
        if (!shown || Motion.Reduced) return;
        Motion.FadeIn(place);
        if (model.Peeking) Motion.To(place.RenderTransform, "Y", 0, TimeSpan.FromMilliseconds(160), -4);
    }

    private void Place()
    {
        if (!model.Shown || ActualWidth < 1) return;
        var (top, right) = (52 + Edge, Edge);
        // The menu bar stands over the header: the button says where the header is.
        if (DetailsButton.Current is { IsLoaded: true, ActualWidth: > 0 } button && button.XamlRoot == XamlRoot)
        {
            var corner = button.TransformToVisual(this).TransformPoint(new(button.ActualWidth, button.ActualHeight));
            top = model.Peeking ? corner.Y + Under : corner.Y + (52 - button.ActualHeight) / 2 + Edge;
            if (model.Peeking) right = Math.Max(8, ActualWidth - corner.X);
        }
        place.Margin = new Thickness(0, top, right, Edge);
        card.MaxHeight = Math.Max(120, ActualHeight - top - Edge);
    }
}

/// <summary>
/// "Thread details" (environmentCard): blocks in sections, each with a handle that moves it; a right click chooses what
/// shows.
/// </summary>
internal sealed partial class DetailsCard : GroupView
{
    private const string Format = "fondation/details-block";
    private readonly AppServices services;
    private readonly DetailsModel model;
    private readonly DetailsBlocks blocks;
    private readonly StackPanel sections = new();
    private string drawn = "";

    public DetailsCard(AppServices services, DetailsModel model)
    {
        (this.services, this.model) = (services, model);
        blocks = new DetailsBlocks(services, model, () => { drawn = ""; Draw(); });
        IsTabStop = false;
        Width = 280;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var scroll = new ScrollViewer { Content = sections, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollMode = ScrollMode.Disabled };
        Content = new Border { CornerRadius = new CornerRadius(16), Background = Tokens.Brush("DetailsCard"), BorderBrush = Tokens.Brush("Hairline"), BorderThickness = new Thickness(1), Child = scroll }.With(b => Motion.Shadow(b, 24));
        this.Named(Texts.Details_Title, "fd.envcard");
        ContextRequested += (_, e) => { e.Handled = true; Choose().ShowAt(this, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Position = e.TryGetPosition(this, out var p) ? p : null }); };
        this.While(() => { model.Changed += Draw; services.Conversation.Agents.Changed += Draw; Draw(); }, () => { model.Changed -= Draw; services.Conversation.Agents.Changed -= Draw; });
        // "Working 4m" goes on by itself.
        Motion.Every(this, TimeSpan.FromSeconds(30), () => { if (model.Agents.Count > 0) Draw(); });
    }

    private void Draw()
    {
        if (!model.Shown) return;
        var all = model.Sections;
        // The rows are made again only when one of them says something else: a menu may be open over them.
        var now = string.Join('|', all.Select(s => string.Join(',', s.Select(b => b.id + ":" + blocks.StateOf(b.id)))));
        if (now == drawn) return;
        drawn = now;
        sections.Children.Clear();
        if (all.Count == 0)
        {
            sections.Children.Add(Kit.Text(Texts.Details_Empty, 12, "FgMuted", wrap: true).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.Margin = new Thickness(12); }).Id("fd.envcard.empty"));
            return;
        }
        for (var i = 0; i < all.Count; i++)
        {
            if (i > 0) sections.Children.Add(Kit.Rule("Border"));
            sections.Children.Add(Kit.Column(0, [.. all[i].Select(Block)]).With(c => c.Padding = new Thickness(8, 8, 8, 10)));
        }
    }

    private Grid Block(ThreadDetailsBlock b)
    {
        var name = Texts.Details_Move.Fill(("block", b.label));
        var grip = new SoftButton
        {
            Width = 10, Height = 32, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(-8, 0, 0, 0), Opacity = 0, CanDrag = true, Content = Kit.Icon(AppIcon.Grip, 10),
        }.Tip(name).Named(name, "fd.envcard.move." + b.id);
        grip.Click += (_, _) => new MenuFlyout { Items = { TerminalSurface.Item(Texts.Details_MoveUp, () => model.Move(b.id, -1)), TerminalSurface.Item(Texts.Details_MoveDown, () => model.Move(b.id, 1)) } }.ShowAt(grip);
        grip.DragStarting += (_, e) => { e.Data.SetData(Format, b.id); e.Data.RequestedOperation = DataPackageOperation.Move; };
        grip.GotFocus += (_, _) => grip.Opacity = 1;
        grip.LostFocus += (_, _) => grip.Opacity = 0;
        var block = new Grid { Background = Tokens.Clear, AllowDrop = true, Children = { blocks.Of(b.id), grip } };
        block.PointerEntered += (_, _) => grip.Opacity = 1;
        block.PointerExited += (_, _) => grip.Opacity = grip.FocusState == FocusState.Unfocused ? 0 : 1;
        block.DragOver += (_, e) =>
        {
            if (!e.DataView.Contains(Format)) return;
            e.AcceptedOperation = DataPackageOperation.Move;
            e.DragUIOverride.IsCaptionVisible = false;
            e.Handled = true;
        };
        block.Drop += async (_, e) =>
        {
            if (!e.DataView.Contains(Format)) return;
            e.Handled = true;
            if (await e.DataView.GetDataAsync(Format) is string id) model.Drop(id, b.id);
        };
        return block;
    }

    /// <summary>"Show in thread details".</summary>
    private MenuFlyout Choose()
    {
        var menu = new MenuFlyout { Items = { new MenuFlyoutItem { Text = Texts.Details_Show, IsEnabled = false } } };
        foreach (var i in model.Items)
        {
            var item = new ToggleMenuFlyoutItem { Text = i.label, IsChecked = i.visible };
            item.Click += (_, _) => model.ToggleItem(i.id);
            menu.Items.Add(item);
        }
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(TerminalSurface.Item(Texts.Details_Reset, model.Reset));
        return menu;
    }
}
