using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>
/// The rail at the left of the messages: a mark for each row, a band over those on screen, a card beside the one
/// under the pointer (SharedViews.swift, TimelineMinimapPreview.swift). The core chooses the marks and places them.
/// </summary>
internal sealed partial class Minimap : GroupView
{
    private const double RailWidth = 20;
    private readonly AppServices services;
    private readonly TimelineView timeline;
    private readonly Canvas marks = new() { Width = RailWidth, Background = Tokens.Clear, HorizontalAlignment = HorizontalAlignment.Left };
    private readonly Border band = new() { Width = RailWidth, CornerRadius = new CornerRadius(3), Background = Tokens.Brush("Fg", 0.09), BorderBrush = Tokens.Brush("Fg", 0.22), BorderThickness = new Thickness(1) };
    private readonly SoftButton previous, next;
    private readonly StackPanel rail;
    private readonly Border card;
    private readonly List<Mark> drawn = [];
    private List<MinimapEntry> entries = [];
    private MinimapLayout? layout;
    private int hovered = -1;
    private uint? jumped;
    private double pressedAt = double.NaN;
    private bool scrubbing, waiting, stale = true;

    public Minimap(AppServices services, TimelineView timeline)
    {
        (this.services, this.timeline) = (services, timeline);
        IsTabStop = false;
        previous = Chevron(AppIcon.Collapse, Texts.Minimap_Previous, false);
        next = Chevron(AppIcon.Expand, Texts.Minimap_Next, true);
        rail = Kit.Column(6, previous, marks, next).With(r => { r.VerticalAlignment = VerticalAlignment.Center; r.HorizontalAlignment = HorizontalAlignment.Left; r.Width = RailWidth; });
        card = new Border
        {
            MaxWidth = 340, Padding = new Thickness(12, 7, 12, 7), CornerRadius = new CornerRadius(10), BorderBrush = Tokens.Brush("Hairline"), BorderThickness = new Thickness(1), Background = Tokens.Brush("Popover"),
            HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top, IsHitTestVisible = false, Opacity = 0,
        }.With(b => Motion.Shadow(b, 24)).Decorative();
        Content = new Grid { Children = { rail, card } };
        this.Named(Texts.Minimap_Name, "fd.thread.minimap");
        AutomationProperties.SetLandmarkType(this, AutomationLandmarkType.Navigation);
        marks.PointerMoved += Moved;
        marks.PointerPressed += (_, e) => { pressedAt = e.GetCurrentPoint(marks).Position.Y; marks.CapturePointer(e.Pointer); };
        marks.PointerReleased += Released;
        marks.PointerExited += (_, _) => { if (double.IsNaN(pressedAt)) Hover(-1); };
        marks.PointerCaptureLost += (_, _) => (pressedAt, scrubbing) = (double.NaN, false);
        services.Shell.Thread.Updated += () => { stale = true; Later(); };
        services.Shell.ThreadChanged += (_, _) => jumped = null;
        timeline.ViewMoved += Later;
        SizeChanged += (_, _) => Later();
    }

    /// <summary>There is room at the left of the column.</summary>
    public bool Fits { get; set { field = value; Later(); } }

    public double BottomInset { get; set { field = value; rail.Margin = new Thickness(0, 0, 0, value); Later(); } }

    private SoftButton Chevron(AppIcon icon, string words, bool forward) => SoftButton.OfIcon(icon, words, () =>
    {
        if (Rust.MinimapStep(entries, forward, layout?.visible, jumped) is { } to) Go(to, true);
    }, 16, 10, "TextDim").With(b => b.HorizontalAlignment = HorizontalAlignment.Center);

    /// <summary>Once for all that changed since the last frame.</summary>
    private void Later()
    {
        if (waiting) return;
        waiting = true;
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () => { waiting = false; Draw(); });
    }

    private void Draw()
    {
        var page = services.Shell.Thread;
        var there = Fits && page.Rows.Count > 2;
        rail.Shown(there);
        if (!there) { Hover(-1); return; }
        if (stale)
        {
            stale = false;
            entries = page.Model.Minimap();
        }
        layout = Rust.MinimapLayout(entries, [.. timeline.VisibleRows], Math.Max(80, ActualHeight - BottomInset - 24));
        var shown = layout.shown;
        marks.Height = Math.Max(1, shown.Count * layout.pitch);
        if (marks.Children.Count == 0) marks.Children.Add(band);
        band.Shown(layout.band is not null);
        if (layout.band is { } b)
        {
            band.Height = b.height;
            Canvas.SetTop(band, b.top);
        }
        while (drawn.Count < shown.Count)
        {
            var mark = new Mark(this);
            drawn.Add(mark);
            marks.Children.Add(mark);
        }
        for (var i = 0; i < drawn.Count; i++)
        {
            drawn[i].Shown(i < shown.Count);
            if (i >= shown.Count) continue;
            var at = shown[i];
            drawn[i].Show(entries[(int)at], at, i == hovered, layout.visible is { } v && at >= v.first && at <= v.last, layout.pitch);
            Canvas.SetTop(drawn[i], i * layout.pitch);
        }
        previous.IsEnabled = next.IsEnabled = layout.canStep;
    }

    private void Go(uint at, bool smooth)
    {
        jumped = at;
        _ = services.Shell.Thread.JumpAsync(entries[(int)at].id, top: true, smooth: smooth);
    }

    private int IndexAt(PointerRoutedEventArgs e) => layout is { } l && Rust.MinimapIndex(e.GetCurrentPoint(marks).Position.Y, l.pitch, (uint)l.shown.Count) is { } i ? (int)i : -1;

    private void Moved(object sender, PointerRoutedEventArgs e)
    {
        var at = IndexAt(e);
        if (!double.IsNaN(pressedAt) && Math.Abs(e.GetCurrentPoint(marks).Position.Y - pressedAt) > 3) scrubbing = true;
        if (at == hovered) return;
        Hover(at);
        // Dragged along the rail, each mark on the way is shown, without a movement of its own.
        if (scrubbing && at >= 0) Go(layout!.shown[at], false);
    }

    private void Released(object sender, PointerRoutedEventArgs e)
    {
        var at = IndexAt(e);
        if (!scrubbing && !double.IsNaN(pressedAt) && at >= 0) Go(layout!.shown[at], true);
        (pressedAt, scrubbing) = (double.NaN, false);
        marks.ReleasePointerCapture(e.Pointer);
    }

    private void Hover(int at)
    {
        if (at == hovered) return;
        var before = hovered;
        hovered = at;
        if (at < 0 || layout is null || at >= layout.shown.Count)
        {
            if (before >= 0) Motion.To(card, "Opacity", 0, TimeSpan.FromMilliseconds(Motion.Reduced ? 80 : 140));
            Later();
            return;
        }
        var e = entries[(int)layout.shown[at]];
        var ink = e.kind switch { MinimapKind.Attention => "Claude", MinimapKind.Error => "Removed", MinimapKind.User => "Fg", _ => "FgMuted" };
        card.Child = Kit.Line(6, ("Auto", e.driverKind is { Length: > 0 } driver ? ProviderMark.Of(driver, 13).With(m => { m.Opacity = 0.9; m.VerticalAlignment = VerticalAlignment.Top; }).Pad(0, 4, 0, 0) : null),
            ("*", Kit.Text(e.preview.Length > 0 ? e.preview : Texts.Minimap_Untitled, 15, ink, wrap: true).With(t => { t.MaxLines = 2; t.TextTrimming = TextTrimming.CharacterEllipsis; })));
        card.Measure(new Windows.Foundation.Size(340, 200));
        var y = marks.TransformToVisual((UIElement)Content).TransformPoint(new(0, (at + 0.5) * layout.pitch)).Y - card.DesiredSize.Height / 2;
        card.Margin = new Thickness(RailWidth + 10, Math.Max(0, y), 0, 0);
        if (before < 0) Motion.To(card, "Opacity", 1, TimeSpan.FromMilliseconds(Motion.Reduced ? 80 : 160));
        Draw();
    }

    /// <summary>One mark. A screen reader finds it by the words of its row, and can go there.</summary>
    private sealed partial class Mark : UserControl
    {
        private readonly Minimap owner;
        private readonly Border tick = new() { HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Center };
        private uint at;

        public Mark(Minimap owner)
        {
            this.owner = owner;
            (IsTabStop, IsHitTestVisible, Width) = (false, false, RailWidth);
            Content = tick;
            AutomationProperties.SetHelpText(this, Texts.Minimap_Hint);
        }

        public void Show(MinimapEntry e, uint index, bool hover, bool inBand, double pitch)
        {
            at = index;
            Height = pitch;
            var strong = e.kind is MinimapKind.User or MinimapKind.Attention or MinimapKind.Error;
            var width = strong ? 12.0 : e.kind == MinimapKind.Work ? 5 : 8;
            tick.Width = hover ? Math.Min(RailWidth, width + 8) : width;
            tick.Height = hover ? Math.Min(3, pitch * 0.7) : Math.Min(2.5, pitch * 0.6);
            tick.CornerRadius = new CornerRadius(tick.Height / 2);
            tick.Background = e.kind switch
            {
                MinimapKind.Attention => Tokens.Brush("Claude"), MinimapKind.Error => Tokens.Brush("DiffRed"), MinimapKind.User => Tokens.Brush("Fg", hover ? 1 : inBand ? 0.85 : 0.40),
                _ => Tokens.Brush("Fg", hover ? 0.80 : inBand ? 0.45 : 0.18),
            };
            AutomationProperties.SetName(this, e.accessibilityLabel);
        }

        protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

        private sealed partial class Peer(Mark mark) : FrameworkElementAutomationPeer(mark), IInvokeProvider
        {
            protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Hyperlink;
            protected override object GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.Invoke ? this : base.GetPatternCore(pattern);
            public void Invoke() => mark.owner.Go(mark.at, true);
        }
    }
}
