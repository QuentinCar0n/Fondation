using Fondation.App.Controls;
using Fondation.App.Markdown;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>AgentRunRow: a mark, the title of the agent, and what it does in words, with a timer while it works.</summary>
internal sealed partial class AgentRunRow : UserControl
{
    public AgentRunRow(string title, AgentRunState state, long? from, long? to, string? note = null, UIElement? trailing = null)
    {
        IsTabStop = false;
        var ink = state switch { AgentRunState.Waiting => "NeedsYou", AgentRunState.Failed => "Stop", _ => "TextMuted" };
        var words = Kit.Text("", 12.5, ink).Digits();
        void Say() => words.Text = Rust.AgentRunStatus(state, from, to, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), note);
        Say();
        if (state == AgentRunState.Working && from is not null) this.EverySecond(Say);
        Content = Kit.Line(12, ("18", Mark(state).With(m => { m.VerticalAlignment = VerticalAlignment.Top; m.HorizontalAlignment = HorizontalAlignment.Center; }).Pad(0, 2, 0, 0)),
            ("*", Kit.Column(3, Kit.Text(title, 14, "Text", FontWeights.Medium, wrap: true).With(t => { t.MaxLines = 2; t.TextTrimming = TextTrimming.CharacterEllipsis; }), words)), ("Auto", trailing)).Pad(0, 10, 0, 10);
    }

    public static FrameworkElement Mark(AgentRunState state, double size = 16) => state switch
    {
        AgentRunState.Working => new FondationMark(size, "TextMuted", true),
        AgentRunState.Waiting => new Ellipse { Width = 8, Height = 8, Fill = Tokens.Brush("NeedsYou"), Margin = new Thickness(0, 4, 0, 0) },
        AgentRunState.Completed => Kit.Icon(AppIcon.Check, size - 2, "TextMuted"),
        AgentRunState.Failed => Kit.Icon(AppIcon.FailedCircle, size - 1, "Stop"),
        AgentRunState.Stopped => Kit.Icon(AppIcon.StopCircle, size - 1, "TextMuted"),
        AgentRunState.Queued or AgentRunState.WaitingForSlot => Kit.Icon(AppIcon.Clock, size - 1, "TextMuted"),
        AgentRunState.Paused => Kit.Icon(AppIcon.Pause, size - 1, "TextMuted"),
        _ => new Ellipse { Width = 8, Height = 8, Stroke = Tokens.Brush("TextMuted"), StrokeThickness = 1.2, Margin = new Thickness(0, 4, 0, 0) },
    };
}

/// <summary>A sub-agent in the conversation, and what it answered (SubagentTimelineCard.swift, SubagentReportCard.swift).</summary>
internal static class AgentCards
{
    private static SoftButton Chrome(UIElement content, string name, string help, Action? open, Thickness padding)
    {
        var card = new SoftButton
        {
            CornerRadius = new CornerRadius(14), Padding = padding, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, Content = content,
            Background = Tokens.Brush("Fg", Tokens.Dark ? 0.05 : 0.035), HoverFill = open is null ? Tokens.Clear : Tokens.Brush("Fg04"),
        }.Named(name);
        AutomationProperties.SetHelpText(card, help);
        return open is null ? card : card.Does(open);
    }

    private static RoleIcon Chevron() => Kit.Icon(AppIcon.Next, 11, "TextDim");

    public static FrameworkElement Card(TimelineSubagent a, RowContext c)
    {
        var open = a.childThreadId is { } id && !c.ReadOnly ? () => c.Services.Conversation.OpenThread(id, Rows.CtrlHeld) : (Action?)null;
        var card = Chrome(new AgentRunRow(a.title, a.state, a.startedAtMs, a.endedAtMs, a.note, open is null ? null : Chevron()), Texts.Row_Subagent.Fill(("title", a.title)),
            open is null ? Texts.Row_SubagentCopyHint : Texts.Row_SubagentOpen, open, new Thickness(14, 0, 14, 0));
        card.ContextRequested += (sender, e) =>
        {
            e.Handled = true;
            var copy = new ActivityMenuItem("copy", Texts.Message_Copy) { Run = () => c.Services.Copy(Texts.Row_SubagentCopy.Fill(("title", a.title)), "") };
            Rows.ShowMenu(card, e, a.canPromote && a.childThreadId is { } child && !c.ReadOnly
                ? [new("promote", Texts.Row_OpenAsChat) { Run = () => _ = c.Services.Conversation.PromoteAsync(child) }, copy] : [copy]);
        };
        return card.Id("fd.thread.subagent");
    }

    public static FrameworkElement Report(TimelineSubagentReport r, RowContext c)
    {
        var stopped = !r.failed && r.outcome == Texts.Agents_Stopped;
        var open = r.childThreadId is { } id && !c.ReadOnly ? () => c.Services.Conversation.OpenThread(id, Rows.CtrlHeld) : (Action?)null;
        var head = Kit.Line(12, ("18", Kit.Icon(r.failed ? AppIcon.FailedCircle : stopped ? AppIcon.StopCircle : AppIcon.CheckCircle, 15, r.failed ? "Stop" : stopped ? "TextDim" : "TextMuted")),
            ("*", Kit.Text(r.title, 14, "Text", FontWeights.Medium, wrap: true).With(t => { t.MaxLines = 2; t.TextTrimming = TextTrimming.CharacterEllipsis; })),
            ("Auto", Kit.Text(r.outcome, 12.5, r.failed ? "Stop" : "TextMuted")), ("Auto", open is null ? null : Chevron()));
        var context = new MarkdownContext(c.Services, c.ThreadId, c.Item.Id);
        var summary = Kit.Text("", 13.5, "TextMuted", wrap: true).With(t => { t.MaxLines = 5; t.TextTrimming = TextTrimming.CharacterEllipsis; t.LineHeight = 19; });
        TableGrid.Inlines(summary, Rust.MarkdownInline(r.summary, MarkdownView.Options(c.Services)), context, 13.5);
        var card = Chrome(Kit.Column(6, head, r.summary.Length == 0 ? null : summary.Pad(28, 0, 0, 0)),
            Texts.Row_AgentResult.Fill(("title", r.title), ("outcome", r.outcome), ("summary", r.summary)), open is null ? "" : Texts.Row_AgentResultOpen, open, new Thickness(14, 12, 14, 12));
        card.ContextRequested += (sender, e) =>
        {
            e.Handled = true;
            Rows.ShowMenu(card, e, [new("copy", Texts.Row_CopyResult) { Run = () => c.Services.Copy($"{r.title} · {r.outcome}\n{r.summary}", "") }]);
        };
        return card;
    }
}

/// <summary>Handoffs, chats an agent made, workflows (TimelineHandoffRow.swift, TimelineLinkedItems.swift).</summary>
internal static class LinkedRows
{
    public static FrameworkElement Handoff(TimelineHandoff h)
    {
        if (h.isModelSwitch)
        {
            return Kit.Text(h.note, 12, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Right).Pad(0, 0, 4, 0).Named(h.accessibilityLabel);
        }
        var words = new WrapRow(6);
        words.Children.Add(Kit.Text(h.title, 13, "TextMuted"));
        for (var i = 0; i < h.sources.Count; i++)
        {
            if (i > 0) words.Children.Add(Kit.Text(",", 13, "TextMuted"));
            words.Children.Add(Endpoint(h.sources[i]));
        }
        words.Children.Add(Kit.Icon(AppIcon.GoForward, 11, "TextDim"));
        words.Children.Add(Endpoint(h.destination));
        return Kit.Line(4, ("24", Kit.Icon(AppIcon.Swap, 13, "TextDim")), ("*", words)).Pad(4, 2, 4, 2).Named(h.accessibilityLabel);
    }

    private static StackPanel Endpoint(TimelineHandoffEndpoint e)
    {
        var label = Kit.Text(e.label, 13, "Text", FontWeights.Medium);
        if (e.color is { } color) label.Foreground = Tokens.Fixed(color & 0xFFFFFF);
        return Kit.Row(4, DriverMark.Of(e.driverKind, 13).With(m => m.Opacity = e.showsBadge ? 0.6 : 1), label, e.showsAccount ? Kit.Text(e.accountName, 13, "TextMuted") : null)
            .With(r => r.Opacity = 0.7).Tip($"{e.accountName} · {e.label}");
    }

    public static FrameworkElement Created(TimelineCreatedThread t, RowContext c)
    {
        void Open()
        {
            // One of another machine is read there: the connect area shows it in a sheet.
            if (t.environmentId is { } machine) c.Services.Conversation.AskLinkedThread(machine, t.threadId!, t.title ?? "");
            else c.Services.Conversation.OpenThread(t.threadId!, Rows.CtrlHeld);
        }
        var words = Kit.Row(4, Kit.Text(t.title is null ? Texts.Row_CreatedThread : Texts.Row_CreatedThread + " ·", 12, "TextMuted", FontWeights.Medium),
            t.title is { } title ? Kit.Text(title, 12, "Text", FontWeights.Medium).With(x => x.MaxWidth = 420) : null);
        return Kit.Line(8, ("Auto", Rows.Symbol(t.symbol, 13, "TextMuted")), ("*", words),
            ("Auto", t.threadId is null || c.ReadOnly ? null : Rows.Link(Texts.Row_OpenChat, Open, "Link").Tip(t.help).Named(t.help))).Pad(0, 4, 0, 4);
    }

    public static FrameworkElement Workflow(TimelineWorkflow w, RowContext c)
    {
        var column = Kit.Column(8, Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Workflow, 13, "TextMuted").With(i => i.VerticalAlignment = VerticalAlignment.Top).Pad(0, 2, 0, 0)),
            ("*", Kit.Column(2, Kit.Text(Texts.Row_WorkflowStarted, 11, "TextMuted", FontWeights.Medium), Kit.Text(w.title, 13, "Text", FontWeights.Medium),
                w.description is { Length: > 0 } d ? Kit.Text(d, 12, "TextMuted", wrap: true) : null)), ("Auto", w.agents is { } n ? Kit.Text(n, 11, "TextMuted").Digits() : null)));
        foreach (var p in w.phases)
        {
            column.Children.Add(Kit.Column(2, [Kit.Line(8, ("*", Kit.Text(p.title, 11, "TextMuted", FontWeights.Medium)), ("Auto", Kit.Text(p.count, 11, "TextMuted", FontWeights.Medium).Digits())).Pad(8, 0, 8, 0),
                .. p.members.Select(m => Member(m, c))]).Named(Texts.Row_Phase.Fill(("title", p.title))));
        }
        if (w.members.Count > 0) column.Children.Add(Kit.Column(2, [.. w.members.Select(m => Member(m, c))]));
        if (w.script.Trim().Length > 0) column.Children.Add(Script(w.script));
        return column.Named(Texts.Row_WorkflowStartedName.Fill(("title", w.title)));
    }

    private static UIElement Member(TimelineWorkflowMember m, RowContext c)
    {
        var failed = m.status is "failed" or "error";
        var mark = m.symbol is { } s ? (FrameworkElement)Rows.Symbol(s, 12, failed ? "Removed" : m.status is "completed" or "done" ? "DoneGreen" : "TextMuted")
            : new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 };
        var open = m.threadId is { } && !c.ReadOnly;
        var line = Kit.Line(8, ("14", mark), ("*", Kit.Column(1, Kit.Text(m.title, 12, "Text", FontWeights.Medium), m.detail is { Length: > 0 } d ? Kit.Text(d, 11, failed ? "Removed" : "TextMuted") : null)),
            ("Auto", open ? Kit.Icon(AppIcon.Next, 10, "TextDim") : null));
        if (!open) return line.Pad(8, 4, 8, 4);
        var row = SoftButton.OfRow(line, () => c.Services.Conversation.OpenThread(m.threadId!, Rows.CtrlHeld), 28, 6).Named(Texts.Row_OpenName.Fill(("title", m.title)));
        row.Padding = new Thickness(8, 4, 8, 4);
        AutomationProperties.SetHelpText(row, m.status);
        return row;
    }

    /// <summary>The script, cut at 176 with a fade until it is asked for whole.</summary>
    private static StackPanel Script(string script)
    {
        const double Cut = 176;
        var text = new SelectableText(new TextLook(11.5, "TextMuted") { Mono = true, Leading = 0.21 }).Set(script);
        var box = Rows.CodeBox(text.View);
        var (from, to) = (new Microsoft.UI.Xaml.Media.GradientStop { Offset = 0 }, new Microsoft.UI.Xaml.Media.GradientStop { Offset = 1 });
        var fade = new Microsoft.UI.Xaml.Media.LinearGradientBrush { StartPoint = new(0, 0), EndPoint = new(0, 1), GradientStops = { from, to } };
        void Paint()
        {
            var ink = Tokens.Color("Canvas");
            (from.Color, to.Color) = (Windows.UI.Color.FromArgb(0, ink.R, ink.G, ink.B), ink);
        }
        var veil = new Border { Height = Cut * 0.3, VerticalAlignment = VerticalAlignment.Bottom, Background = fade, IsHitTestVisible = false }.Shown(false);
        veil.While(() => { Tokens.Changed += Paint; Paint(); }, () => Tokens.Changed -= Paint);
        SoftButton more = null!;
        more = SoftButton.Ghost(Texts.Row_ShowScript, () =>
        {
            var open = !double.IsPositiveInfinity(box.MaxHeight);
            box.MaxHeight = open ? double.PositiveInfinity : Cut;
            veil.Shown(!open);
            var words = open ? Texts.Message_ShowLess : Texts.Row_ShowScript;
            ((TextBlock)((StackPanel)more.Content).Children[0]).Text = words;
            more.Named(words).State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        }, text: "TextMuted").Shown(false);
        more.HorizontalAlignment = HorizontalAlignment.Left;
        text.View.SizeChanged += (_, e) =>
        {
            if (more.Visibility == Visibility.Visible || e.NewSize.Height + 20 <= Cut) return;
            box.MaxHeight = Cut;
            veil.Shown(true);
            more.Shown(true);
        };
        return Kit.Column(4, new Grid { Children = { box, veil } }, more);
    }
}

/// <summary>The logo of a provider by the kind of its driver, where there is no account to ask.</summary>
internal static class DriverMark
{
    private static readonly ProviderBrands Brands = new();

    public static FrameworkElement Of(string driver, double size) => Composer.ProviderMark.Logo(Brands.Resolve([driver]), driver, size);
}
