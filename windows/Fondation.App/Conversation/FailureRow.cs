using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using TimelineEntry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Conversation;

/// <summary>
/// A turn that failed (TimelineFailureRow.swift): what, why, and what can be done, without a card. The words and
/// the choice of the buttons are the core's.
/// </summary>
internal sealed partial class FailureRow : GroupView, ITimelineRow
{
    private readonly RowContext context;
    private TimelineFailure? drawn;
    private bool open;

    public FailureRow(RowContext context)
    {
        this.context = context;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Update(context.Item);
    }

    public void Update(TimelineEntry item)
    {
        var f = ((TimelineCard.Failure)item.Card!).failure;
        if (f == drawn) return;
        drawn = f;
        Draw(f, item);
    }

    private void Draw(TimelineFailure f, TimelineEntry item)
    {
        var (s, c) = (context.Services, context.Services.Conversation);
        var reason = f.resetsAtMs is { } at ? Texts.Failure_Resets.Fill(("time", s.Clock.Time(at))) : f.reason;
        var icon = Kit.Icon(f.isRestart ? AppIcon.Refresh : f.code == "usage_limit" ? AppIcon.Clock : AppIcon.Warning, 14, "FailureMark");
        var age = Kit.Text("", 12, "TextDim").Tip(s.Clock.DayTime(item.CreatedAtMs)).Digits();
        void Age() => age.Text = string.Join(" · ", new[] { f.count > 1 ? Texts.Failure_Times.Fill(("n", f.count)) : "", Rust.TimelineFailureAge(item.CreatedAtMs, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()) ?? Clock.Day(item.CreatedAtMs) }.Where(p => p.Length > 0));
        age.EverySecond(Age, 60);
        var why = Kit.Text(reason, 13, "TextMuted", wrap: open).Tip(reason).With(t => t.IsTextSelectionEnabled = true);
        var details = new DetailsBox(f.details + "\n" + Texts.Failure_Time.Fill(("time", DateTimeOffset.FromUnixTimeMilliseconds(item.CreatedAtMs).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")))).Shown(open);
        var chevron = Kit.Icon(AppIcon.Next, 10, "TextMuted");
        if (open) Motion.Turn(chevron, 90);
        var toggle = new SoftButton { HoverFill = Tokens.Clear, Padding = new Thickness(0), MinHeight = 24, Content = Kit.Row(4, Kit.Text(Texts.Error_Details, 12, "TextMuted", FontWeights.Medium), chevron) }
            .Named(open ? Texts.Error_HideDetails : Texts.Error_ShowDetails);
        toggle.Does(() =>
        {
            open = !open;
            details.Shown(open);
            Motion.Turn(chevron, open ? 90 : 0);
            why.TextWrapping = open ? TextWrapping.Wrap : TextWrapping.NoWrap;
            toggle.Named(open ? Texts.Error_HideDetails : Texts.Error_ShowDetails);
        });
        var actions = new WrapRow(12).Fill(
        [
            f.retry is { } retry && !context.ReadOnly ? SoftButton.Retry(() => _ = c.RetryAsync(retry)).Tip(retry.help).Named(Texts.Row_Retry, "fd.failure.retry") : null,
            f.suggestsSwitch && !context.ReadOnly ? Rows.Link(Texts.Failure_Switch, () => s.OpenSettings("providers")) : null,
            f.verificationUrl is { } url ? Rows.Link(Texts.Failure_Verify, () => s.OpenLink(url)) : null, toggle,
        ]).Pad(0, 2, 0, 0);
        var title = Kit.Text(f.title, 14, "Text", FontWeights.SemiBold, wrap: true).With(t => { t.MaxLines = 2; t.TextTrimming = TextTrimming.CharacterEllipsis; });
        Content = Kit.Line(4, ("24", icon.With(i => { i.VerticalAlignment = VerticalAlignment.Top; i.HorizontalAlignment = HorizontalAlignment.Left; }).Pad(0, 3, 0, 0)),
            ("*", Kit.Column(4, Kit.Line(8, ("*", title), ("Auto", age.With(a => a.VerticalAlignment = VerticalAlignment.Top).Pad(0, 2, 0, 0))), why, actions, details))).Pad(2, 4, 2, 4);
        this.Named($"{f.title}: {reason}{(f.count > 1 ? $", {f.count} times" : "")}", "timeline-failure-row");
    }
}
