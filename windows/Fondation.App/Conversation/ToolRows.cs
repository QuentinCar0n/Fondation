using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Markdown;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using TimelineEntry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Conversation;

/// <summary>The quiet lines of a turn: files, searches, tools, thoughts, checkpoints (SharedViews.swift).</summary>
internal static class ToolRows
{
    /// <summary>The words, then what opens under them; the chevron says which.</summary>
    private static StackPanel Opens(Grid line, string name, Func<UIElement> body, Action<bool>? told = null)
    {
        var chevron = Kit.Icon(AppIcon.Next, 10, "TextDim");
        line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(chevron, line.ColumnDefinitions.Count - 1);
        line.Children.Add(chevron);
        var head = Rows.Head(line, name).State(Texts.Setting_Collapsed);
        var column = Kit.Column(4, head);
        UIElement? made = null;
        head.Does(() =>
        {
            made ??= body();
            var open = column.Children.Count == 1;
            if (open) { column.Children.Add(made); Motion.FadeIn(made); }
            else column.Children.RemoveAt(1);
            Motion.Turn(chevron, open ? 90 : 0);
            head.State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
            told?.Invoke(open);
        });
        return column;
    }

    public static FrameworkElement FileChange(RowContext c, TimelineCard.FileChange f)
    {
        var path = f.path ?? Texts.Row_File;
        var line = Kit.Line(8, ("Auto", Kit.Icon(AppIcon.File, 13, "TextMuted")), ("*", Kit.Text(path, 12, "Text", mono: true)), ("Auto", Rows.Counts(f.added, f.removed)));
        return Opens(line, Texts.Row_FileLabel.Fill(("path", path), ("added", f.added), ("removed", f.removed)), () => Rows.CodeBox(Kit.Line(8,
            ("*", Kit.Text(path, 11.5, "Text", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true)), ("Auto", Rows.Counts(f.added, f.removed)),
            ("Auto", f.path is null || c.ReadOnly ? null : SoftButton.Action(Texts.Row_OpenDiff, () => c.Services.Conversation.OpenDiff(f.path), height: 24)))));
    }

    public static FrameworkElement Tool(TimelineToolLine t) => Kit.Line(8, ("Auto", Rows.Symbol(t.symbol, 12, "TextDim")),
        ("*", new Grid().Fill([Kit.Line(8, ("Auto", Kit.Text(t.text, 12, "TextMuted", mono: !t.isSentence).With(x => x.MaxWidth = 560).Tip(t.toolName ?? "")), ("*", t.summary is { Length: > 0 } s ? Kit.Text(s, 11.5, "TextDim") : null))])))
        .Pad(0, 4, 0, 4).Named($"{t.text} {t.summary}".Trim());

    public static FrameworkElement Checkpoint(RowContext c, TimelineCard.Checkpoint k) => Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Flag, 12, "TextMuted")),
        ("*", Kit.Text(Texts.Row_Checkpoint.Fill(("ref", k.gitRef)), 11.5, "TextMuted", mono: true)), ("Auto", Rows.Counts(k.added, k.removed)),
        ("Auto", k.rollbackId is { } id && !c.ReadOnly ? SoftButton.Action(Texts.Row_Rollback, () => _ = c.Services.Conversation.RollbackAsync(id), height: 24) : null)).Pad(0, 2, 0, 2);

    /// <summary>TimelineLifecycleRow: a mark, words, what may follow.</summary>
    public static Grid Lifecycle(string symbol, string label, string? detail, (string Title, Action Run)? action) => Kit.Line(8, ("Auto", Rows.Symbol(symbol, 12, "TextMuted")),
        ("Auto", Kit.Text(label, 12, "TextMuted", FontWeights.Medium)), ("*", new Grid().Fill([detail is { Length: > 0 } ? Kit.Text(detail, 12, "TextDim") : null])),
        ("Auto", action is { } a ? Rows.Link(a.Title, a.Run, "Link") : null)).Pad(0, 4, 0, 4);

    public static FrameworkElement Reasoning(TimelineReasoning r)
    {
        var summary = Kit.Text(r.summary ?? "", 12.5, "TextDim");
        var line = Kit.Line(8, ("Auto", Kit.Text(r.label, 12.5, "TextMuted", FontWeights.Medium)), ("*", summary));
        if (r.text.Trim().Length == 0) return line.Pad(0, 4, 0, 4);
        return Opens(line, $"{r.label}. {r.summary}", () => Rows.CodeBox(new SelectableText(new TextLook(12, "TextMuted")).Set(r.text).View), open => summary.Shown(!open));
    }
}

/// <summary>A command: its line, how it ended, and its output, live while it runs (SharedViews.swift, commandRow).</summary>
internal sealed partial class CommandRow : UserControl, ITimelineRow
{
    private readonly RowContext context;
    private readonly TextBlock words = Kit.Text("", 12, "TextMuted", mono: true), exit = Kit.Text("", 10.5, "TextMuted", mono: true), time = Kit.Text("", 10.5, "TextDim", mono: true);
    private readonly RoleIcon chevron = Kit.Icon(AppIcon.Next, 10, "TextDim");
    private readonly SoftButton head;
    private readonly StackPanel column = new() { Spacing = 4 };
    private readonly TextBlock output = Kit.Text("", 11.5, "TextMuted", mono: true).With(t => { t.IsTextSelectionEnabled = true; t.TextTrimming = TextTrimming.None; });
    private readonly Border box;
    private TimelineCommand command = null!;
    private bool open;

    public CommandRow(RowContext context)
    {
        this.context = context;
        IsTabStop = false;
        head = Rows.Head(Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Terminal, 13, "TextMuted")), ("*", words), ("Auto", exit), ("Auto", time), ("Auto", chevron)), "").Does(Toggle).State(Texts.Setting_Collapsed);
        box = Rows.CodeBox(new ScrollViewer { HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, MaxHeight = 420, Content = output });
        column.Children.Add(head);
        Content = column;
        var outputs = context.Services.Conversation.Outputs;
        this.While(() => { outputs.Changed += Grew; if (open) Read(); }, () => outputs.Changed -= Grew);
        Update(context.Item);
    }

    public void Update(TimelineEntry item)
    {
        command = ((TimelineCard.Command)item.Card!).command;
        words.Text = command.command.ReplaceLineEndings(" ");
        words.Tip(command.command.Length > 80 ? command.command : "");
        exit.Shown(command.exitCode is not null);
        if (command.exitCode is { } code)
        {
            exit.Text = Texts.Row_Exit.Fill(("code", code));
            exit.Foreground = Tokens.Brush(code == 0 ? "Added" : "Removed");
        }
        time.Text = command.durationMs is { } ms ? $"{ms} ms" : "";
        head.Named(command.accessibilityLabel);
        if (open) Read();
    }

    private void Toggle()
    {
        open = !open;
        if (open)
        {
            column.Children.Add(box);
            Read();
            // The daemon has the whole; what came live is its end.
            if (command.commandId is { } id) _ = context.Services.Conversation.Outputs.FetchAsync(id);
        }
        else column.Children.Remove(box);
        Motion.Turn(chevron, open ? 90 : 0);
        head.State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
    }

    private void Grew(string id) { if (open && id == command.commandId) Read(); }

    private void Read() => output.Text = command.commandId is { } id && context.Services.Conversation.Outputs.Of(id) is { Length: > 0 } text ? text : Texts.Row_ExitCode.Fill(("code", command.exitCode ?? 0));
}

/// <summary>The plan of a turn: its steps, how far it is (TimelinePlanCard). Open at first.</summary>
internal sealed partial class PlanCard : GroupView
{
    public PlanCard(TimelinePlan plan, RowContext c)
    {
        IsTabStop = false;
        var open = plan.open ?? true;
        var chevron = Kit.Icon(AppIcon.Next, 10, "TextDim");
        if (open) Motion.Turn(chevron, 90);
        var title = plan.place == PlanPlace.Carried ? Texts.Plan_Carried : Texts.Plan_Title;
        var line = Kit.Line(8, ("Auto", Kit.Icon(AppIcon.CheckList, 13, "TextMuted")), ("Auto", Kit.Text(title, 13, "Text", FontWeights.Medium)),
            ("*", !open && plan.currentTitle is { } now ? Kit.Text(now, 12.5, "TextMuted") : new Grid()), ("Auto", Kit.Text(plan.count, 12, "TextMuted").Digits()), ("Auto", chevron));
        var head = Rows.Head(line, $"{title}, {plan.count}").Does(() => (c.Page ?? c.Services.Conversation.Page).OpenPlan(plan.planId, !open)).State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        var steps = !open ? null : Kit.Column(6, [.. plan.steps.Select(s => (UIElement)Kit.Line(8,
            ("16", new StepIndicator(s.state switch { PlanStepState.Done => StepState.Done, PlanStepState.Active => StepState.Active, _ => StepState.Pending }, still: plan.place != PlanPlace.Live)
                .With(i => i.VerticalAlignment = VerticalAlignment.Top).Pad(0, 2, 0, 0)),
            ("*", Kit.Text(s.title, 13, s.state switch { PlanStepState.Done => "TextDim", PlanStepState.Active => "Text", _ => "TextMuted" }, wrap: true).With(t =>
            {
                if (s.state == PlanStepState.Done) t.TextDecorations = Windows.UI.Text.TextDecorations.Strikethrough;
            }))).Named($"{s.title}, {s.spoken}"))]).Pad(0, 2, 0, 6);
        Content = Kit.Box(Kit.Column(2, head, steps), "GroupFill", "GroupBorder", 12, new Thickness(12, 4, 12, 4));
    }
}
