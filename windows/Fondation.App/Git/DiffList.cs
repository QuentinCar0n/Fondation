using System.Collections.ObjectModel;
using Fondation.App.Controls;
using Fondation.App.Markdown;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.GitViews;

/// <summary>One row of a diff. Two rows of the same <see cref="Key"/> and state are the same row.</summary>
internal abstract record DiffItem(string Key);

/// <summary>A line, or two that face each other.</summary>
internal sealed record LineItem(string Path, DiffRow Row, bool Split, string Key) : DiffItem(Key);

/// <summary>The line over a block: "@@ -1,3 +1,4 @@", and the button that quotes the block.</summary>
internal sealed record HunkItem(string Path, string Header, string Range, string Text, string Key) : DiffItem(Key);

/// <summary>Anything else: the head of a file, a comment, a note. Its view is kept while its key and state are the same.</summary>
internal sealed record ViewItem(string Key, object? State, Func<FrameworkElement> Make) : DiffItem(Key)
{
    public bool Equals(ViewItem? other) => other is not null && Key == other.Key && Equals(State, other.State);
    public override int GetHashCode() => Key.GetHashCode();
}

/// <summary>How the lines of a list are drawn, and what they do.</summary>
internal sealed class DiffLook
{
    /// <summary>The font of the code: the one of the settings in the panel.</summary>
    public required FontFamily Font { get; init; }
    public double Size { get; init; } = 11.5;
    public double NumberWidth { get; init; } = 34;
    public double Tint { get; init; } = 0.12;

    /// <summary>The panel has a mark on each line that opens a comment.</summary>
    public bool Gutter { get; init; }
    public bool Wrap { get; set; }

    /// <summary>The lines of a card have its two sides.</summary>
    public bool Card { get; init; }

    /// <summary>Enter, a click (or the mark of the gutter) on a line.</summary>
    public required Action<string, DiffCell> Press { get; init; }
    public required Func<string, DiffCell, IReadOnlyList<ActivityMenuItem>> Menu { get; init; }
    public Action<HunkItem>? Quote { get; init; }

    /// <summary>The line a comment is being written on.</summary>
    public Func<string?> Writing { get; init; } = () => null;
}

/// <summary>
/// The rows of a diff, thousands of them: only those on screen have a view, and the views of the lines are used
/// again. A new list changes only the rows that changed.
/// </summary>
internal sealed partial class DiffList : UserControl
{
    private readonly ObservableCollection<DiffItem> items = [];
    private readonly ItemsRepeater repeater;
    private readonly Factory factory;
    private int round;

    public DiffList(DiffLook look, string name, string id, double spacing = 0)
    {
        IsTabStop = false;
        Look = look;
        factory = new Factory(look);
        repeater = new ItemsRepeater { ItemTemplate = factory, ItemsSource = items, Layout = new StackLayout { Spacing = spacing }, VerticalCacheLength = 1.5, TabFocusNavigation = KeyboardNavigationMode.Once, XYFocusKeyboardNavigation = XYFocusKeyboardNavigationMode.Enabled };
        Scroll = new ScrollViewer { Content = repeater, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, IsTabStop = false };
        Content = new NamedGroup(Scroll).Named(name, id);
        SizeChanged += (_, _) => Fit();
    }

    public DiffLook Look { get; }
    public ScrollViewer Scroll { get; }

    /// <summary>The margins of the list.</summary>
    public Thickness Inset { get => repeater.Margin; set => repeater.Margin = value; }

    /// <summary>The characters of the longest line, when the lines keep their width: the list scrolls sideways.</summary>
    public int Longest { get; set { field = value; Fit(); } }

    private void Fit()
    {
        var least = Math.Max(0, ActualWidth - Inset.Left - Inset.Right);
        repeater.Width = Look.Wrap || Longest == 0 ? least : Math.Max(least, Longest * Look.Size * 0.6 * ForgeKit.TextScale + 130 * ForgeKit.TextScale);
        Scroll.HorizontalScrollMode = Look.Wrap || Longest == 0 ? ScrollMode.Disabled : ScrollMode.Auto;
    }

    /// <summary>Makes the rows off the UI thread, then shows what changed. A later call takes over an earlier one.</summary>
    public async Task ShowAsync(Func<IReadOnlyList<DiffItem>> make)
    {
        var mine = ++round;
        var next = await Task.Run(make);
        if (mine == round) Take(next);
    }

    private void Take(IReadOnlyList<DiffItem> next)
    {
        var (head, tail) = (0, 0);
        while (head < items.Count && head < next.Count && items[head].Equals(next[head])) head++;
        while (tail < items.Count - head && tail < next.Count - head && items[^(tail + 1)].Equals(next[^(tail + 1)])) tail++;
        var (gone, come) = (items.Count - head - tail, next.Count - head - tail);
        factory.Keep([.. next.OfType<ViewItem>()]);
        // Most of it is new: at once, not row by row.
        if (gone + come > 400 && head + tail < 50)
        {
            items.Clear();
            head = 0;
            come = next.Count;
            gone = 0;
        }
        for (var i = 0; i < Math.Min(gone, come); i++) if (!items[head + i].Equals(next[head + i])) items[head + i] = next[head + i];
        for (var i = come; i < gone; i++) items.RemoveAt(head + come);
        for (var i = gone; i < come; i++) items.Insert(head + i, next[head + i]);
    }

    /// <summary>Draws the lines again: the wrap, the line being commented.</summary>
    public void Repaint()
    {
        Fit();
        for (var i = 0; i < items.Count; i++) (repeater.TryGetElement(i) as LineView)?.Draw();
    }

    /// <summary>Brings a row to the top.</summary>
    public void GoTo(string key)
    {
        var at = -1;
        for (var i = 0; i < items.Count && at < 0; i++) if (items[i].Key == key) at = i;
        if (at < 0) return;
        var element = repeater.GetOrCreateElement(at);
        repeater.UpdateLayout();
        element.StartBringIntoView(new BringIntoViewOptions { VerticalAlignmentRatio = 0, AnimationDesired = false });
    }

    private sealed partial class Factory(DiffLook look) : IElementFactory
    {
        private readonly Stack<LineView> lines = [];
        private readonly Dictionary<string, (ViewItem Item, FrameworkElement View)> views = [];

        /// <summary>The views of what is not in the list any more go.</summary>
        public void Keep(IReadOnlyList<ViewItem> now)
        {
            var known = now.DistinctBy(v => v.Key).ToDictionary(v => v.Key);
            foreach (var key in views.Keys.Where(k => !known.TryGetValue(k, out var v) || !v.Equals(views[k].Item)).ToList()) views.Remove(key);
        }

        public UIElement GetElement(ElementFactoryGetArgs args)
        {
            switch (args.Data)
            {
                case LineItem l:
                    var line = lines.Count > 0 ? lines.Pop() : new LineView(look);
                    line.Set(l);
                    return line;
                case HunkItem h: return Hunk(h);
                case ViewItem v:
                    if (!views.TryGetValue(v.Key, out var kept) || !kept.Item.Equals(v)) views[v.Key] = kept = (v, v.Make());
                    return kept.View;
                default: return new Border();
            }
        }

        public void RecycleElement(ElementFactoryRecycleArgs args)
        {
            if (args.Element is LineView line) lines.Push(line);
        }

        private Border Hunk(HunkItem h)
        {
            var text = Kit.Text(h.Header, 11, look.Card ? "Working" : "TextDim", mono: true);
            text.FontFamily = look.Font;
            var quote = h.Range.Length == 0 || look.Quote is null ? null : new SoftButton { MinHeight = 18, Padding = new Thickness(4, 0, 4, 0), Content = Kit.Text(h.Range, 10.5, "TextDim", mono: true) }
                .Does(() => look.Quote(h)).Tip(Texts.Code_AddRange.Fill(("range", h.Range))).Named(Texts.Code_AddRangeLabel.Fill(("path", h.Path), ("range", h.Range)));
            return new Border
            {
                MinHeight = 22, Background = Tokens.Brush("Working", 0.08), Padding = new Thickness(10, 1, 10, 1), Child = Kit.Line(8, ("*", text), ("Auto", quote)),
                BorderBrush = Tokens.Brush("CardBorder"), BorderThickness = new Thickness(look.Card ? 1 : 0, 0, look.Card ? 1 : 0, 0),
            };
        }
    }
}

/// <summary>A line of code with its numbers and its sign, or two halves. The view is used again for other lines.</summary>
internal sealed partial class LineView : UserControl
{
    private readonly DiffLook look;
    private readonly Grid grid = new();
    private readonly Half left, right;
    private readonly Border divider = new() { Width = 1, Background = Tokens.Brush("CardBorder") };
    private LineItem? item;

    public LineView(DiffLook look)
    {
        this.look = look;
        IsTabStop = true;
        UseSystemFocusVisuals = true;
        left = new Half(look);
        right = new Half(look);
        for (var i = 0; i < 3; i++) grid.ColumnDefinitions.Add(new ColumnDefinition());
        Grid.SetColumn(divider, 1);
        Grid.SetColumn(right, 2);
        grid.Children.Add(left);
        grid.Children.Add(divider);
        grid.Children.Add(right);
        if (look.Card) { grid.BorderBrush = Tokens.Brush("CardBorder"); grid.BorderThickness = new Thickness(1, 0, 1, 0); }
        Content = grid;
        Tapped += (_, e) =>
        {
            // In the panel only the mark opens a comment: a click on the code does nothing.
            if (At(e.GetPosition(this).X) is not { } cell || (look.Gutter && !InGutter(e.GetPosition(this).X))) return;
            look.Press(item!.Path, cell);
            e.Handled = true;
        };
        KeyDown += (_, e) =>
        {
            if (e.Key is not (VirtualKey.Enter or VirtualKey.Space) || Main is not { } cell) return;
            look.Press(item!.Path, cell);
            e.Handled = true;
        };
        ContextRequested += (_, e) =>
        {
            var pointed = e.TryGetPosition(this, out var at);
            if ((pointed ? At(at.X) : Main) is not { } cell) return;
            Activity.Menu(look.Menu(item!.Path, cell)).ShowAt(this, new Microsoft.UI.Xaml.Controls.Primitives.FlyoutShowOptions { Position = pointed ? at : null });
            e.Handled = true;
        };
    }

    /// <summary>The line a key acts on: the new one, else the old one.</summary>
    private DiffCell? Main => item is null ? null : item.Split ? item.Row.right ?? item.Row.left : item.Row.left;

    private DiffCell? At(double x) => item is null ? null : !item.Split || x < ActualWidth / 2 ? item.Row.left : item.Row.right;

    private bool InGutter(double x) => (item?.Split == true && x >= ActualWidth / 2 ? x - ActualWidth / 2 : x) < 18;

    public void Set(LineItem next)
    {
        item = next;
        Draw();
    }

    public void Draw()
    {
        if (item is null) return;
        var split = item.Split;
        grid.ColumnDefinitions[0].Width = new GridLength(1, GridUnitType.Star);
        grid.ColumnDefinitions[1].Width = GridLength.Auto;
        grid.ColumnDefinitions[2].Width = split ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
        divider.Shown(split);
        right.Shown(split);
        left.Set(item.Row.left, split, true);
        if (split) right.Set(item.Row.right, true, false);
        AutomationProperties.SetName(this, Main is { } m ? $"{Rust.DiffSign(m.kind)} {m.newLine ?? m.oldLine} {m.text}" : "");
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

    private sealed partial class Peer(LineView owner) : FrameworkElementAutomationPeer(owner), IInvokeProvider
    {
        public void Invoke() { if (owner.Main is { } cell) owner.look.Press(owner.item!.Path, cell); }
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.ListItem;
        protected override string GetClassNameCore() => "DiffLine";
        protected override string GetAutomationIdCore() => owner.Main is { } cell ? "fd.diff.line." + cell.key : "";
        protected override object GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.Invoke ? this : base.GetPatternCore(pattern);
        protected override IList<AutomationPeer> GetChildrenCore() => [];
    }

    private sealed partial class Half : Grid
    {
        private readonly DiffLook look;
        private readonly RoleIcon? mark;
        private readonly TextBlock old, now, sign, code;

        public Half(DiffLook look)
        {
            this.look = look;
            MinHeight = look.Gutter ? 20 : 16;
            ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(look.Gutter ? 18 : 0) });
            ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(18) });
            ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            TextBlock Word(int column, string brush)
            {
                var t = new TextBlock { FontFamily = look.Font, FontSize = look.Size, Foreground = Tokens.Brush(brush), VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, look.Gutter ? 2 : 0.5, 0, look.Gutter ? 2 : 0.5) };
                SetColumn(t, column);
                Children.Add(t);
                return t;
            }
            (old, now, sign, code) = (Word(1, "TextDim"), Word(2, "TextDim"), Word(3, "TextDim"), Word(4, "AuFg"));
            foreach (var n in new[] { old, now }) { n.Width = look.NumberWidth * ForgeKit.TextScale; n.TextAlignment = TextAlignment.Right; }
            sign.TextAlignment = TextAlignment.Center;
            code.TextTrimming = TextTrimming.CharacterEllipsis;
            if (!look.Gutter) return;
            mark = Kit.Icon(AppIcon.AddChat, 11, "TextDim").With(i => { i.Opacity = 0.55; i.HorizontalAlignment = HorizontalAlignment.Center; i.VerticalAlignment = VerticalAlignment.Center; });
            var hit = new Border { Background = Tokens.Clear, Child = mark, VerticalAlignment = VerticalAlignment.Top, Height = 20 }.Tip(Texts.Diff_AddComment);
            Children.Add(hit);
        }

        public void Set(DiffCell? cell, bool split, bool isLeft)
        {
            Opacity = 1;
            if (cell is null)
            {
                old.Text = now.Text = sign.Text = code.Text = "";
                Background = look.Gutter ? Tokens.Brush("Pill", 0.35) : null;
                mark?.Shown(false);
                return;
            }
            now.Shown(!split);
            old.Text = split ? $"{(isLeft ? cell.oldLine : cell.newLine)}" : $"{cell.oldLine}";
            now.Text = $"{cell.newLine}";
            sign.Text = Rust.DiffSign(cell.kind);
            var added = cell.kind == DiffLineType.Added;
            var changed = cell.kind != DiffLineType.Context;
            sign.Foreground = !changed || look.Card ? Tokens.Brush("TextDim") : added ? DiffInk.Added : DiffInk.Removed;
            code.Text = cell.text.Length == 0 ? " " : cell.text.Replace("\t", "    ");
            code.TextWrapping = look.Wrap ? TextWrapping.Wrap : TextWrapping.NoWrap;
            Background = changed ? DiffInk.Tint(added, look.Tint) : null;
            if (mark is null) return;
            mark.Shown(true);
            var writing = look.Writing() == cell.key;
            mark.Foreground = Tokens.Brush(writing ? "Working" : "TextDim");
            mark.Opacity = writing ? 1 : 0.55;
        }
    }
}
