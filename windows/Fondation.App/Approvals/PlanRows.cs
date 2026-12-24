using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Documents;
using Fondation.App.Markdown;
using Fondation.App.Navigation;
using Fondation.App.Platform;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;
using TimelineEntry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Approvals;

/// <summary>A plan to approve (ProposedPlanCard): its text, folded when it is long, and Approve and run, Revise.</summary>
internal sealed partial class ProposedPlanRow : UserControl, ITimelineRow
{
    private const double Cut = 240;
    private readonly RowContext context;
    private readonly ContentPresenter status = new() { VerticalAlignment = VerticalAlignment.Center }, buttons = new();
    private readonly TextBlock title = Kit.Text("", 13, "Text", FontWeights.SemiBold);
    private readonly MarkdownView text;
    private readonly ScrollViewer window;
    private readonly Border veil = new() { Height = Cut * 0.25, VerticalAlignment = VerticalAlignment.Bottom, IsHitTestVisible = false };
    private readonly SoftButton toggle;
    private TimelineProposedPlan? plan;
    private bool open;
    private bool? decided;

    public ProposedPlanRow(RowContext c)
    {
        context = c;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        text = new MarkdownView(new MarkdownContext(c.Services, c.ThreadId, c.Item.Id), 13);
        // Cut to a height without squeezing the text: a scroller that does not scroll.
        window = new ScrollViewer { Content = text, VerticalScrollMode = ScrollMode.Disabled, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Hidden, IsTabStop = false };
        var chevron = Kit.Icon(AppIcon.Expand, 10, "TextMuted");
        toggle = new SoftButton
        {
            MinHeight = 24, HoverFill = Tokens.Clear, Padding = new Thickness(0), HorizontalAlignment = HorizontalAlignment.Left, Content = Kit.Row(4, Kit.Text(Texts.Proposed_Expand, 12, "TextMuted", FontWeights.Medium), chevron),
        }.Does(() => { open = !open; Motion.Turn(chevron, open ? 180 : 0); Fold(); }).Id("fd.plan.expand");
        SoftButton more = null!;
        more = SoftButton.OfIcon(AppIcon.More, Texts.Proposed_Actions, () => Menu(more), 24, 13).Id("fd.plan.actions");
        var head = Kit.Line(8, ("Auto", Rows.Symbol("list.bullet.clipboard", 15, "Claude")), ("*", title), ("Auto", status), ("Auto", more));
        Content = new Grouped(Kit.Box(Kit.Column(10, head, new Grid { Children = { window, veil } }, toggle, buttons), "WarmCard", "CardBorder", 12, new Thickness(14))).Named(Texts.Proposed_Title, "fd.plan.proposed");
        this.While(() => { Tokens.Changed += Paint; Paint(); }, () => Tokens.Changed -= Paint);
        Update(c.Item);
    }

    public void Update(TimelineEntry item)
    {
        if (item.Card is not TimelineCard.ProposedPlan { plan: var next } || next == plan) return;
        if (plan?.markdown != next.markdown) text.Set(next.markdown, false);
        plan = next;
        title.Text = next.title;
        toggle.Shown(next.isLong);
        Fold();
        Decision();
    }

    private void Decision()
    {
        var approved = plan!.approved ?? decided;
        status.Content = approved is not { } yes ? null : Kit.Text(yes ? Texts.Proposed_Approved : Texts.Proposed_Revised, 11, yes ? "DoneGreen" : "DiffRed", FontWeights.SemiBold).Id("fd.plan.status");
        if (approved is not null || context.ReadOnly) { buttons.Content = null; return; }
        var run = new SoftButton
        {
            MinHeight = 28, CornerRadius = new CornerRadius(6), Padding = new Thickness(12, 0, 12, 0), Content = Kit.Text(Texts.Proposed_Approve, 13, "Text", FontWeights.Medium).With(t => t.Foreground = Tokens.Fixed(0xFFFFFF)),
        }.Colors("Claude", "Fg06").Does(() => _ = DecideAsync(true)).Named(Texts.Proposed_Approve, "fd.plan.approve");
        buttons.Content = Kit.Row(8, run, SoftButton.Action(Texts.Proposed_Revise, () => _ = DecideAsync(false)).Id("fd.plan.revise"));
    }

    /// <summary>One decision: the buttons go before the daemon says it.</summary>
    private async Task DecideAsync(bool approved)
    {
        if (decided is not null) return;
        decided = approved;
        Decision();
        if (await context.Services.Approvals!.Requests.DecidePlanAsync(context.ThreadId, context.Item.Id, approved)) return;
        decided = null;
        Decision();
    }

    private void Fold()
    {
        var cut = plan!.isLong && !open;
        window.MaxHeight = cut ? Cut : double.PositiveInfinity;
        veil.Shown(cut);
        var words = open ? Texts.Proposed_Collapse : Texts.Proposed_Expand;
        ((TextBlock)((StackPanel)toggle.Content).Children[0]).Text = words;
        toggle.Named(words);
    }

    private void Paint()
    {
        var ink = Tokens.Color("WarmCard");
        veil.Background = new LinearGradientBrush
        {
            StartPoint = new(0, 0), EndPoint = new(0, 1),
            GradientStops = { new() { Offset = 0, Color = Windows.UI.Color.FromArgb(0, ink.R, ink.G, ink.B) }, new() { Offset = 1, Color = ink } },
        };
    }

    private void Menu(FrameworkElement at)
    {
        var services = context.Services;
        var file = Rust.PlanFile(plan!.title, plan.markdown);
        var menu = new MenuFlyout();
        void Item(string words, AppIcon icon, Action run)
        {
            var i = new MenuFlyoutItem { Text = words, Icon = Kit.Icon(icon) };
            i.Click += (_, _) => run();
            menu.Items.Add(i);
        }
        Item(Texts.Proposed_Copy, AppIcon.Copy, () => services.Copy(file.text, ""));
        Item(Texts.Proposed_Download, AppIcon.Download, () => _ = WindowsFiles.SaveAsync(services, file.name, System.Text.Encoding.UTF8.GetBytes(file.text)));
        if ((context.Page ?? services.Conversation.Page).Thread?.projectId is not null) Item(Texts.Proposed_Save, AppIcon.File, () => _ = SavePlanDialog.ShowAsync(XamlRoot, services, file.name, file.text));
        menu.ShowAt(at);
    }
}

/// <summary>The steps of the agent, one plan for each turn (FPlanDeskCard).</summary>
internal sealed partial class PlanRow : GroupView
{
    public PlanRow(TimelinePlan plan, RowContext c)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var open = plan.open ?? true;
        var chevron = Kit.Icon(open ? AppIcon.Collapse : AppIcon.Expand, 10, "TextDim");
        var title = plan.place == PlanPlace.Carried ? Texts.Plan_Carried : Texts.Plan_Title;
        // Folded, it still says what the agent is on.
        var line = Kit.Line(8, ("Auto", Kit.Text(title, 13, "TextMuted")), ("*", !open && plan.currentTitle is { } now ? Kit.Text(now, 13, "Fg") : new Border()), ("Auto", Kit.Text(plan.count, 12, "TextMuted").Digits()), ("Auto", chevron))
            .With(g => g.MinHeight = 22);
        var head = new SoftButton { HoverFill = Tokens.Clear, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, Padding = new Thickness(0), Content = line }
            .Does(() => (c.Page ?? c.Services.Conversation.Page).OpenPlan(plan.planId, !open)).State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed)
            .Named(Texts.Plan_NameAndCount.Fill(("title", title), ("count", plan.count)), "fd.plan.toggle");
        head.PointerEntered += (_, _) => chevron.Foreground = Tokens.Brush("Fg");
        head.PointerExited += (_, _) => chevron.Foreground = Tokens.Brush("TextDim");
        var steps = open ? Kit.Column(0, [.. plan.steps.Select((s, i) => Step(s, plan.place == PlanPlace.Live, i == plan.steps.Count - 1))]).Pad(0, 4, 0, 0) : null;
        Content = new Border
        {
            CornerRadius = new CornerRadius(12), Background = Tokens.Brush("Fg", Tokens.Dark ? 0.025 : 0.02), BorderBrush = Tokens.Brush("Hairline"), BorderThickness = new Thickness(1), Padding = new Thickness(14, 9, 14, 9),
            Child = Kit.Column(0, head, steps),
        };
        this.Named(Texts.Plan_Title, "fd.plan.card");
    }

    private static Grouped Step(PlanStep s, bool live, bool last)
    {
        var mark = new StepIndicator(s.state switch { PlanStepState.Done => StepState.Done, PlanStepState.Active => StepState.Active, _ => StepState.Pending }, still: !live)
            .With(m => { m.Height = 16; m.VerticalAlignment = VerticalAlignment.Top; });
        var line = Kit.Line(10, ("13", mark), ("*", Kit.Text(s.title, 13, s.state switch { PlanStepState.Active => "Fg", PlanStepState.Done => "TextMuted", _ => "FgMuted" }, wrap: true)));
        line.Padding = new Thickness(0, 6, 0, 6);
        // From under this mark to the top of the next one, however tall the title is.
        var rail = last ? null : new Border { Width = 1, Background = Tokens.Brush("Fg14"), HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(6, 24, 0, -5) };
        return new Grouped(new Grid().Fill([rail, line])).Named($"{s.title}, {s.spoken}");
    }
}
