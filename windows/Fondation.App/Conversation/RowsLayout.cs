using System.Collections.Specialized;
using Fondation.App.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace Fondation.App.Conversation;

/// <summary>
/// The rows of a conversation one under the other, made only near the screen. The height of each row seen is
/// kept by its id, the others are guessed from their text: the scroll bar hardly moves when they are made, and
/// a jump lands on its row. The scroll viewer holds the rows on screen in place when one above changes.
/// </summary>
internal sealed partial class RowsLayout : VirtualizingLayout
{
    private readonly Dictionary<string, (double Width, double Height)> known = [];
    private double[] tops = [], heights = [];
    private double width = 600, total;
    private int first, last = -1;
    private bool stale = true;

    /// <summary>Between two rows: 18 in a conversation, 14 in the panel of the sub-agents.</summary>
    public double Gap { get; init; } = 18;

    /// <summary>The next layouts show the end, wherever the scroll viewer is: a thread that opens.</summary>
    public bool FromEnd { get; set; }

    /// <summary>The height of what is on screen, for <see cref="FromEnd"/>.</summary>
    public double Viewport { get; set; } = 900;

    /// <summary>Rows made by the last layout, for the measures.</summary>
    public int Made => last - first + 1;

    public void Forget()
    {
        known.Clear();
        stale = true;
    }

    /// <summary>The place of a row: exact once it was on screen, near before.</summary>
    public (double Top, double Height) PlaceOf(int index) => index >= 0 && index < tops.Length ? (tops[index], heights[index]) : default;

    /// <summary>The first and the last row that touch this band.</summary>
    public (int First, int Last) Between(double top, double bottom)
    {
        if (tops.Length == 0) return (0, -1);
        var from = At(top);
        // In the space under a row, the next one is the first.
        if (from < tops.Length - 1 && top >= tops[from] + heights[from]) from++;
        return (from, Math.Max(from, At(Math.Max(top, bottom - 1))));
    }

    protected override void OnItemsChangedCore(VirtualizingLayoutContext context, object source, NotifyCollectionChangedEventArgs args)
    {
        stale = true;
        if (args.Action == NotifyCollectionChangedAction.Reset) known.Clear();
        InvalidateMeasure();
    }

    protected override Size MeasureOverride(VirtualizingLayoutContext context, Size available)
    {
        var count = context.ItemCount;
        var wide = double.IsInfinity(available.Width) ? width : available.Width;
        if (Math.Abs(wide - width) > 0.5) (width, stale) = (wide, true);
        if (stale || heights.Length != count) Guess(context, count);
        if (count == 0) { (first, last, total) = (0, -1, 0); return new Size(width, 0); }

        var view = context.RealizationRect;
        if (FromEnd)
        {
            // From the last row up, until the screen is full: nothing above it is made.
            var filled = 0.0;
            last = count - 1;
            for (first = count - 1; first >= 0; first--)
            {
                filled += Measure(context, first) + Gap;
                if (filled > Viewport * 1.2) break;
            }
            first = Math.Max(0, first);
            Stack();
            return new Size(width, total);
        }
        if (view.Height <= 0 || view.Width < 0) return new Size(width, total);
        first = At(view.Top);
        var y = tops[first];
        last = first - 1;
        for (var i = first; i < count && (y < view.Bottom || i == first); i++)
        {
            var h = Measure(context, i);
            y += h > 0 ? h + Gap : 0;
            last = i;
        }
        Stack();
        return new Size(width, total);
    }

    protected override Size ArrangeOverride(VirtualizingLayoutContext context, Size size)
    {
        for (var i = first; i <= last && i < heights.Length && i < context.ItemCount; i++)
        {
            context.GetOrCreateElementAt(i).Arrange(new Rect(0, tops[i], width, heights[i]));
        }
        return new Size(width, total);
    }

    private double Measure(VirtualizingLayoutContext context, int index)
    {
        var element = context.GetOrCreateElementAt(index);
        element.Measure(new Size(width, double.PositiveInfinity));
        var h = element.DesiredSize.Height;
        known[((ConversationRow)context.GetItemAt(index)).Id] = (width, h);
        return heights[index] = h;
    }

    private void Guess(VirtualizingLayoutContext context, int count)
    {
        heights = new double[count];
        tops = new double[count];
        for (var i = 0; i < count; i++)
        {
            var row = (ConversationRow)context.GetItemAt(i);
            heights[i] = known.TryGetValue(row.Id, out var k) && Math.Abs(k.Width - width) < 0.5 ? k.Height : GuessOf(row, width);
        }
        stale = false;
        Stack();
    }

    private void Stack()
    {
        var y = 0.0;
        for (var i = 0; i < heights.Length; i++)
        {
            tops[i] = y;
            if (heights[i] > 0) y += heights[i] + Gap;
        }
        total = Math.Max(0, y - Gap);
    }

    private int At(double y)
    {
        var i = Array.BinarySearch(tops, y);
        if (i < 0) i = ~i - 1;
        return Math.Clamp(i, 0, tops.Length - 1);
    }

    /// <summary>What a row takes, before it is made: its lines of text, or one line.</summary>
    internal static double GuessOf(ConversationRow row, double width)
    {
        if (row.Item is not { } item) return row.Steps.Count == 0 ? 30 : 34 + 34.0 * row.Steps.Count;
        if (item.Type is not ("user_message" or "assistant_message")) return item.Type is "error" ? 72 : 32;
        var perLine = Math.Max(20, (item.Type == "user_message" ? Math.Max(200, width - 72) : width) / 7.4);
        double lines = 0, blocks = 1;
        var from = 0;
        var text = item.Text;
        while (from <= text.Length)
        {
            var to = text.IndexOf('\n', from);
            if (to < 0) to = text.Length;
            if (to == from) blocks++;
            else lines += Math.Ceiling((to - from) / perLine);
            from = to + 1;
        }
        if (item.Type == "user_message") return Math.Min(lines, 13) * 24 + 20 + 26;
        return lines * 24 + (blocks - 1) * 14 + 28;
    }
}
