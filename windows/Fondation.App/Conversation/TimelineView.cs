using System.ComponentModel;
using Fondation.App.Controls;
using Fondation.App.Markdown;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.Conversation;

/// <summary>
/// The timeline of a thread: what stands over the rows, the rows, the live row, and the room of the composer
/// that floats over the end (FondationMacApp.swift, swiftUITimeline). It opens at its end and follows it until
/// the reader scrolls up; the rule is the core's (<c>timeline_follow</c>).
/// </summary>
internal sealed partial class TimelineView : UserControl
{
    /// <summary>The reader is away from the end past this distance: "Scroll to end".</summary>
    private const double AwayFrom = 60;
    /// <summary>After the last move of the reader, for this long, a scroll is still theirs.</summary>
    private const long HandsOnMs = 260;
    private const long TopMs = 500;

    /// <summary>The offset may still move by itself this long after the content changed.</summary>
    private const long StillMs = 400;

    private readonly AppServices services;
    private readonly ThreadPageViewModel page;
    private readonly RowsLayout layout;
    private readonly ScrollViewer scroller;
    private readonly ItemsRepeater list;
    private readonly StackPanel column;
    private readonly Border room = new();
    private readonly SoftButton earlier;
    private readonly ContentPresenter live = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch }, failed = new();
    private readonly SelectionHub selection;
    private readonly bool readOnly;
    private readonly TimelinePerf? perf;
    private ScrollGeometry geometry = new(0, 0, 0);
    private string? shownWorking;
    private bool following = true, settling, holding;
    private long touched = -HandsOnMs, stirred;
    private double slack;
    private (string Row, bool Top, int Left)? jump;
    private (string Row, long At)? top;

    public TimelineView(AppServices services, ThreadPageViewModel page, bool readOnly = false)
    {
        (this.services, this.page, this.readOnly) = (services, page, readOnly);
        IsTabStop = false;
        layout = new RowsLayout { Gap = readOnly || page.Side ? 14 : 18 };
        list = new ItemsRepeater { ItemsSource = page.Rows, ItemTemplate = new RowFactory(services, page, readOnly), Layout = layout, VerticalCacheLength = 1 }
            .Named(Texts.Thread_Messages, readOnly ? "fd.agents.timeline" : page.Side ? "fd.side.timeline" : "fd.thread.timeline");
        earlier = new SoftButton
        {
            HoverFill = Tokens.Clear, HorizontalAlignment = HorizontalAlignment.Stretch, Content = Kit.Text(Texts.Timeline_LoadEarlier, 12, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center),
            MinHeight = 24, Margin = new Thickness(0, 0, 0, 18), HorizontalContentAlignment = HorizontalAlignment.Center,
        }.Does(() => _ = page.LoadEarlierAsync()).Named(Texts.Timeline_LoadEarlier, "fd.thread.earlier");
        FrameworkElement? head = page.Side ? new Surfaces.SideChatOrigin(services) : readOnly ? null : new ThreadHead(services);
        column = Kit.Column(0, earlier, head, list, live, room).With(c => { c.VerticalAlignment = VerticalAlignment.Bottom; c.Margin = new Thickness(4, 16, 4, 16); });
        // The outer grid fills the width: a scroll viewer misplaces a content with a width of its own.
        var content = new Grid { Children = { column }, Background = Tokens.Clear };
        scroller = new ScrollViewer
        {
            HorizontalScrollMode = ScrollMode.Disabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Content = content,
            IsTabStop = true, UseSystemFocusVisuals = false, VerticalAnchorRatio = 1,
        }.Id(page.Side ? "fd.side.scroll" : "fd.thread.scroll");
        Content = new Grid { Children = { scroller, failed.With(f => f.HorizontalAlignment = HorizontalAlignment.Center).Pad(24, 160, 24, 0) } };
        selection = new SelectionHub(content, scroller, services.Conversation.Select, text => services.Copy(text, ""));

        scroller.ViewChanged += (_, _) => Moved();
        scroller.SizeChanged += (_, _) =>
        {
            content.MinHeight = scroller.ActualHeight;
            layout.Viewport = scroller.ActualHeight;
            Settle();
        };
        column.SizeChanged += (_, _) => Settle();
        scroller.AddHandler(PointerWheelChangedEvent, new PointerEventHandler((_, _) => Hand()), true);
        scroller.DirectManipulationStarted += (_, _) => holding = true;
        scroller.DirectManipulationCompleted += (_, _) => { holding = false; Hand(); };
        scroller.AddHandler(KeyDownEvent, new KeyEventHandler(Keys), true);
        scroller.Loaded += (_, _) => FindBar();

        if (TimelinePerf.Thread is not null && !readOnly && !page.Side) perf = new TimelinePerf(services, page, this, scroller);
        this.While(Follow, Leave);
        page.JumpAsked += Jump;
        page.EndAsked += () => GoToEnd(false);
        page.Rows.CollectionChanged += (_, e) => { if (e.Action == System.Collections.Specialized.NotifyCollectionChangedAction.Reset) Start(); };
        page.PropertyChanged += Changed;
        page.Updated += Updated;
        services.Conversation.SelectionCleared += selection.Clear;
        Start();
        Updated();
    }

    /// <summary>The reader is above the end: the button "Scroll to end".</summary>
    public bool Away { get; private set; }

    /// <summary>Where the rows are changed: the minimap draws its band.</summary>
    public event Action? ViewMoved;
    public event Action? AwayChanged;

    /// <summary>The height of what floats over the end: the last row stays readable above it.</summary>
    public double BottomInset
    {
        get;
        set
        {
            if (Math.Abs(field - value) < 0.5) return;
            field = value;
            room.Height = value + 12;
            FindBar();
            Settle();
        }
    }

    public double ColumnWidth { set => column.Width = Math.Max(0, value - 8); }
    public double ColumnLeft { set { column.HorizontalAlignment = HorizontalAlignment.Left; column.Margin = new Thickness(value + 4, 16, 0, 16); } }

    /// <summary>The rows between the top of the view and the composer, at least 6 of them in sight.</summary>
    public IReadOnlyList<string> VisibleRows
    {
        get
        {
            if (page.Rows.Count == 0 || !list.IsLoaded) return [];
            var top = -list.TransformToVisual(scroller).TransformPoint(default).Y;
            var (first, last) = layout.Between(top + 6, top + scroller.ActualHeight - BottomInset - 6);
            var ids = new List<string>();
            for (var i = Math.Max(0, first); i <= last && i < page.Rows.Count; i++) ids.Add(page.Rows[i].Id);
            return ids;
        }
    }

    /// <summary>What the list has made and where it stands, for the measures.</summary>
    public string Facts => $"rows {page.Rows.Count}, made {layout.Made}, offset {scroller.VerticalOffset:0} of {scroller.ScrollableHeight:0}, following {following}";

    private void Follow() => services.Prefs.Changed += Restyle;

    private void Leave() => services.Prefs.Changed -= Restyle;

    /// <summary>The size of the text, the font of the code, the clock: every row is made again.</summary>
    private void Restyle(string key)
    {
        if (key != Clock.Key && !MarkdownView.Settings.Contains(key)) return;
        services.Post(() =>
        {
            list.ItemsSource = null;
            list.ItemTemplate = new RowFactory(services, page, readOnly);
            layout.Forget();
            list.ItemsSource = page.Rows;
        });
    }

    /// <summary>A thread that opens starts at its end, and nothing above is made on the way.</summary>
    private void Start()
    {
        (following, settling, jump, top) = (true, true, null, null);
        layout.FromEnd = true;
        perf?.Opening();
        layout.Forget();
        geometry = new(0, 0, 0);
        scroller.VerticalAnchorRatio = 1;
        selection.Clear();
        SetAway(false);
    }

    private void Changed(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(ThreadPageViewModel.ThreadId)) Start();
        if (e.PropertyName is nameof(ThreadPageViewModel.LoadFailed) or nameof(ThreadPageViewModel.Message)) failed.Content = page.LoadFailed ? Failure() : null;
        if (e.PropertyName == nameof(ThreadPageViewModel.LoadingEarlier)) earlier.IsEnabled = !page.LoadingEarlier;
    }

    /// <summary>"Couldn't load this chat" (ThreadLoadFailedView.swift).</summary>
    private StackPanel Failure() => Kit.Column(12, Kit.Icon(AppIcon.MessageFailed, 28, "TextMuted"),
        Kit.Column(4, Kit.Text(Texts.Thread_LoadFailed, 13, "Text", FontWeights.SemiBold).With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Id("fd.thread.failed"),
            Kit.Text(page.Message, 12, "TextMuted", wrap: true).With(t => { t.TextAlignment = TextAlignment.Center; t.MaxLines = 4; })),
        SoftButton.Action(Texts.Thread_Retry, () => _ = page.RetryAsync(), prominent: true).With(b => b.HorizontalAlignment = HorizontalAlignment.Center)).With(p => p.MaxWidth = 420);

    private void Updated()
    {
        earlier.Shown(page.HasEarlier && page.Rows.Count > 0);
        var w = page.Working;
        // The row is made again when it says something else, not at each step of the reply.
        var now = page.Compacting ? "compacting" : w is null ? null : $"{w.mode} {w.label} {w.detail} {w.indicator} {w.startedAtMs}";
        if (now != shownWorking)
        {
            shownWorking = now;
            live.Content = page.Compacting ? EndRows.Compacting() : w is null ? null : EndRows.Working(w, page.ThreadId ?? "", services);
            live.Margin = new Thickness(0, now is null || page.Rows.Count == 0 ? 0 : 18, 0, 0);
        }
        ViewMoved?.Invoke();
    }

    // Following the end

    internal void Hand() => touched = Environment.TickCount64;

    private bool ByHand => holding || Environment.TickCount64 - touched < HandsOnMs;

    private void Keys(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key is VirtualKey.Up or VirtualKey.PageUp or VirtualKey.Home or VirtualKey.Down or VirtualKey.PageDown or VirtualKey.Space) Hand();
        if (e.Key == VirtualKey.End && FocusManager.GetFocusedElement(XamlRoot) is not TextBox) { GoToEnd(false); e.Handled = true; }
        if (e.Key == VirtualKey.Escape && services.Conversation.Selection.Length > 0) { services.Conversation.ClearSelection(); e.Handled = true; }
    }

    private void Moved()
    {
        // The first moves of a thread that opens are the list's own, until it is at its end.
        if (settling && scroller.ScrollableHeight - scroller.VerticalOffset <= 1 && page.Rows.Count > 0)
        {
            settling = false;
            layout.FromEnd = false;
            list.InvalidateMeasure();
            perf?.Settled();
            if (!readOnly && !page.Side && page.ThreadId is { } id) _ = services.Conversation.Place?.RestoreAsync(id);
        }
        Decide();
        if (scroller.VerticalOffset < 0.5 && !settling && !following && jump is null && page.Rows.Count > 0) top = (page.Rows[0].Id, Environment.TickCount64);
        ViewMoved?.Invoke();
    }

    /// <summary>
    /// The reader came to the top a moment ago: the first rows, made only now, are higher than their guess, and the view
    /// would slide down with the row it holds. Not when older rows came above, nor once the reader moved again.
    /// </summary>
    private bool AtTop => top is { } t && Environment.TickCount64 - t.At < TopMs && touched <= t.At && !following && page.Rows.Count > 0 && page.Rows[0].Id == t.Row;

    private void Decide()
    {
        var next = new ScrollGeometry(Math.Round(scroller.VerticalOffset), Math.Round(scroller.ExtentHeight), Math.Round(scroller.ViewportHeight));
        // A move up by more than the content changed is the reader's too: a screen reader scrolls this way. The offset
        // may follow the content a few layouts later.
        var now = Environment.TickCount64;
        var change = Math.Abs(next.height - geometry.height) + Math.Abs(next.container - geometry.container);
        if (now - stirred > StillMs) slack = 0;
        if (change > 0) (stirred, slack) = (now, slack + change);
        var asked = !settling && geometry.offset - next.offset > slack + 2;
        var step = Rust.TimelineFollow(following, geometry, next, ByHand || asked);
        geometry = next;
        if (following != step.follow)
        {
            following = step.follow;
            // At the end the view hangs from its bottom, else from the first row on screen. Never exactly 0: at the
            // top the scroll viewer would then stay there when older turns come above.
            scroller.VerticalAnchorRatio = following ? 1 : 0.02;
        }
        if (step.repin && jump is null) ToEnd();
        SetAway(next.height - next.container - next.offset > AwayFrom);
        if (!settling && !readOnly && !page.Side) Remember();
    }

    private void Remember()
    {
        var top = -list.TransformToVisual(scroller).TransformPoint(default).Y;
        var (first, _) = layout.Between(top, top + 1);
        if (first >= 0 && first < page.Rows.Count) services.Conversation.Place?.Note(page.Rows[first], Math.Max(0, top - layout.PlaceOf(first).Top), following);
    }

    /// <summary>The content or the view has another height.</summary>
    private void Settle()
    {
        if (scroller.ActualHeight == 0) return;
        // First whether the reader went up: the rows made on the way change the height too.
        Decide();
        if (jump is not null) Land();
        else if (following || settling) ToEnd();
        else if (AtTop && scroller.VerticalOffset > 0.5) scroller.ChangeView(null, 0, null, true);
        ViewMoved?.Invoke();
    }

    private void ToEnd() => scroller.ChangeView(null, scroller.ExtentHeight, null, true);

    public void GoToEnd(bool smooth)
    {
        jump = null;
        following = true;
        scroller.VerticalAnchorRatio = 1;
        touched = -HandsOnMs;
        if (smooth && !Motion.Reduced && scroller.ScrollableHeight - scroller.VerticalOffset < 3 * scroller.ViewportHeight) scroller.ChangeView(null, scroller.ScrollableHeight, null, false);
        else ToEnd();
    }

    private void SetAway(bool away)
    {
        if (away == Away) return;
        Away = away;
        AwayChanged?.Invoke();
    }

    // Jumps

    /// <summary>
    /// Brings a row to the top (8 above it) or to the middle of what is above the composer. The place of a row that
    /// was never made is a guess: the jump lands again until it is right.
    /// </summary>
    private void Jump(string id, bool top, bool smooth)
    {
        var index = IndexOf(id);
        if (index < 0) return;
        following = false;
        settling = false;
        layout.FromEnd = false;
        scroller.VerticalAnchorRatio = 0.02;
        touched = -HandsOnMs;
        jump = (id, top, 8);
        var to = Target(index, top);
        // A long way is not scrolled through: every row on it would be made.
        if (smooth && !Motion.Reduced && Math.Abs(to - scroller.VerticalOffset) < 2 * scroller.ViewportHeight)
        {
            jump = null;
            scroller.ChangeView(null, to, null, false);
            return;
        }
        scroller.ChangeView(null, to, null, true);
        Land();
    }

    private void Land()
    {
        if (jump is not { } j) return;
        var index = IndexOf(j.Row);
        var to = index < 0 ? -1 : Target(index, j.Top);
        if (index < 0 || j.Left == 0 || ByHand) { jump = null; return; }
        jump = j with { Left = j.Left - 1 };
        if (Math.Abs(to - scroller.VerticalOffset) > 0.5) scroller.ChangeView(null, to, null, true);
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, Land);
    }

    private int IndexOf(string id)
    {
        for (var i = 0; i < page.Rows.Count; i++) if (page.Rows[i].Id == id) return i;
        return -1;
    }

    private double Target(int index, bool top)
    {
        var (y, height) = layout.PlaceOf(index);
        y += list.TransformToVisual((UIElement)scroller.Content).TransformPoint(default).Y;
        var room = scroller.ViewportHeight - BottomInset;
        return Math.Clamp(top || height > room ? y - 8 : y - (room - height) / 2, 0, Math.Max(0, scroller.ScrollableHeight));
    }

    /// <summary>The scroll bar ends above the composer.</summary>
    private void FindBar()
    {
        if (Part(scroller, "VerticalScrollBar") is ScrollBar bar) bar.Margin = new Thickness(0, 0, 0, BottomInset);
    }

    private static DependencyObject? Part(DependencyObject at, string name)
    {
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(at); i++)
        {
            var child = VisualTreeHelper.GetChild(at, i);
            if (child is ItemsRepeater) continue;
            if (child is FrameworkElement f && f.Name == name) return child;
            if (Part(child, name) is { } found) return found;
        }
        return null;
    }
}
