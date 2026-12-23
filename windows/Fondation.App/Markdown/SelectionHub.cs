using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using VirtualKey = Windows.System.VirtualKey;
using Windows.UI.Core;

namespace Fondation.App.Markdown;

/// <summary>
/// The selection of text over several blocks and several messages. A block selects by itself; when the pointer
/// leaves it with the button down, the blocks between are marked too, and Ctrl+C copies them together. One
/// selection in the whole list.
/// </summary>
internal sealed class SelectionHub
{
    /// <summary>Held this near an edge, the pointer scrolls the list.</summary>
    private const double Edge = 28;
    private readonly FrameworkElement area;
    private readonly ScrollViewer scroller;
    private readonly Action<string, string?> changed;
    private readonly Func<string, bool> copy;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer scroll;
    private SelectableText? from;
    private int fromIndex;
    private bool pressed;
    private Point pointer;
    private List<(SelectableText Block, int From, int To)> parts = [];

    /// <param name="area">What holds the blocks, inside the scroller.</param>
    /// <param name="scroller">What scrolls them.</param>
    /// <param name="changed">The selected text and the message it began in; "" when it is gone.</param>
    /// <param name="copy">Puts a text on the clipboard.</param>
    public SelectionHub(FrameworkElement area, ScrollViewer scroller, Action<string, string?> changed, Func<string, bool> copy)
    {
        (this.area, this.scroller, this.changed, this.copy) = (area, scroller, changed, copy);
        scroll = area.DispatcherQueue.CreateTimer();
        scroll.Interval = TimeSpan.FromMilliseconds(30);
        scroll.Tick += (_, _) => Roll();
        area.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler(Pressed), true);
        area.AddHandler(UIElement.PointerMovedEvent, new PointerEventHandler(Moved), true);
        area.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, _) => Released()), true);
        area.PreviewKeyDown += Key;
    }

    /// <summary>The selection holds more than one block.</summary>
    public bool Spans => parts.Count > 1;

    public string Text
    {
        get
        {
            if (!Spans) return from?.View.SelectedText ?? "";
            var text = new System.Text.StringBuilder();
            foreach (var (block, start, end) in parts)
            {
                if (text.Length > 0) text.Append(block.Before);
                // The mark of a list goes with its whole line.
                if (start == 0) text.Append(block.Mark);
                text.Append(block.Text, start, end - start);
            }
            return text.ToString();
        }
    }

    public void Clear()
    {
        Unpaint();
        from?.Unselect();
        from = null;
        changed("", null);
    }

    private void Unpaint()
    {
        foreach (var (block, _, _) in parts) block.Paint(0, 0);
        parts = [];
    }

    private static bool Down(VirtualKey key) => InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(CoreVirtualKeyStates.Down);

    private void Pressed(object sender, PointerRoutedEventArgs e)
    {
        var point = e.GetCurrentPoint(area).Properties;
        // The menu of a selection does not lose it.
        if (point.IsRightButtonPressed) return;
        var hit = BlockAt(e.OriginalSource as DependencyObject);
        if (hit is not null && from is not null && Down(VirtualKey.Shift))
        {
            Extend(hit, hit.IndexAt(e.GetCurrentPoint(hit.View).Position));
            Tell();
            return;
        }
        Unpaint();
        if (from is not null && !ReferenceEquals(from, hit)) from.Unselect();
        from = hit;
        // A finger scrolls.
        pressed = hit is not null && point.IsLeftButtonPressed && e.Pointer.PointerDeviceType != PointerDeviceType.Touch;
        if (hit is not null) fromIndex = hit.IndexAt(e.GetCurrentPoint(hit.View).Position);
        else changed("", null);
    }

    private void Moved(object sender, PointerRoutedEventArgs e)
    {
        if (!pressed) return;
        pointer = e.GetCurrentPoint(scroller).Position;
        Reach();
        if (pointer.Y >= Edge && pointer.Y <= scroller.ActualHeight - Edge) scroll.Stop();
        else if (!scroll.IsRunning) scroll.Start();
    }

    private void Released()
    {
        scroll.Stop();
        if (from is null) return;
        pressed = false;
        // After the control has its own selection.
        area.DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, Tell);
    }

    private void Tell() => changed(Text, from?.ItemId);

    private void Roll()
    {
        var past = pointer.Y < Edge ? pointer.Y - Edge : pointer.Y - (scroller.ActualHeight - Edge);
        if (!pressed || Math.Abs(past) < 1) { scroll.Stop(); return; }
        scroller.ChangeView(null, scroller.VerticalOffset + Math.Clamp(past, -60, 60) * 0.5, null, true);
        Reach();
    }

    private void Reach()
    {
        if (from is null || Nearest(pointer) is not { } to) return;
        if (ReferenceEquals(to, from) && parts.Count == 0) return;
        Extend(to, to.IndexAt(scroller.TransformToVisual(to.View).TransformPoint(pointer)));
    }

    private void Extend(SelectableText to, int toIndex)
    {
        var blocks = Blocks();
        int a = blocks.IndexOf(from!), b = blocks.IndexOf(to);
        if (b < 0) return;
        if (a < 0) { Continue(blocks, b, toIndex); return; }
        var next = new List<(SelectableText, int, int)>();
        var down = b > a || (b == a && toIndex >= fromIndex);
        for (var i = Math.Min(a, b); i <= Math.Max(a, b); i++)
        {
            var (start, end) = (0, blocks[i].Text.Length);
            if (i == a) (start, end) = down ? (fromIndex, end) : (start, fromIndex);
            if (i == b) (start, end) = down ? (start, toIndex) : (toIndex, end);
            next.Add((blocks[i], Math.Min(start, end), Math.Max(start, end)));
        }
        Take(next);
    }

    /// <summary>The block the selection began in is not on screen any more: what left with it stays selected.</summary>
    private void Continue(List<SelectableText> blocks, int to, int toIndex)
    {
        var first = blocks.FindIndex(b => parts.Exists(p => ReferenceEquals(p.Block, b)));
        if (first < 0 || first > to) return;
        var kept = parts.Where(p => !blocks.Contains(p.Block)).ToList();
        for (var i = first; i <= to; i++) kept.Add((blocks[i], 0, i == to ? toIndex : blocks[i].Text.Length));
        Take(kept);
    }

    private void Take(List<(SelectableText Block, int From, int To)> next)
    {
        foreach (var (block, _, _) in parts) if (!next.Exists(n => ReferenceEquals(n.Block, block))) block.Paint(0, 0);
        foreach (var (block, start, end) in next)
        {
            if (ReferenceEquals(block, from)) block.Select(start, end);
            else block.Paint(start, end);
        }
        parts = next;
    }

    private void Key(object sender, KeyRoutedEventArgs e)
    {
        if (Spans && e.Key == VirtualKey.C && Down(VirtualKey.Control)) e.Handled = copy(Text);
    }

    private static SelectableText? BlockAt(DependencyObject? at)
    {
        for (; at is not null; at = VisualTreeHelper.GetParent(at)) if (SelectableText.Of(at) is { } block) return block;
        return null;
    }

    /// <summary>The blocks that are made and in place, from the top to the bottom.</summary>
    private List<SelectableText> Blocks()
    {
        var found = new List<(double Top, double Left, SelectableText Block)>();
        void Look(DependencyObject at)
        {
            if (at is UIElement { Visibility: Visibility.Collapsed }) return;
            if (SelectableText.Of(at) is { } block)
            {
                if (block.View.ActualHeight == 0) return;
                var p = block.View.TransformToVisual(area).TransformPoint(default);
                // The list puts a view it does not show far above.
                if (p.Y > -5_000) found.Add((p.Y, p.X, block));
                return;
            }
            for (var i = 0; i < VisualTreeHelper.GetChildrenCount(at); i++) Look(VisualTreeHelper.GetChild(at, i));
        }
        Look(area);
        return [.. found.OrderBy(f => f.Top).ThenBy(f => f.Left).Select(f => f.Block)];
    }

    /// <summary>The block under the point, or the closest one above or below it.</summary>
    private SelectableText? Nearest(Point at)
    {
        SelectableText? best = null;
        var least = double.MaxValue;
        foreach (var block in Blocks())
        {
            var r = block.View.TransformToVisual(scroller).TransformBounds(new Rect(0, 0, block.View.ActualWidth, block.View.ActualHeight));
            var far = at.Y < r.Top ? r.Top - at.Y : at.Y > r.Bottom ? at.Y - r.Bottom : 0;
            if (far < least) (best, least) = (block, far);
        }
        return best;
    }
}
