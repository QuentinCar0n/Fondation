using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Navigation;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Pages;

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
