using System.ComponentModel;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Navigation;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Pages;

/// <summary>
/// The items of the open thread, one under the other. What draws each comes from <c>AppRegistry.TimelineRow</c>;
/// the end stays in view while the reader is there. The area Thread builds the rest (folds, pages, minimap).
/// </summary>
public sealed partial class TimelineView : UserControl
{
    private bool atEnd = true;

    public TimelineView(AppServices services)
    {
        IsTabStop = false;
        var thread = services.Shell.Thread;
        var list = new ItemsRepeater { ItemsSource = thread.Items, ItemTemplate = new RowFactory(services), Layout = new StackLayout { Spacing = 22 } }
            .Named(Texts.Thread_Messages, "fd.thread.timeline");
        var end = Kit.Column(0, [.. services.Registry.Make(Slot.ThreadEnd)]);
        // The outer grid fills the width: a scroll viewer misplaces a content with a width of its own.
        var scroller = new ScrollViewer
        {
            HorizontalScrollMode = ScrollMode.Disabled,
            Content = new Grid { Padding = new Thickness(24, 8, 24, 32), Children = { Kit.Column(16, list, end).With(c => c.MaxWidth = ConversationView.ColumnWidth) } },
        };
        var message = Kit.Text("", 14, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Id("fd.thread.message");
        Content = new Grid { Children = { scroller, message } };
        thread.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(ThreadPageViewModel.ThreadId)) atEnd = true;
            if (e.PropertyName == nameof(ThreadPageViewModel.Message)) message.Text = thread.Message;
        };
        scroller.ViewChanged += (_, e) => { if (!e.IsIntermediate) atEnd = scroller.VerticalOffset >= scroller.ScrollableHeight - 24; };
        list.SizeChanged += (_, _) => { if (atEnd) scroller.ChangeView(null, double.MaxValue, null, true); };
    }

    private sealed partial class RowFactory(AppServices services) : IElementFactory
    {
        public UIElement GetElement(ElementFactoryGetArgs args)
        {
            var row = (TimelineRow)args.Data;
            var view = services.Registry.RowOf(new RowContext(services, services.Shell.Thread.ThreadId ?? "", row.Entry));
            if (view is ITimelineRow live)
            {
                void Follow(object? _, PropertyChangedEventArgs e) { if (e.PropertyName == nameof(TimelineRow.Entry)) live.Update(row.Entry); }
                view.While(() => { row.PropertyChanged += Follow; live.Update(row.Entry); }, () => row.PropertyChanged -= Follow);
            }
            return view;
        }

        public void RecycleElement(ElementFactoryRecycleArgs args) { }
    }
}

/// <summary>The row of an item whose area is not built: its text, plain. A message of the user is in a bubble.</summary>
public sealed partial class PlainRow : UserControl, ITimelineRow
{
    private readonly TextBlock text;

    public PlainRow(RowContext context)
    {
        IsTabStop = false;
        var role = context.Item.Role;
        var spoken = role is TimelineRole.User or TimelineRole.Assistant;
        text = Kit.Text(context.Item.Text, spoken ? context.Services.Theme.TextSize(15) : 12.5, role == TimelineRole.User ? "TextStrong" : spoken ? "Text" : "TextMuted", wrap: true)
            .With(t => { t.IsTextSelectionEnabled = true; if (spoken) t.LineHeight = t.FontSize * 1.5; });
        Content = role != TimelineRole.User ? text : Kit.Box(text, "Bubble", radius: 16, padding: new Thickness(14, 10, 14, 10)).With(b => { b.HorizontalAlignment = HorizontalAlignment.Right; b.MaxWidth = 560; });
    }

    public void Update(TimelineEntry item) => text.Text = item.Text;
}
