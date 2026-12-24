using Fondation.App.Automations;
using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Documents;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using uniffi.fondation_client_core;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace Fondation.App.AutomationViews;

/// <summary>The steps, what waits for a look, the queue of the night, four figures (AutomationOverviewTab).</summary>
internal static class OverviewTab
{
    public static FrameworkElement Make(AppServices services, AutomationsModel model, AutomationDetail d, Action<AutomationRunItem> open)
    {
        var id = d.automation.id;
        var review = d.review.Select(i => (UIElement)Review(services, model, id, i, open)).ToList();
        if (review.Count == 0) review.Add(Pieces.EmptyRow(Texts.Automation_ReviewNone));
        var one = d.automation.scope is AutomationScope.Projects { projectIds.Count: 1 };
        var queue = QueueRows.Make(services, model, d, !one, false);
        return Kit.Column(18, Pipeline(),
            Kit.Column(0, Pieces.SectionHead(Texts.Automation_Review, d.review.Count, d.review.Count == 0 ? "" : Texts.Automation_LastNight), Pieces.Card(review).Id("fd.automation.review")),
            Kit.Column(0, Pieces.SectionHead(Texts.Automation_Tonight, d.queue.Count, d.queue.Count > 1 ? Texts.Automation_Drag : ""),
                d.queue.Count == 0 ? Pieces.Card([Pieces.EmptyRow(Texts.Automation_QueueNone.Fill(("label", d.automation.settings.label)))]) : queue),
            Stats(d.stats));
    }

    private static Border Pipeline()
    {
        (AppIcon Icon, string Title)[] steps =
        [
            (AppIcon.Issue, Texts.Automation_StepWatch), (AppIcon.Branch, Texts.Automation_StepWorktree), (AppIcon.Sparkle, Texts.Automation_StepFix), (AppIcon.CheckCircle, Texts.Automation_StepTests),
            (AppIcon.Image, Texts.Automation_StepScreens), (AppIcon.File, Texts.Automation_StepPdf), (AppIcon.PullDraft, Texts.Automation_StepPr),
        ];
        var row = new WrapRow(5);
        for (var i = 0; i < steps.Length; i++)
        {
            var step = Kit.Box(Kit.Row(6, Kit.Icon(steps[i].Icon, 12, "Text"), Kit.Text(steps[i].Title, 11.5, "Text", FontWeights.Medium)), radius: 7, padding: new Thickness(8, 4, 8, 4)).With(b => b.Background = Tokens.Brush("Pill", 0.75));
            row.Children.Add(i == 0 ? step : Kit.Row(5, Kit.Icon(AppIcon.GoForward, 10, "TextDim"), step));
        }
        return Kit.Box(row, "CardBg", "Hairline", 10, new Thickness(12, 10, 12, 10)).Id("fd.automation.steps");
    }

    private static HoverRow Review(AppServices services, AutomationsModel model, string id, AutomationRunItem i, Action<AutomationRunItem> open)
    {
        void Pr() => services.OpenLink(i.prUrl!);
        void Retry() => _ = model.DoAsync(id, new AutomationCall.Retry(id, i.id));
        void Dismiss() => _ = model.DismissAsync(id, i.id);
        var done = SoftButton.OfIcon(AppIcon.Check, Texts.Automation_Reviewed, Dismiss, 20, 12, "TextMuted").Id("fd.automation.reviewed." + i.number);
        var line = Kit.Line(8, ("Auto", Pieces.Number(i.number)), ("*", Kit.Column(2, Kit.Text(i.title, 13, "Fg", FontWeights.SemiBold), Kit.Text(i.reviewLine, 11.5, "TextMuted"))), ("Auto", Pieces.Tag(i.outcome)),
            ("Auto", i.hasReport ? Pieces.Button(i.hasPdf ? Texts.Automation_Pdf : Texts.Automation_Report, () => open(i), id: "fd.automation.report." + i.number) : null),
            ("Auto", i.prUrl is not null ? Pieces.Button(Texts.Automation_Pr, Pr, true, "fd.automation.pr." + i.number) : null),
            ("Auto", i.outcome is AutomationItemStatus.Failed or AutomationItemStatus.Blocked ? Pieces.Button(Texts.Automation_Retry, Retry, id: "fd.automation.retry." + i.number).Tip(Texts.Automation_RetryTip) : null), ("Auto", done));
        var row = new HoverRow(line, new Thickness(12, 9, 12, 9), done).Named($"#{i.number} {i.title}, {i.reviewLine}", "fd.automation.item." + i.number);
        row.ContextFlyout = Activity.Menu([
            .. i.hasReport ? [new ActivityMenuItem("report", Texts.Automation_OpenReport) { Run = () => open(i) }] : Array.Empty<ActivityMenuItem>(),
            .. i.prUrl is not null ? [new ActivityMenuItem("pr", Texts.Automation_OpenPr) { Run = Pr }] : Array.Empty<ActivityMenuItem>(),
            .. IsLink(i.url) ? [new ActivityMenuItem("issue", Texts.Automation_OpenIssue) { Run = () => services.OpenLink(i.url) }] : Array.Empty<ActivityMenuItem>(),
            new("retry", Texts.Automation_RetryTonight) { Run = Retry, SeparatorBefore = true }, new("reviewed", Texts.Automation_Reviewed) { Run = Dismiss }]);
        return row;
    }

    internal static bool IsLink(string url) => Uri.TryCreate(url, UriKind.Absolute, out var u) && u.Scheme is "http" or "https";

    private static Grid Stats(AutomationStats s) => Kit.Line(8, ("*", Tile(Texts.Automation_FixedWeek, s.fixedThisWeek.ToString())), ("*", Tile(Texts.Automation_Success, Rust.AutomationPercentText(s.successRate))),
        ("*", Tile(Texts.Automation_Average, Rust.AutomationMinutesText(s.avgMinutes))), ("*", Tile(Texts.Automation_Cost, Rust.AutomationCostText(s.costLastNight))));

    private static Border Tile(string name, string value) =>
        Kit.Box(Kit.Column(3, Kit.Text(name, 11, "TextMuted"), Kit.Text(value, 17, "Fg", FontWeights.SemiBold).Digits()), "CardBg", "Hairline", 10, new Thickness(12, 10, 12, 10)).Named($"{name}: {value}");
}

/// <summary>The issues of the queue, in the order the night takes them: dragged, or moved with Alt and the arrows.</summary>
internal static class QueueRows
{
    public static ListView Make(AppServices services, AutomationsModel model, AutomationDetail d, bool showProject, bool menus)
    {
        var id = d.automation.id;
        var keys = d.queue.Select(q => q.key).ToList();
        var list = new ListView
        {
            SelectionMode = ListViewSelectionMode.None, CanReorderItems = d.queue.Count > 1, AllowDrop = d.queue.Count > 1, CanDragItems = d.queue.Count > 1, IsItemClickEnabled = false, Padding = new Thickness(0),
            Background = Tokens.Brush("CardBg"), BorderBrush = Tokens.Brush("Hairline"), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(10),
        }.Named(Texts.Automation_Tonight, "fd.automation.queue");
        ScrollViewer.SetVerticalScrollMode(list, ScrollMode.Disabled);
        ScrollViewer.SetVerticalScrollBarVisibility(list, ScrollBarVisibility.Disabled);
        for (var i = 0; i < d.queue.Count; i++) list.Items.Add(Item(services, model, id, d.queue[i], i, d.queue.Count, showProject, menus));
        list.DragItemsStarting += (_, e) => { e.Data.RequestedOperation = DataPackageOperation.Move; foreach (var o in e.Items.OfType<ListViewItem>()) o.Opacity = 0.4; };
        list.DragItemsCompleted += (_, e) => { foreach (var o in e.Items.OfType<ListViewItem>()) o.Opacity = 1; };
        // The list moves its row by itself: taken out, then put in. Once all are there, the queue gets the new order.
        list.Items.VectorChanged += (_, _) =>
        {
            if (list.Items.Count != keys.Count) return;
            var now = list.Items.OfType<ListViewItem>().Select(x => (string)x.Tag).ToList();
            if (now.Count != keys.Count || now.SequenceEqual(keys)) return;
            // A step down looks like the next row's step up: both give the same order.
            var moved = keys.Find(k => now.Where(x => x != k).SequenceEqual(keys.Where(x => x != k)));
            if (moved is null) return;
            int from = keys.IndexOf(moved), to = now.IndexOf(moved);
            list.DispatcherQueue.TryEnqueue(() => _ = model.ReorderAsync(id, from, to > from ? to + 1 : to));
        };
        return list;
    }

    private static ListViewItem Item(AppServices services, AutomationsModel model, string id, AutomationQueueItem q, int at, int count, bool showProject, bool menus)
    {
        void Up() { if (at > 0) _ = model.ReorderAsync(id, at, at - 1); }
        void Down() { if (at < count - 1) _ = model.ReorderAsync(id, at, at + 2); }
        IReadOnlyList<ActivityMenuItem> Menu() =>
        [
            .. at > 0 ? [new ActivityMenuItem("top", Texts.Automation_ToTop) { Run = () => _ = model.MoveToFrontAsync(id, q.key) }, new ActivityMenuItem("up", Texts.Automation_MoveUp) { Run = Up }] : Array.Empty<ActivityMenuItem>(),
            .. at < count - 1 ? [new ActivityMenuItem("down", Texts.Automation_MoveDown) { Run = Down }] : Array.Empty<ActivityMenuItem>(),
            .. OverviewTab.IsLink(q.url) ? [new ActivityMenuItem("github", Texts.Automation_OpenGitHub) { Run = () => services.OpenLink(q.url) }] : Array.Empty<ActivityMenuItem>(),
            new("remove", Texts.Automation_Remove) { Run = () => _ = model.RemoveFromQueueAsync(id, q.key), Destructive = true, SeparatorBefore = true },
        ];
        var more = menus ? SoftButton.OfIcon(AppIcon.More, Texts.Automation_More, null, 26, 14, "TextMuted").Id("fd.automation.queue.more." + q.number) : null;
        more?.Does(() => Activity.ShowMenu(more, Menu(), true));
        var line = Kit.Line(8, ("Auto", Kit.Icon(AppIcon.Grip, 12, "TextDim").Decorative()), ("Auto", Pieces.Number(q.number)), ("*", Kit.Text(q.title, 13, "Fg", FontWeights.Medium)),
            ("Auto", showProject ? Kit.Text(q.projectName, 11, "TextMuted") : null), ("Auto", q.attempts > 0 ? Kit.Text(Texts.Automation_Tried.Fill(("n", q.attempts)), 11, "AutoWarn") : null), ("Auto", more));
        var item = new ListViewItem
        {
            Tag = q.key, Padding = new Thickness(0),
            Content = new Border { Child = line, Padding = new Thickness(12, menus ? 5 : 9, menus ? 8 : 12, menus ? 5 : 9), BorderBrush = Tokens.Brush("Hairline"), BorderThickness = new Thickness(0, at == 0 ? 0 : 1, 0, 0) }, MinHeight = 0, MinWidth = 0, HorizontalContentAlignment = HorizontalAlignment.Stretch, Margin = new Thickness(0),
            CornerRadius = new CornerRadius(0),
        }.Named($"#{q.number} {q.title}", "fd.automation.queue." + q.number);
        AutomationProperties.SetPositionInSet(item, at + 1);
        AutomationProperties.SetSizeOfSet(item, count);
        if (menus) item.ContextFlyout = Activity.Menu(Menu());
        item.KeyDown += (_, e) =>
        {
            if (!ChatViews.RowSurface.Down(VirtualKey.Menu) || e.Key is not (VirtualKey.Up or VirtualKey.Down)) return;
            e.Handled = true;
            if (e.Key == VirtualKey.Up) Up(); else Down();
        };
        return item;
    }
}

/// <summary>The queue with what can be done to each issue (AutomationQueueTab).</summary>
internal static class QueueTab
{
    public static FrameworkElement Make(AppServices services, AutomationsModel model, AutomationDetail d, bool refreshing, Action refresh) => Kit.Column(10,
        Kit.Line(12, ("*", Kit.Text(Texts.Automation_QueueIntro.Fill(("label", d.automation.settings.label), ("scope", d.automation.scopeLine.ToLowerInvariant())), 12.5, "TextMuted", wrap: true)),
            ("Auto", SoftButton.Action(refreshing ? Texts.Automation_Refreshing : Texts.Automation_Refresh, refresh, height: 24, icon: AppIcon.Refresh).With(b => b.IsEnabled = !refreshing).Id("fd.automation.refresh"))),
        d.queue.Count == 0 ? Pieces.Card([Pieces.EmptyRow(Texts.Automation_QueueEmpty)]) : QueueRows.Make(services, model, d, true, true),
        Kit.Text(Texts.Automation_QueueNote, 11.5, "TextDim", wrap: true));
}

/// <summary>The nights; one is open with its issues (AutomationRunsTab).</summary>
internal static class RunsTab
{
    public static FrameworkElement Make(AutomationsModel model, AutomationDetail d, string? expanded, Action<string> toggle)
    {
        var id = d.automation.id;
        var rows = model.Runs(id);
        return rows.Count == 0 ? Pieces.Card([Pieces.EmptyRow(Texts.Automation_RunsNone.Fill(("time", d.automation.trigger.timeOfDay)))])
            : Pieces.Card(rows.Select(r => Night(model, id, r, r.run.id == expanded, toggle)));
    }

    private static StackPanel Night(AutomationsModel model, string id, AutomationRunRow r, bool open, Action<string> toggle)
    {
        var date = model.Night(r.run);
        var digest = Texts.Automation_Digest.Fill(("fixed", r.digest.@fixed), ("failed", r.digest.failed), ("blocked", r.digest.blocked), ("reason", r.run.stopLabel));
        var head = SoftButton.OfRow(Kit.Line(10, ("Auto", Kit.Icon(open ? AppIcon.Expand : AppIcon.Next, 11, "TextMuted")), ("*", Kit.Column(2, Kit.Text(date, 13, "Fg", FontWeights.Medium), Kit.Text(digest, 11.5, "TextMuted"))),
            ("Auto", r.run.status == "running" ? Pieces.Ring() : null), ("Auto", Kit.Text(Rust.AutomationCostText(r.run.spentUsd), 12, "Text", FontWeights.Medium).Digits())), () => toggle(r.run.id), radius: 0);
        head.Padding = new Thickness(12, 10, 12, 10);
        head.Named($"{date}, {digest}", "fd.automation.run." + r.run.id).State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        var column = Kit.Column(0, head);
        if (!open) return column;
        foreach (var i in model.Items(id, r.run.id))
        {
            var line = Kit.Line(8, ("Auto", Pieces.Number(i.number)), ("*", Kit.Text(i.title, 12.5, "Text")), ("Auto", Kit.Text(Rust.AutomationDurationText(i.durationMs), 11, "TextMuted")), ("Auto", Pieces.Tag(i.outcome)),
                ("Auto", i.outcome == AutomationItemStatus.Fixed ? null : Pieces.Button(Texts.Automation_Requeue, () => _ = model.DoAsync(id, new AutomationCall.Requeue(id, $"{i.projectId}:{i.number}")), id: "fd.automation.requeue." + i.number)));
            line.Background = Tokens.Clear;
            line.Padding = new Thickness(34, 6, 12, 6);
            column.Children.Add(line.Tip(i.log));
        }
        column.Children.Add(new Border { Height = 6 });
        return column;
    }
}

/// <summary>The issues that have a report (AutomationReportsTab).</summary>
internal static class ReportsTab
{
    public static FrameworkElement Make(AutomationsModel model, AutomationDetail d, Action<AutomationRunItem> open)
    {
        var list = model.Reports(d.automation.id);
        return list.Count == 0 ? Pieces.Card([Pieces.EmptyRow(Texts.Automation_ReportsNone)]) : Pieces.Card(list.Select(i =>
        {
            var facts = $"{i.projectName} · {Rust.AutomationDurationText(i.durationMs)} · {Rust.AutomationCostText(i.costUsd)}";
            var row = SoftButton.OfRow(Kit.Line(10, ("22", Kit.Icon(i.hasPdf ? AppIcon.File : AppIcon.TextLines, 16, "AutoPink")), ("Auto", Pieces.Number(i.number)),
                ("*", Kit.Column(2, Kit.Text(i.title, 13, "Fg", FontWeights.Medium), Kit.Text(facts, 11.5, "TextMuted"))), ("Auto", Pieces.Tag(i.outcome)), ("Auto", Kit.Icon(AppIcon.Eye, 13, "TextMuted"))), () => open(i), radius: 0);
            row.Padding = new Thickness(12, 9, 12, 9);
            return (UIElement)row.Tip(Texts.Automation_OpenReport).Named($"#{i.number} {i.title}, {facts}", "fd.automation.reports." + i.number);
        }));
    }
}

/// <summary>A report over the window: the pages of a PDF, else the page of the browser that keeps nothing.</summary>
internal static class ReportSheet
{
    public const string Id = "automation.report";
    internal sealed record Page(string Title, string File);

    public static FrameworkElement Make(AppServices services, Page page)
    {
        void Close() => services.Shell.Overlays.Close(Id);
        var pdf = page.File.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase);
        // The file was just written by this app.
        FrameworkElement body = pdf ? DocumentPreview.Later(() => File.ReadAllBytes(page.File), bytes => new PdfView(bytes), Texts.Automation_ReportFailedDetail)
            : ClosedWebView.Of(File.ReadAllText(page.File), services);
        var open = SoftButton.OfIcon(AppIcon.Open, Texts.Automation_OpenReport, () => services.OpenFile(page.File), 26, 14).Id("fd.automation.report.open");
        return Kit.Stack(0, ("40", Kit.Line(8, ("*", Kit.Text(page.Title, 13, "Text", FontWeights.Medium).Heading(1)), ("Auto", open), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Automation_Close, Close, 26, 14).Id("fd.automation.report.close"))).Pad(14, 0, 10, 0)),
            ("Auto", Kit.Rule()), ("*", body)).With(g => g.Background = Tokens.Brush("Popover")).Named(page.Title, "fd.automation.reportSheet");
    }
}
