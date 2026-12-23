using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Markdown;
using Fondation.App.Navigation;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;
using Windows.UI.Core;
using TimelineEntry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Conversation;

/// <summary>Pieces the rows share.</summary>
internal static class Rows
{
    public static bool CtrlHeld => InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Control).HasFlag(CoreVirtualKeyStates.Down);

    /// <summary>The icon for the name of an SF Symbol the core gives.</summary>
    public static FluentIcons.WinUI.SymbolIcon Symbol(string name, double size, string brush)
    {
        var (symbol, variant) = SfSymbols.Of(name);
        return new FluentIcons.WinUI.SymbolIcon { Symbol = symbol, IconVariant = variant, FontSize = size, Foreground = Tokens.Brush(brush), VerticalAlignment = VerticalAlignment.Center };
    }

    /// <summary>Words that open something: medium, blue or muted.</summary>
    public static SoftButton Link(string title, Action click, string brush = "TextMuted", double size = 12) => new SoftButton
    {
        HoverFill = Tokens.Clear, Padding = new Thickness(0), MinHeight = 24, Content = Kit.Text(title, size, brush, FontWeights.Medium),
    }.Does(click).Named(title);

    /// <summary>A line that opens to more under it: a command, a file, a thought.</summary>
    public static SoftButton Head(UIElement line, string name) => new SoftButton
    {
        HoverFill = Tokens.Clear, Padding = new Thickness(0, 4, 0, 4), CornerRadius = new CornerRadius(4), HorizontalAlignment = HorizontalAlignment.Stretch,
        HorizontalContentAlignment = HorizontalAlignment.Stretch, Content = line,
    }.Named(name);

    public static StackPanel Counts(uint added, uint removed) => Kit.Row(6, Kit.Text("+" + added, 11, "Added", mono: true), Kit.Text("-" + removed, 11, "Removed", mono: true));

    public static Border CodeBox(UIElement child) => Kit.Box(child, "WarmCode", radius: 8, padding: new Thickness(10));

    public static void ShowMenu(FrameworkElement at, ContextRequestedEventArgs e, IReadOnlyList<ActivityMenuItem> items)
    {
        var menu = new MenuFlyout();
        foreach (var i in items)
        {
            var line = new MenuFlyoutItem { Text = i.Title, IsEnabled = !i.Disabled };
            line.Click += (_, _) => i.Run?.Invoke();
            menu.Items.Add(line);
        }
        menu.ShowAt(at, new FlyoutShowOptions { Position = e.TryGetPosition(at, out var p) ? p : null });
    }

    /// <summary>Runs once a second while the element is on screen.</summary>
    public static T EverySecond<T>(this T element, Action run, double seconds = 1) where T : FrameworkElement
    {
        var clock = element.DispatcherQueue.CreateTimer();
        clock.Interval = TimeSpan.FromSeconds(seconds);
        clock.Tick += (_, _) => run();
        return element.While(() => { run(); clock.Start(); }, clock.Stop);
    }

    /// <summary>Registers the rows of the conversation. The cards of the approvals have a plain row until their area is there.</summary>
    public static void Register(AppRegistry app)
    {
        void Row<T>(string type, Func<RowContext, T, FrameworkElement> make) where T : TimelineCard => app.TimelineRow(type, c => new CardRow(c, item => make(c with { Item = item }, (T)item.Card!)));
        app.TimelineRow("", _ => new Grid());
        app.TimelineRow("user_message", c => new UserRow(c));
        app.TimelineRow("assistant_message", c => new AssistantRow(c));
        app.TimelineRow("command_execution", c => new CommandRow(c));
        Row<TimelineCard.Reasoning>("reasoning", (c, r) => ToolRows.Reasoning(r.reasoning));
        Row<TimelineCard.FileChange>("file_change", ToolRows.FileChange);
        Row<TimelineCard.Tool>(ItemTypes.Tool, (_, t) => ToolRows.Tool(t.line));
        Row<TimelineCard.Checkpoint>("checkpoint", ToolRows.Checkpoint);
        Row<TimelineCard.Lifecycle>(ItemTypes.Lifecycle, (c, l) => ToolRows.Lifecycle(l.symbol, l.label, null, l.action is { } a && l.threadId is { } id && !c.ReadOnly ? (a, () => c.Services.Conversation.OpenThread(id, Rows.CtrlHeld)) : null));
        Row<TimelineCard.Plan>("todo_list", (c, p) => new PlanCard(p.plan, c));
        Row<TimelineCard.Notice>("system_notice", (_, n) => new NoticeChip(n.notice.label, n.notice.body ?? "", n.notice.warning));
        Row<TimelineCard.FreshSession>(ItemTypes.FreshSession, (_, _) => Dividers.Of(AppIcon.Refresh, Texts.Timeline_NewSession, ""));
        Row<TimelineCard.RunInterrupted>("run_interrupt_result", (c, r) => Kit.Column(4, ToolRows.Lifecycle("stop.circle", Texts.Row_Interrupted, r.message, null),
            r.canRetry && !c.ReadOnly ? SoftButton.Action(Texts.Row_Retry, () => _ = c.Services.Conversation.RetryAfterSetupAsync(), height: 24).With(b => b.HorizontalAlignment = HorizontalAlignment.Center) : null));
        Row<TimelineCard.Subagent>("subagent", (c, a) => AgentCards.Card(a.agent, c));
        Row<TimelineCard.SubagentReport>("subagent_report", (c, r) => AgentCards.Report(r.report, c));
        Row<TimelineCard.Handoff>("handoff", (_, h) => LinkedRows.Handoff(h.handoff));
        Row<TimelineCard.CreatedThread>("created_thread", (c, t) => LinkedRows.Created(t.created, c));
        Row<TimelineCard.Workflow>("workflow_opening", (c, w) => LinkedRows.Workflow(w.workflow, c));
        app.TimelineRow("error", c => new FailureRow(c));
        app.TimelineRow("html_visual", c => new HtmlBlock(c));
        app.TimelineRow(ItemTypes.McpApp, c => new McpAppFrame(c));
        app.TimelineRow(ItemTypes.McpSignIn, c => new McpSignInCard(c));
        Row<TimelineCard.HandoffRequest>("handoff_request", (c, h) => new HandoffRequestCard(h.request, c));
        Row<TimelineCard.LinkRequest>("link_request", (c, l) => new LinkRequestCard(l.request, c));
    }
}

/// <summary>A row that is drawn again when its item changes; what the user opened in it is kept by the rows that need it.</summary>
internal sealed partial class CardRow : UserControl, ITimelineRow
{
    private readonly Func<TimelineEntry, FrameworkElement> make;
    private TimelineCard? drawn;

    public CardRow(RowContext context, Func<TimelineEntry, FrameworkElement> make)
    {
        this.make = make;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Update(context.Item);
    }

    public void Update(TimelineEntry item)
    {
        if (item.Card == drawn) return;
        drawn = item.Card;
        Content = make(item);
    }
}

/// <summary>A line across the column with words in it (TimelineSubagentStatus.swift, TimelineMachineCards.swift).</summary>
internal static class Dividers
{
    public static Grid Of(AppIcon icon, string label, string detail, Action? open = null)
    {
        static Border Line() => new() { Height = 1, Background = Tokens.Brush("Fg", 0.08), VerticalAlignment = VerticalAlignment.Center };
        var words = Kit.Row(5, Kit.Icon(icon, 10, "TextMuted"), Kit.Text(label, 12, "TextMuted"),
            detail.Length == 0 ? null : open is null ? Kit.Text(detail, 12, "Text", FontWeights.Medium) : Rows.Link(detail, open, "Text"));
        return Kit.Line(8, ("*", Line()), ("Auto", words), ("*", Line())).Pad(0, 2, 0, 2).Named($"{label} {detail}".Trim());
    }

    public static Line Dashes() => new()
    {
        X2 = 4000, Stroke = Tokens.Brush("Fg", 0.18), StrokeThickness = 1, StrokeDashArray = [3, 3], VerticalAlignment = VerticalAlignment.Center,
    };
}

/// <summary>"Load skipped turns", between two parts of the thread that do not touch.</summary>
internal sealed partial class SkippedTurns : UserControl
{
    public SkippedTurns(Func<Task> load)
    {
        IsTabStop = false;
        var words = Kit.Text(Texts.Timeline_LoadSkipped, 12, "TextMuted");
        var button = new SoftButton { HoverFill = Tokens.Clear, Padding = new Thickness(0), Content = words }.Named(Texts.Timeline_LoadSkipped, "fd.thread.skipped");
        button.Click += async (_, _) =>
        {
            (button.IsEnabled, words.Text) = (false, Texts.Timeline_LoadingSkipped);
            await load();
            (button.IsEnabled, words.Text) = (true, Texts.Timeline_LoadSkipped);
        };
        Content = Kit.Line(8, ("*", new Grid { Children = { Dividers.Dashes() } }), ("Auto", button), ("*", new Grid { Children = { Dividers.Dashes() } }));
    }
}

/// <summary>The live row at the end of the thread.</summary>
internal static class EndRows
{
    public static FrameworkElement Working(TimelineWorkingRow w, string thread, AppServices services)
    {
        var from = Environment.TickCount64;
        long? Elapsed(double _) => Math.Max(0, (w.startedAtMs is { } at ? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - at : Environment.TickCount64 - from) / 1000);
        FrameworkElement row = w.mode switch
        {
            TimelineWorkingMode.LastSeen => Kit.Row(7, Kit.Icon(AppIcon.Clock, 13, "TextDim"), Kit.Text(w.label, 13.5, "TextMuted")).Named(w.label),
            TimelineWorkingMode.Activity => new ActivityRow(w.label, w.detail ?? "", Elapsed),
            _ => Kit.Line(8, ("Auto", new WorkingRow(w.indicator.ToString().ToLowerInvariant(), Math.Abs(thread.GetHashCode() % 97), Elapsed)),
                ("*", w.detail is { Length: > 0 } step ? Kit.Text("· " + step, 13, "TextDim").Id("fd.thread.workingDetail") : null)),
        };
        row.MinHeight = 28;
        return row.Id("fd.thread.working");
    }

    /// <summary>The thread makes room in its context.</summary>
    public static StackPanel Compacting() => Kit.Column(4, ToolRows.Lifecycle("arrow.down.right.and.arrow.up.left", Texts.Timeline_CompactingContext, null, null),
        Kit.Row(7, new ProgressRing { Width = 13, Height = 13, MinWidth = 0, MinHeight = 0 }, Kit.Text(Texts.Timeline_Compacting, 12.5, "TextMuted")));
}

/// <summary>"Worked for 3m 5s", its figures, and the steps behind it (WorkedForRow, TimelineWorkSummary.swift).</summary>
internal sealed partial class WorkRow : UserControl, IRowView
{
    private readonly AppServices services;
    private readonly ThreadPageViewModel page;
    private readonly bool readOnly;
    private readonly TextBlock label = Kit.Text("", 14, "TextMuted");
    private readonly ContentPresenter figures = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly RoleIcon chevron = Kit.Icon(AppIcon.Next, 11, "TextDim");
    private readonly SoftButton head;
    private readonly StackPanel steps = new() { Spacing = 10 };
    private readonly Border body;
    private readonly List<(string Id, string Type, FrameworkElement View)> views = [];
    private TimelineWork work = null!;
    private TimelineWorkStats? shown;

    public WorkRow(AppServices services, ThreadPageViewModel page, ConversationRow row, bool readOnly)
    {
        (this.services, this.page, this.readOnly) = (services, page, readOnly);
        IsTabStop = false;
        head = new SoftButton
        {
            Padding = new Thickness(0, 6, 0, 6), HoverFill = Tokens.Clear, CornerRadius = new CornerRadius(4), HorizontalAlignment = HorizontalAlignment.Left, Content = Kit.Row(8, label, figures, chevron),
        }.Does(() => page.OpenWork(work, !work.open)).Id("fd.thread.fold");
        body = new Border { BorderBrush = Tokens.Brush("Divider"), BorderThickness = new Thickness(1, 0, 0, 0), Padding = new Thickness(11, 0, 0, 0), Margin = new Thickness(0, 4, 0, 4), Child = steps.Named(Texts.Fold_ToolCalls) }.Shown(false);
        Content = Kit.Column(0, head, body);
        this.EverySecond(Tick);
        Take(row);
        if (work.open) Motion.Turn(chevron, 90);
    }

    public bool Take(ConversationRow row)
    {
        if (row.Work is not { } next) return false;
        var opened = work is not null && next.open != work.open;
        work = next;
        Tick();
        // An open fold of a running turn changes with each step: the views of the others stay.
        Steps(row.Steps);
        body.Shown(work.open);
        if (opened) Motion.Turn(chevron, work.open ? 90 : 0);
        if (opened && work.open) Motion.FadeIn(body);
        head.State(work.open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        if (work.stats != shown)
        {
            shown = work.stats;
            figures.Content = work.showsStats ? Figures(work.stats) : null;
        }
        return true;
    }

    /// <summary>The time of a turn that runs goes on between two steps.</summary>
    private void Tick()
    {
        var words = work.label;
        if (work is { running: true, showsTime: true } && page.Working?.startedAtMs is { } from)
        {
            words = Rust.TimelineWorkedLabel(true, Math.Max(work.durationMs, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - from), services.Prefs.Text("fondation.theme") == "codex" ? TimelineTheme.Codex : TimelineTheme.Fondation);
        }
        if (label.Text == words) return;
        label.Text = words;
        head.Named(words);
    }

    private void Steps(IReadOnlyList<TimelineEntry> next)
    {
        for (var i = 0; i < next.Count; i++)
        {
            var item = next[i];
            if (i < views.Count && views[i].Id == item.Id && views[i].Type == item.Type) { (views[i].View as ITimelineRow)?.Update(item); continue; }
            var view = services.Registry.RowOf(new RowContext(services, page.ThreadId ?? "", item) { ReadOnly = readOnly, Page = page });
            if (i < views.Count) (views[i], steps.Children[i]) = ((item.Id, item.Type, view), view);
            else
            {
                views.Add((item.Id, item.Type, view));
                steps.Children.Add(view);
            }
        }
        while (views.Count > next.Count)
        {
            views.RemoveAt(views.Count - 1);
            steps.Children.RemoveAt(steps.Children.Count - 1);
        }
    }

    private static StackPanel? Figures(TimelineWorkStats s)
    {
        TextBlock Number(string text, string brush = "TextDim") => Kit.Text(text, 12, brush, mono: true);
        StackPanel? Part(bool there, AppIcon icon, string name, string brush, params TextBlock?[] texts) => !there ? null : Kit.Row(4, [Kit.Icon(icon, 12, brush), .. texts]).Named(name);
        static string Words(uint n, string one, string many) => (n == 1 ? one : many).Fill(("n", n));
        var row = Kit.Row(8,
            Part(s.commands > 0, AppIcon.Terminal, Words(s.commands, Texts.Row_Command, Texts.Row_Commands), "TextDim", Number(s.commands.ToString())),
            Part(s.tools > 0, AppIcon.Wrench, Words(s.tools, Texts.Row_Tool, Texts.Row_Tools), "TextDim", Number(s.tools.ToString())),
            Part(s.files > 0, AppIcon.File, (s.files == 1 ? Texts.Row_FileOne : Texts.Row_Files).Fill(("n", s.files), ("a", s.added), ("r", s.removed)), "TextDim", Number(s.files.ToString()), s.added > 0 ? Number("+" + s.added, "Added") : null,
                s.removed > 0 ? Number("\u2212" + s.removed, "Removed") : null),
            Part(s.failed > 0, AppIcon.Error, Texts.Row_FailedCount.Fill(("n", s.failed)), "Removed", Number(s.failed.ToString(), "Removed")));
        return row.Children.Count == 0 ? null : row;
    }
}
