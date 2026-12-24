using System.ComponentModel;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Navigation;
using Fondation.App.Shell;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>
/// The place of a row in the list: what stands above it (turns that are missing, "Thread moved from"), then its
/// view. A place is used again for another row, since the list of WinUI never lets one go.
/// </summary>
internal sealed partial class RowHost : UserControl
{
    private readonly AppServices services;
    private readonly ThreadPageViewModel page;
    private readonly bool readOnly;
    private readonly StackPanel stack = new();
    private FrameworkElement? view;
    private string shape = "", above = "";

    public RowHost(AppServices services, ThreadPageViewModel page, bool readOnly)
    {
        (this.services, this.page, this.readOnly) = (services, page, readOnly);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Content = stack;
    }

    public ConversationRow? Row { get; private set; }

    public void Show(ConversationRow row)
    {
        Leave();
        if (!ReferenceEquals(Row, row))
        {
            Row = row;
            shape = "";
        }
        row.PropertyChanged += Follow;
        Draw();
    }

    /// <summary>Out of the screen: the view stays, for when the reader comes back.</summary>
    public void Leave()
    {
        if (Row is not null) Row.PropertyChanged -= Follow;
    }

    private void Follow(object? sender, PropertyChangedEventArgs e) => Draw();

    private void Draw()
    {
        if (Row is not { } row) return;
        if (TimelinePerf.Drawn is { } drawn) drawn[row.Id] = drawn.GetValueOrDefault(row.Id) + 1;
        Above(row);
        if (shape == row.Shape && view is IRowView live && live.Take(row)) return;
        if (shape == row.Shape && row.Item is { } item && view is ITimelineRow known) { known.Update(item); return; }
        if (view is not null) stack.Children.Remove(view);
        shape = row.Shape;
        view = row.Item is { } i ? services.Registry.RowOf(new RowContext(services, page.ThreadId ?? "", i) { ReadOnly = readOnly || RowContext.IsClosed(page, i), Page = page })
            : new WorkRow(services, page, row, readOnly);
        stack.Children.Add(view);
        TimelinePerf.Made?.Add(new WeakReference(view));
    }

    private void Above(ConversationRow row)
    {
        var gap = row.Gap;
        // The first row after the messages that came from another machine.
        var moved = !readOnly && !page.Side && services.Conversation.Head.Arrival is { } a && row.Ordinal > a.After && Before(row) is var before && before is > 0 && before <= a.After ? a.From : null;
        var now = $"{gap?.after} {gap?.before} {moved ?? "-"}";
        if (now == above) return;
        above = now;
        while (stack.Children.Count > 0 && !ReferenceEquals(stack.Children[0], view)) stack.Children.RemoveAt(0);
        var at = 0;
        if (gap is not null) stack.Children.Insert(at++, new SkippedTurns(() => page.LoadGapAsync(row)).Pad(0, 0, 0, 18));
        if (moved is not null)
        {
            stack.Children.Insert(at, (moved.Length > 0 ? Dividers.Of(AppIcon.Swap, Texts.Timeline_MovedFrom, moved) : Dividers.Of(AppIcon.Swap, Texts.Timeline_Moved, Texts.Timeline_OtherMachine)).Pad(0, 0, 0, 18));
        }
    }

    private ulong? Before(ConversationRow row)
    {
        var at = page.Rows.IndexOf(row);
        return at > 0 ? page.Rows[at - 1].Ordinal : null;
    }
}

/// <summary>The view of a fold: it takes the next state of its row.</summary>
internal interface IRowView
{
    bool Take(ConversationRow row);
}

/// <summary>
/// Gives the list a place for each row. A row that was on screen a moment ago finds its own, with its view as it
/// was; else the place left the longest ago is drawn again.
/// </summary>
internal sealed partial class RowFactory(AppServices services, ThreadPageViewModel page, bool readOnly) : IElementFactory
{
    /// <summary>Places kept with their views beyond those on screen.</summary>
    private const int Spare = 48;
    private readonly LinkedList<RowHost> free = [];

    public UIElement GetElement(ElementFactoryGetArgs args)
    {
        var row = (ConversationRow)args.Data;
        var host = free.FirstOrDefault(h => ReferenceEquals(h.Row, row)) ?? (free.Count >= Spare ? free.First!.Value : null);
        if (host is null) host = new RowHost(services, page, readOnly);
        else free.Remove(host);
        host.Show(row);
        return host;
    }

    public void RecycleElement(ElementFactoryRecycleArgs args)
    {
        var host = (RowHost)args.Element;
        host.Leave();
        free.AddLast(host);
    }
}
