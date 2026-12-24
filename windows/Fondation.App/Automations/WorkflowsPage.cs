using Fondation.App.Automations;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.AutomationViews;

/// <summary>The page Workflows of the Labs: Runs, Questions, Definitions (WorkflowsPage of ActivityPages.swift).</summary>
internal sealed partial class WorkflowsPage : GroupView, IPageHeader, ITitleBarContent
{
    private readonly AppServices services;
    private readonly WorkflowsModel model;
    private readonly Segmented views;
    private readonly Grid header;
    private readonly ContentControl body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    private CancellationTokenSource? follow;
    private RunsView? runs;
    private QuestionsView? questions;
    private DefinitionsView? definitions;

    public WorkflowsPage(AppServices services, WorkflowsModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = true;
        UseSystemFocusVisuals = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        views = new Segmented([("runs", Texts.Workflow_Runs), ("questions", Texts.Workflow_Questions), ("definitions", Texts.Workflow_Definitions)], model.View, v => model.View = v, Texts.Workflow_How).Id("fd.workflows.view");
        header = Kit.Line(8, ("*", Kit.Text(Texts.Workflow_Title, 14, "AuFg", FontWeights.Medium).Heading(1).Named(Texts.Workflow_Crumb, "fd.workflows.title")), ("Auto", views)).Pad(4, 0, 8, 0);
        Content = Kit.Stack(0, ("Auto", Kit.Rule("AuHairline")), ("*", body)).With(g => g.Background = Tokens.Brush("Canvas"));
        this.Named(Texts.Workflow_Title, "fd.workflows");
        this.While(() => { model.Changed += Draw; services.Prefs.Changed += Pref; _ = model.FollowAsync((follow = new()).Token); Draw(); Focus(FocusState.Programmatic); }, () => { model.Changed -= Draw; services.Prefs.Changed -= Pref; follow?.Cancel(); });
        KeyDown += Pressed;
        Draw();
    }

    private void Pref(string key) { if (key == WorkflowsModel.EnabledKey) services.Post(Draw); }

    public UIElement PageHeader => header;
    public IReadOnlyList<FrameworkElement> TitleBarControls => [views];

    /// <summary>The keys of the questions, only without a modifier and outside a field.</summary>
    private void Pressed(object _, KeyRoutedEventArgs e)
    {
        if (e.Handled) return;
        if (e.Key == VirtualKey.Escape)
        {
            if (model.View == "questions" && model.LinkedItem is not null) { model.OpenLinked(null); e.Handled = true; }
            else if (model.View == "runs" && model.FromQuestion) { model.BackToQuestion(); e.Handled = true; }
            return;
        }
        if (e.OriginalSource is TextBox || new[] { VirtualKey.Control, VirtualKey.Menu, VirtualKey.Shift }.Any(ChatViews.RowSurface.Down)) return;
        var key = e.Key switch
        {
            >= VirtualKey.Number1 and <= VirtualKey.Number9 => (char)('1' + (e.Key - VirtualKey.Number1)),
            >= VirtualKey.NumberPad1 and <= VirtualKey.NumberPad9 => (char)('1' + (e.Key - VirtualKey.NumberPad1)),
            VirtualKey.R => 'r', VirtualKey.O => 'o', VirtualKey.L => 'l', _ => '\0',
        };
        if (key != '\0' && model.Key(key, e.KeyStatus.WasKeyDown)) e.Handled = true;
    }

    public static WorkflowsPage? Around(DependencyObject? at)
    {
        for (; at is not null; at = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(at)) if (at is WorkflowsPage page) return page;
        return null;
    }

    private bool HasFocus => XamlRoot is not null && Around(FocusManager.GetFocusedElement(XamlRoot) as DependencyObject) == this;

    /// <summary>What had the keyboard may go with its card: the page takes it, so that its keys go on.</summary>
    private void Draw()
    {
        var focused = HasFocus;
        Fill();
        if (focused && !HasFocus) Focus(FocusState.Programmatic);
    }

    private void Fill()
    {
        views.Value = model.View;
        views.Shown(model.Enabled);
        if (!model.Enabled) { body.Content = new EmptyState(Texts.Workflow_Off, Texts.Workflow_OffDetail, AppIcon.Workflow); return; }
        FrameworkElement now = model.View switch { "questions" => questions ??= new QuestionsView(services, model), "definitions" => definitions ??= new DefinitionsView(services, model), _ => runs ??= new RunsView(model) };
        if (!ReferenceEquals(body.Content, now)) body.Content = now;
        ((IWorkflowView)now).Draw();
    }

    internal interface IWorkflowView { void Draw(); }

    /// <summary>"Filter runs", the workflow, the kind, the order. Kept while the rows under it change.</summary>
    internal sealed partial class FilterBar : UserControl
    {
        private readonly WorkflowsModel model;
        private readonly bool kinds;
        private readonly StackPanel menus = new() { Orientation = Orientation.Horizontal, Spacing = 8 };
        private string drawn = "";

        public FilterBar(WorkflowsModel model, string placeholder, Action<string> changed, bool kinds, UIElement? trailing = null)
        {
            (this.model, this.kinds) = (model, kinds);
            IsTabStop = false;
            HorizontalContentAlignment = HorizontalAlignment.Stretch;
            var field = Fields.Text("", placeholder, double.NaN).With(f => { f.MaxWidth = 280; f.MinWidth = 120; f.TextChanged += (_, _) => changed(f.Text); }).Id("fd.workflows.filter");
            var row = new WrapRow(8);
            row.Children.Add(field.With(f => f.Width = 220));
            row.Children.Add(menus);
            Content = Kit.Line(8, ("*", row), ("Auto", trailing)).Pad(20, 10, 20, 10);
        }

        public void Draw()
        {
            var all = model.Menus;
            var state = string.Join('|', model.Workflow, model.Kind, model.OldestFirst, model.HideSkipped, string.Join(',', all.workflows), string.Join(',', all.kinds));
            if (state == drawn) return;
            drawn = state;
            menus.Children.Clear();
            SoftButton Menu(string face, string name, string id, Func<IReadOnlyList<ActivityMenuItem>> items) => Activity.Button(face, chevron: true).With(b => b.Does(() => Activity.ShowMenu(b, items()))).Named($"{name}, {face}", "fd.workflows." + id);
            static ActivityMenuItem Item(string title, bool on, Action run) => new(title, title) { Checked = on, Run = run };
            menus.Children.Add(Menu(model.Workflow.Length == 0 ? Texts.Workflow_All : model.Workflow, Texts.Workflow_One, "workflow", () =>
                [Item(Texts.Workflow_All, model.Workflow.Length == 0, () => model.Workflow = ""), .. model.Menus.workflows.Select(w => Item(w, model.Workflow == w, () => model.Workflow = w))]));
            if (kinds)
            {
                menus.Children.Add(Menu(model.Kind.Length == 0 ? Texts.Workflow_AllKinds : model.Kind, Texts.Workflow_KindName, "kind", () =>
                    [Item(Texts.Workflow_AllKinds, model.Kind.Length == 0, () => model.Kind = ""), .. model.Menus.kinds.Select(k => Item(k, model.Kind == k, () => model.Kind = k))]));
                var skip = new CheckBox { Content = Kit.Text(Texts.Workflow_HideSkipped, 13, "AuFg"), IsChecked = model.HideSkipped, MinWidth = 0, MinHeight = 0, Padding = new Thickness(6, 2, 0, 0), VerticalAlignment = VerticalAlignment.Center }.Named(Texts.Workflow_HideSkipped, "fd.workflows.skipped");
                skip.Click += (_, _) => model.HideSkipped = skip.IsChecked == true;
                menus.Children.Add(skip);
            }
            menus.Children.Add(Menu(model.OldestFirst ? Texts.Workflow_Oldest : Texts.Workflow_Newest, Texts.Workflow_Order, "order", () =>
                [Item(Texts.Workflow_Newest, !model.OldestFirst, () => model.OldestFirst = false), Item(Texts.Workflow_Oldest, model.OldestFirst, () => model.OldestFirst = true)]));
        }
    }

    /// <summary>A small button of a card.</summary>
    internal static SoftButton Small(string title, Action run, string id) => SoftButton.Action(title, run, height: 24).Id(id);

    /// <summary>"Back to question", "Back to decision", with the key that does the same.</summary>
    internal static SoftButton Back(string title, Action run, string id) => new SoftButton
    {
        MinHeight = 26, Padding = new Thickness(6, 0, 6, 0), Content = Kit.Row(5, Kit.Icon(AppIcon.Previous, 12, "AuFg"), Kit.Text(title, 12.5, "AuFg"), Kit.Box(Kit.Text(Texts.Workflow_Esc, 10.5, "AuMuted", mono: true), "AuControl", radius: 3, padding: new Thickness(4, 0, 4, 0))),
    }.Does(run).Named(title, id);

    internal static Border Card(UIElement content, string name, string id, string? tint = null)
    {
        var card = Kit.Box(content, "AuCard", "AuHairline", 8, new Thickness(12));
        if (tint is not null) (card.Background, card.BorderBrush) = (Tokens.Brush(tint, 0.06), Tokens.Brush(tint, 0.3));
        return card.Named(name, id);
    }

    internal static string Age(long at) => Rust.RelativeAge(at, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
}

/// <summary>The question that waits, wherever it shows: its choices, its reason.</summary>
internal static class QuestionCard
{
    public static Border Make(WorkflowsModel model, WorkflowWaiting w)
    {
        var (run, q) = (w.run, w.question);
        var choices = new WrapRow(6);
        for (var i = 0; i < q.choices.Count; i++)
        {
            var choice = q.choices[i];
            choices.Children.Add(WorkflowsPage.Small($"{i + 1}. {choice}", () => _ = model.AnswerAsync(run, choice), $"fd.workflows.answer.{i + 1}").Named(Texts.Workflow_AnswerName.Fill(("choice", choice))));
        }
        choices.Children.Add(WorkflowsPage.Small(Texts.Workflow_Skip, () => _ = model.ActAsync(new WorkflowCall.Skip(run.id)), "fd.workflows.skip"));
        if (w.hasLinkedItem) choices.Children.Add(WorkflowsPage.Small(Texts.Workflow_OpenLinked, () => { model.OpenLinked(w.key); model.View = "questions"; }, "fd.workflows.linked"));
        var reason = Fields.Text(model.Reasons.GetValueOrDefault(run.id, ""), Texts.Workflow_ReasonHint, double.NaN, label: Texts.Workflow_Reason).Id("fd.workflows.reason");
        reason.TextChanged += (_, _) => model.Reasons[run.id] = reason.Text;
        void Asked(string id) { if (id == run.id) reason.Focus(FocusState.Keyboard); }
        reason.While(() => model.ReasonAsked += Asked, () => model.ReasonAsked -= Asked);
        // Escape gives the keys of the page back.
        reason.KeyDown += (_, e) => { if (e.Key != VirtualKey.Escape) return; e.Handled = true; WorkflowsPage.Around(reason)?.Focus(FocusState.Programmatic); };
        return WorkflowsPage.Card(Kit.Column(8, Kit.Line(8, ("*", Kit.Text(q.title, 14, "AuFg", FontWeights.Medium, wrap: true)), ("Auto", Kit.Text($"{run.workflow} · {q.kind}", 12, "AuMuted"))), choices, reason), q.title, "fd.workflows.question." + run.id, "Amber");
    }
}

/// <summary>The cards of the runs, or one alone on the page.</summary>
internal sealed partial class RunsView : UserControl, WorkflowsPage.IWorkflowView
{
    private readonly WorkflowsModel model;
    private readonly WorkflowsPage.FilterBar filter;
    private readonly Segmented scope;
    private readonly SoftButton back;
    private readonly TextBlock link = Kit.Text(Texts.Workflow_NoLink, 12.5, "CautionText", wrap: true), problem = new() { FontSize = 12.5, TextWrapping = TextWrapping.Wrap, Foreground = Tokens.Brush("CautionText") };
    private readonly ScrollViewer list = new() { HorizontalScrollMode = ScrollMode.Disabled };
    private readonly Dictionary<string, (string State, FrameworkElement View)> cards = [];
    private string face = "";

    public RunsView(WorkflowsModel model)
    {
        this.model = model;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        problem.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = Texts.Workflow_FileProblem, FontWeight = FontWeights.Medium });
        problem.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = " " + Texts.Workflow_FileProblemRest });
        filter = new WorkflowsPage.FilterBar(model, Texts.Workflow_FilterRuns, t => model.RunText = t, false);
        scope = new Segmented([("queue", Texts.Workflow_NeedsYou), ("all", Texts.Workflow_AllRuns)], model.WaitingOnly ? "queue" : "all", v => model.WaitingOnly = v == "queue", Texts.Workflow_Scope).Id("fd.workflows.scope");
        back = WorkflowsPage.Back(Texts.Workflow_BackToQuestion, model.BackToQuestion, "fd.workflows.backToQuestion");
        Content = Kit.Stack(0, ("Auto", Kit.Line(8, ("Auto", back), ("*", new Border()), ("Auto", scope)).Pad(20, 10, 20, 0)), ("Auto", link.Pad(20, 8, 20, 0)), ("Auto", filter), ("Auto", problem.Pad(20, 0, 20, 8)), ("*", list));
    }

    public void Draw()
    {
        back.Shown(model.FromQuestion);
        scope.Value = model.WaitingOnly ? "queue" : "all";
        link.Shown(model.LinkProblem);
        problem.Shown(model.Files?.files.Any(f => f.error is not null) == true);
        filter.Draw();
        var shown = model.ShownRuns;
        void Face(string id, Func<UIElement> make)
        {
            if (face == id) return;
            face = id;
            cards.Clear();
            list.Content = make();
        }
        static TextBlock Say(string text) => Kit.Text(text, 14, "AuMuted", wrap: true).Pad(20, 20, 20, 20);
        if (!model.RunsLoaded) { Face("loading", () => Kit.Row(8, Pieces.Ring(), Kit.Text(Texts.Workflow_Loading, 13, "AuMuted")).Pad(20, 20, 20, 20)); return; }
        if (model.Failed) { Face("failed", () => new EmptyState(Texts.Workflow_LoadFailed, Texts.Workflow_LoadFailedDetail, AppIcon.Warning, action: (Texts.Workflow_Retry, () => _ = model.LoadAsync())).Pad(20, 40, 20, 40)); return; }
        if (model.Runs.Count == 0) { Face("none", () => new EmptyState(Texts.Workflow_NoRuns, Texts.Workflow_NoRunsDetail, AppIcon.Workflow).Pad(20, 40, 20, 40)); return; }
        var one = model.Runs.Find(r => r.id == model.FocusedRun);
        if (one is null && shown.Count == 0)
        {
            var waits = model.WaitingOnly && model.RunText.Length == 0;
            Face(waits ? "waits" : "match", () => Say(waits ? Texts.Workflow_NothingWaits : Texts.Workflow_NoMatch));
            return;
        }
        IReadOnlyList<WorkflowRun> runs = one is null ? shown : [one];
        Face(one is null ? "list" : "one:" + one.id, () => one is null ? new StackPanel { Spacing = 8, Margin = new Thickness(20, 0, 20, 20) }
            : Kit.Column(8, SoftButton.OfIcon(AppIcon.GoBack, Texts.Workflow_BackToList, () => model.Focus(null), rest: "AuMuted").With(b => b.HorizontalAlignment = HorizontalAlignment.Left).Id("fd.workflows.backToList"), new StackPanel()).Pad(20, 0, 20, 20).Named(Texts.Workflow_PickedRun));
        var place = one is null ? (StackPanel)list.Content : (StackPanel)((StackPanel)list.Content).Children[1];
        // A card is made again only when it says something else: the reason someone types stays.
        var views = new List<FrameworkElement>();
        foreach (var r in runs)
        {
            var open = one is not null || model.OpenRun == r.id;
            var state = $"{open}{r.status}{r.step}{r.transcript.Count}{r.updatedMs}{WorkflowsPage.Age(r.startedMs)}{model.Files?.files.Any(f => f.file == r.file)}{r.openQuestion?.title}{(open && r.transcript.Count > 0 ? WorkflowsPage.Age(r.transcript[^1].atMs) : "")}";
            if (!cards.TryGetValue(r.id, out var made) || made.State != state) cards[r.id] = made = (state, Card(r, open, one is not null));
            views.Add(made.View);
        }
        if (place.Children.SequenceEqual(views)) return;
        place.Children.Clear();
        foreach (var v in views) place.Children.Add(v);
    }

    private Border Card(WorkflowRun r, bool open, bool alone)
    {
        var icon = r.status switch { "waiting" => Kit.Icon(AppIcon.Question, 15, "CautionText"), "completed" => Kit.Icon(AppIcon.CheckCircle, 15, "AuMuted"), _ => Kit.Icon(AppIcon.TaskOpen, 15, "AuMuted") };
        void Act(WorkflowCall call) => _ = model.ActAsync(call);
        var listed = model.Files?.files.Any(f => f.file == r.file) == true;
        var buttons = new WrapRow(6);
        void Add(SoftButton? b) { if (b is not null) buttons.Children.Add(b); }
        Add(r.canStop ? WorkflowsPage.Small(Texts.Workflow_Stop, () => Act(new WorkflowCall.Stop(r.id)), "fd.workflows.stop") : null);
        Add(r.canResume ? WorkflowsPage.Small(Texts.Workflow_Resume, () => Act(new WorkflowCall.Resume(r.id)), "fd.workflows.resume") : null);
        Add(r.canCancel ? WorkflowsPage.Small(Texts.Workflow_Cancel, () => Act(new WorkflowCall.Cancel(r.id)), "fd.workflows.cancel") : null);
        if (!alone)
        {
            Add(WorkflowsPage.Small(open ? Texts.Workflow_BackToRuns : Texts.Workflow_OpenRun, () => model.ToggleRun(r.id), "fd.workflows.open"));
            Add(SoftButton.OfIcon(AppIcon.Maximize, Texts.Workflow_OwnPage, () => model.Focus(r.id), 24, 13, "AuMuted").Id("fd.workflows.own"));
        }
        Add(WorkflowsPage.Small(Texts.Workflow_OpenFile, () => model.OpenFile(r.file), "fd.workflows.file").With(b => { b.IsEnabled = listed; b.Opacity = listed ? 1 : 0.5; }));
        var column = Kit.Column(8, Kit.Line(8, ("Auto", icon), ("Auto", Kit.Text(r.workflow, 14, "AuFg", FontWeights.Medium)), ("*", Kit.Text(r.statusLabel, 12, "AuMuted").Named(Texts.Workflow_Status.Fill(("status", r.statusLabel)))), ("Auto", Kit.Text(WorkflowsPage.Age(r.startedMs), 12, "AuMuted"))), buttons);
        if (r.status == "failed") column.Children.Add(Pause(r));
        if (open)
        {
            var story = Kit.Column(8, Kit.Text(Texts.Workflow_Story, 12, "AuMuted", FontWeights.Medium).Heading(3));
            foreach (var e in r.transcript) story.Children.Add(Kit.Line(8, ("44", Kit.Text(WorkflowsPage.Age(e.atMs), 11, "AuMuted").With(t => t.VerticalAlignment = VerticalAlignment.Top)), ("*", Kit.Text(e.text, 13, "AuFg", wrap: true))));
            column.Children.Add(story.Named(Texts.Workflow_TheRun, "fd.workflows.story"));
            if (r.openQuestion is { } q) column.Children.Add(QuestionCard.Make(model, new WorkflowWaiting(r, q, $"{r.id}#{q.step}", q.threadId is not null || r.subject is not null, "")));
        }
        return WorkflowsPage.Card(column, Texts.Workflow_Run.Fill(("name", r.workflow)), "fd.workflows.run." + r.id);
    }

    /// <summary>"Why it paused": its second line counts down.</summary>
    private Border Pause(WorkflowRun r)
    {
        static long Now() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var p = Rust.WorkflowPause(r, Now())!;
        var line = Kit.Text(p.line, 12, "AuMuted", wrap: true);
        var resume = WorkflowsPage.Small(Texts.Workflow_Resume, () => _ = model.ActAsync(new WorkflowCall.Resume(r.id)), "fd.workflows.pause.resume").With(b => { b.IsEnabled = p.canResume; b.Opacity = p.canResume ? 1 : 0.5; });
        var card = WorkflowsPage.Card(Kit.Column(6, Kit.Text(Texts.Workflow_WhyPaused, 12, "AuMuted", FontWeights.Medium),
            Kit.Line(8, ("Auto", Kit.Icon(AppIcon.FailedCircle, 14, "ToneDanger").With(i => i.VerticalAlignment = VerticalAlignment.Top)), ("*", Kit.Column(2, Kit.Text(p.title, 13, "AuFg", FontWeights.Medium, wrap: true), line)), ("Auto", resume)),
            r.detail is { } d ? Kit.Text(d, 13, "AuFg", wrap: true).With(t => t.IsTextSelectionEnabled = true).Pad(0, 6, 0, 0) : null, p.keeps ? Kit.Text(Texts.Workflow_Kept, 12, "AuMuted", wrap: true) : null), Texts.Workflow_WhyPaused, "fd.workflows.pause", "ToneDanger");
        Motion.Every(card, TimeSpan.FromSeconds(1), () => { if (Rust.WorkflowPause(r, Now()) is { } now) line.Text = now.line; });
        return card;
    }
}

/// <summary>The questions that wait, then those that are over.</summary>
internal sealed partial class QuestionsView : UserControl, WorkflowsPage.IWorkflowView
{
    private readonly AppServices services;
    private readonly WorkflowsModel model;
    private readonly WorkflowsPage.FilterBar filter;
    private readonly StackPanel waiting = new() { Spacing = 8 }, answered = new() { Spacing = 8 };
    private string shownWaiting = "?", shownAnswered = "?";

    public QuestionsView(AppServices services, WorkflowsModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        var keys = SoftButton.OfIcon(AppIcon.Keyboard, Texts.Workflow_Keys, rest: "AuMuted").Id("fd.workflows.keys");
        keys.Flyout = new Flyout { Content = Legend() };
        filter = new WorkflowsPage.FilterBar(model, Texts.Workflow_FilterQuestions, t => model.QuestionText = t, true, keys);
        Content = Kit.Stack(0, ("Auto", filter), ("*", new ScrollViewer { HorizontalScrollMode = ScrollMode.Disabled, Content = Kit.Column(16, waiting, answered).Pad(20, 0, 20, 20) }));
    }

    private static StackPanel Legend()
    {
        (string Key, string What)[] rows =
            [(Texts.Workflow_KeyDigits, Texts.Workflow_KeyAnswer), ("r", Texts.Workflow_KeyReason), ("o", Texts.Workflow_KeyRead), ("l", Texts.Workflow_KeyLinked), ("esc", Texts.Workflow_KeyBack), ("tab", Texts.Workflow_KeyTab)];
        return Kit.Column(6, [Kit.Text(Texts.Workflow_Keys, 13, "AuFg", FontWeights.SemiBold), .. rows.Select(r => Kit.Row(8, Kit.Box(Kit.Text(r.Key, 11.5, "AuFg", mono: true).With(t => t.HorizontalAlignment = HorizontalAlignment.Center), "AuControl", radius: 4, padding: new Thickness(0, 1, 0, 1)).With(b => b.MinWidth = 34), Kit.Text(r.What, 12.5, "AuMuted")))]);
    }

    public void Draw()
    {
        filter.Draw();
        var q = model.Questions;
        var linked = model.LinkedItem;
        var now = $"{linked}|{q.empty}|{string.Join('|', q.waiting.Select(w => w.key + w.question.title + (w.key == linked ? Thread(w)?.updatedAtMs : 0)))}";
        if (now != shownWaiting)
        {
            shownWaiting = now;
            waiting.Children.Clear();
            waiting.Children.Add(Kit.Text(Texts.Workflow_Waiting, 12, "AuMuted", FontWeights.Medium).Heading(2));
            if (q.empty is { } none) waiting.Children.Add(Kit.Text(none, 14, "AuMuted").Id("fd.workflows.empty"));
            // It was answered or taken back elsewhere while its item was read.
            if (linked is not null && q.waiting.All(w => w.key != linked)) waiting.Children.Add(Kit.Row(8, Kit.Text(Texts.Workflow_NotListed, 12.5, "CautionText"), WorkflowsPage.Small(Texts.Workflow_Dismiss, () => model.OpenLinked(null), "fd.workflows.dismiss")));
            foreach (var w in q.waiting) waiting.Children.Add(w.key == linked ? Item(w) : QuestionCard.Make(model, w));
        }
        now = string.Join('|', q.answered.Select(a => a.title + a.state));
        if (now == shownAnswered) return;
        shownAnswered = now;
        answered.Children.Clear();
        if (q.answered.Count == 0) return;
        answered.Children.Add(Kit.Text(Texts.Workflow_Answered, 12, "AuMuted", FontWeights.Medium).Heading(2));
        foreach (var a in q.answered) answered.Children.Add(Kit.Line(12, ("*", Kit.Text(a.title, 13, "AuFg")), ("Auto", Kit.Text(a.state, 13, "AuMuted"))));
    }

    private ThreadView? Thread(WorkflowWaiting w) => services.Facts.Thread(w.question.threadId);

    /// <summary>What the question is about: the thread of the agent, else the issue or the pull request of the run.</summary>
    private Border Item(WorkflowWaiting w)
    {
        var column = Kit.Column(10, Kit.Line(6, ("Auto", WorkflowsPage.Back(Texts.Workflow_BackToDecision, () => model.OpenLinked(null), "fd.workflows.backToDecision")), ("*", Kit.Text(w.linkedTitle, 12, "AuMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Right))));
        SoftButton Open(string title, Action run) => WorkflowsPage.Small(title, run, "fd.workflows.openItem").With(b => b.HorizontalAlignment = HorizontalAlignment.Left);
        if (w.question.threadId is { } id)
        {
            var t = Thread(w);
            column.Children.Add(Kit.Text(t?.title ?? Texts.Workflow_AgentThread, 14, "AuFg", FontWeights.Medium, wrap: true));
            if (t is not null) column.Children.Add(Kit.Text(Shell.ThreadStatuses.IsWorking(t.status) ? Texts.Workflow_Working : t.status == "awaiting_input" ? Texts.Workflow_ThreadWaiting : WorkflowsPage.Age(t.updatedAtMs), 12, "AuMuted"));
            column.Children.Add(Open(Texts.Workflow_OpenThread, () => services.Shell.Open(id)));
        }
        else if (w.run.subject is { } s)
        {
            column.Children.Add(Kit.Text(s.label, 14, "AuFg", FontWeights.Medium, wrap: true));
            column.Children.Add(Open(s.isPullRequest ? Texts.Workflow_OpenPr : Texts.Workflow_OpenIssue, () => { if (s.isPullRequest) GitViews.ForgeRoute.Pull?.Invoke(s.number, ""); else GitViews.ForgeRoute.Issue?.Invoke(s.number); }));
        }
        return WorkflowsPage.Card(column, Texts.Workflow_PickedQuestion, "fd.workflows.item");
    }
}

/// <summary>The files, and the editor of one.</summary>
internal sealed partial class DefinitionsView : UserControl, WorkflowsPage.IWorkflowView
{
    private readonly AppServices services;
    private readonly WorkflowsModel model;
    private readonly StackPanel files = new() { Spacing = 4 }, buttons = new() { Orientation = Orientation.Horizontal, Spacing = 8 }, notes = new() { Spacing = 4 };
    private readonly TextBox name = Fields.Text("", Texts.Workflow_FileName, 220).Id("fd.workflows.fileName");
    private readonly TextBox editor;
    private readonly TextBlock unsaved = Kit.Text(Texts.Workflow_Unsaved, 12, "AuMuted").Id("fd.workflows.unsaved"), status = Kit.Text("", 12, "AuMuted", wrap: true).Id("fd.workflows.status"), folder = Kit.Text("", 11, "AuMuted", wrap: true).With(t => t.IsTextSelectionEnabled = true);
    private SoftButton? save, drop;
    private string shownFiles = "?", shownButtons = "?";
    private bool filling, copied;

    public DefinitionsView(AppServices services, WorkflowsModel model)
    {
        (this.services, this.model) = (services, model);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        editor = new TextBox { FontFamily = Families.Mono, FontSize = 12.5, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, IsSpellCheckEnabled = false, VerticalAlignment = VerticalAlignment.Stretch, CornerRadius = new CornerRadius(8), Padding = new Thickness(8), MinHeight = 160 }.Named(Texts.Workflow_Editor, "fd.workflows.editor");
        ScrollViewer.SetVerticalScrollBarVisibility(editor, ScrollBarVisibility.Auto);
        editor.TextChanged += (_, _) => { if (filling) return; model.Draft = editor.Text.Replace("\r\n", "\n").Replace('\r', '\n'); State(); };
        name.TextChanged += (_, _) => { if (filling) return; model.FileName = name.Text; State(); };
        foreach (var t in new[] { unsaved, status }) AutomationProperties.SetLiveSetting(t, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        KeyDown += (sender, e) => { if (e.Key == VirtualKey.S && ChatViews.RowSurface.Down(VirtualKey.Control)) { e.Handled = true; _ = model.SaveAsync(); } };
        var left = new ScrollViewer { Content = files, Padding = new Thickness(16), Width = 240 };
        var bar = new WrapRow(8);
        bar.Children.Add(name);
        bar.Children.Add(buttons);
        Content = Kit.Line(0, ("Auto", left), ("Auto", new Border { Width = 1, Background = Tokens.Brush("AuHairline") }),
            ("*", Kit.Stack(8, ("Auto", bar), ("Auto", notes), ("Auto", unsaved), ("Auto", status), ("*", editor), ("Auto", folder)).Pad(16, 16, 16, 16)));
    }

    public void Draw()
    {
        var list = model.Files?.files ?? [];
        var now = $"{model.Failed}|{model.Files is null}|{model.Picked}|{string.Join('|', list.Select(f => f.file + (f.error is null)))}";
        if (now != shownFiles)
        {
            shownFiles = now;
            files.Children.Clear();
            files.Children.Add(SoftButton.Action(Texts.Workflow_NewFile, () => _ = PickAsync(null), icon: AppIcon.Add).With(b => b.HorizontalAlignment = HorizontalAlignment.Left).Id("fd.workflows.newFile"));
            if (model.Failed) files.Children.Add(Kit.Text(Texts.Workflow_FilesFailed, 12, "CautionText", FontWeights.Medium, wrap: true));
            else if (model.Files is null) files.Children.Add(Kit.Text(Texts.Workflow_FilesLoading, 12, "AuMuted", wrap: true));
            foreach (var f in list)
            {
                var on = f.file == model.Picked;
                files.Children.Add(SoftButton.OfRow(Kit.Line(6, ("Auto", f.error is null ? Kit.Icon(AppIcon.File, 14, "AuMuted") : Kit.Icon(AppIcon.Warning, 14, "CautionText")), ("*", Kit.Text(f.file, 13, "AuFg"))), () => _ = PickAsync(f.file), radius: 6)
                    .Colors(on ? "AuControl" : null, "AuFgHover").With(b => b.Padding = new Thickness(6, 0, 6, 0)).Named(f.file, "fd.workflows.file." + f.file).State(on ? "selected" : ""));
            }
        }
        var current = model.Current;
        now = $"{current?.file}|{current?.error}|{model.RunsText}|{copied}|{model.Files is null && !model.Failed}";
        if (now != shownButtons)
        {
            shownButtons = now;
            buttons.Children.Clear();
            void Add(SoftButton b) => buttons.Children.Add(b);
            Add(save = SoftButton.Action(Texts.Workflow_Save, () => _ = model.SaveAsync(), prominent: true).Tip("Ctrl+S").Id("fd.workflows.save"));
            drop = null;
            if (current is not null)
            {
                Add(SoftButton.Action(Texts.Workflow_RunNow, () => _ = model.StartAsync()).With(b => { b.IsEnabled = current.error is null; b.Opacity = b.IsEnabled ? 1 : 0.5; }).Id("fd.workflows.run"));
                Add(SoftButton.Action(Texts.Workflow_CopyPath, () => { copied = services.Copy(current.path, ""); Draw(); }).Id("fd.workflows.copy"));
                Add(SoftButton.Action(Texts.Workflow_Delete, () => _ = DeleteAsync(current.file), destructive: true).Named(Texts.Workflow_DeleteFile, "fd.workflows.delete"));
            }
            notes.Children.Clear();
            if (current is not null) notes.Children.Add(Kit.Text(current.error is null ? model.RunsText : Texts.Workflow_NotLoaded, 12, current.error is null ? "AuMuted" : "CautionText", wrap: true));
            if (current?.error is { } why) notes.Children.Add(Kit.Text(why, 11.5, "CautionText", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true));
            if (copied) notes.Children.Add(Kit.Text(Texts.Workflow_Copied, 12, "AuMuted"));
            if (model.Files is null && !model.Failed) notes.Children.Add(Kit.Text(Texts.Workflow_EditorLoading, 13, "AuMuted"));
            if (current is not null) notes.Children.Add(drop = SoftButton.Action(Texts.Workflow_Drop, model.DropChanges, height: 24).With(b => b.HorizontalAlignment = HorizontalAlignment.Left).Id("fd.workflows.drop"));
        }
        filling = true;
        if (name.Text != model.FileName) name.Text = model.FileName;
        if (editor.Text.Replace("\r\n", "\n").Replace('\r', '\n') != model.Draft) editor.Text = model.Draft.Replace("\n", "\r\n");
        filling = false;
        folder.Text = model.Files is { } all ? Texts.Workflow_Folder.Fill(("dir", all.dir)) : "";
        State();
    }

    private void State()
    {
        unsaved.Shown(model.Dirty);
        status.Text = model.Status;
        status.Shown(status.Text.Length > 0);
        if (save is not null) { save.IsEnabled = model.FileName.Trim().Length > 0; save.Opacity = save.IsEnabled ? 1 : 0.5; }
        if (drop is not null) { drop.IsEnabled = model.Dirty; drop.Opacity = model.Dirty ? 1 : 0.5; }
    }

    private async Task PickAsync(string? file)
    {
        if (file is not null && file == model.Picked) return;
        if (model.Dirty && !await Dialogs.AskAsync(XamlRoot, Texts.Workflow_LeaveTitle, "", Texts.Workflow_Leave, true)) return;
        copied = false;
        model.Pick(file);
    }

    private async Task DeleteAsync(string file)
    {
        if (await Dialogs.AskAsync(XamlRoot, Texts.Workflow_DeleteTitle.Fill(("file", file)), Texts.Workflow_DeleteDetail, Texts.Workflow_Delete, true)) await model.DeleteAsync();
    }
}
