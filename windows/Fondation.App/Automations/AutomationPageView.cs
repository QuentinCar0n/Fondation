using System.Text.Json;
using Fondation.App.Automations;
using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using uniffi.fondation_client_core;

namespace Fondation.App.AutomationViews;

/// <summary>The page of an automation: its name and its next night in the title line, five tabs under it (AutomationPage.swift).</summary>
internal sealed partial class AutomationPageView : GroupView, IPageHeader, ITitleBarContent, IFlyoutHold
{
    private static readonly (string Id, string Title)[] Tabs =
        [("overview", Texts.Automation_Overview), ("queue", Texts.Automation_Queue), ("runs", Texts.Automation_Runs), ("reports", Texts.Automation_Reports), ("settings", Texts.Automation_Settings)];

    /// <summary>The tab stays from one automation to the next.</summary>
    private static string tab = "overview";

    private readonly AppServices services;
    private readonly AutomationsModel model;
    private readonly string id;
    private readonly ContentControl header = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly ContentControl banner = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly StackPanel tabs = new() { Orientation = Orientation.Horizontal, Spacing = 18 };
    private readonly ContentControl body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch, IsTabStop = false };
    private readonly Dictionary<string, string> drawn = [];
    private CancellationTokenSource? follow;
    private SettingsTab? settings;
    private FrameworkElement? stop;
    private bool held, late;

    public AutomationPageView(AppServices services, AutomationsModel model, string id)
    {
        (this.services, this.model, this.id) = (services, model, id);
        IsTabStop = false;
        var strip = new ScrollViewer { Content = tabs, HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled };
        tabs.Named(Texts.Automation_Title);
        Content = Kit.Stack(0, ("Auto", banner.Pad(24, 2, 24, 0)), ("Auto", strip.Pad(24, 0, 24, 0)), ("Auto", Kit.Rule("Divider")), ("*", body)).With(g => g.Background = Tokens.Brush("Canvas"));
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        this.Named(Texts.Automation_Title, "fd.automation.page");
        this.While(() => { model.Changed += Draw; _ = FollowAsync((follow = new()).Token); Draw(); }, () => { model.Changed -= Draw; follow?.Cancel(); });
    }

    public UIElement PageHeader => header;
    public IReadOnlyList<FrameworkElement> TitleBarControls => stop is null ? [] : [stop];

    /// <summary>Every 5 seconds while a night runs, else every 20. The page closes when its automation is gone.</summary>
    private async Task FollowAsync(CancellationToken end)
    {
        try
        {
            while (!end.IsCancellationRequested)
            {
                if (!await model.LoadDetailAsync(id)) { if (!end.IsCancellationRequested) Leave(); return; }
                if (model.Detail(id)?.automation.running == true && tab == "runs") await RunsAsync(true);
                await Task.Delay(TimeSpan.FromSeconds(model.Detail(id)?.automation.running == true ? 5 : 20), end);
            }
        }
        catch (OperationCanceledException) { }
    }

    private void Leave()
    {
        if (services.Shell.Page == PageIds.Automation && services.Shell.PageArgument == id) services.Shell.ClosePage();
    }

    public void Hold(FlyoutBase flyout)
    {
        held = true;
        flyout.Closed += (_, _) => { held = false; if (late) Draw(); };
    }

    /// <summary>True when <paramref name="state"/> is not what the part shows: nothing is made again for nothing.</summary>
    private bool Is(string part, object state)
    {
        var now = JsonSerializer.Serialize(state);
        if (drawn.GetValueOrDefault(part) == now) return false;
        drawn[part] = now;
        return true;
    }

    private void Draw()
    {
        if (held) { late = true; return; }
        late = false;
        if (model.View.available && !model.Enabled)
        {
            drawn.Clear();
            (header.Content, banner.Content) = (null, null);
            tabs.Children.Clear();
            body.Content = new EmptyState(Texts.Shell_AutomationsOff, Texts.Shell_AutomationsOffDetail, AppIcon.Clock);
            return;
        }
        if (model.Detail(id) is not { } d)
        {
            if (Is("body", "loading")) body.Content = Pieces.Ring(16).With(r => r.HorizontalAlignment = HorizontalAlignment.Center);
            return;
        }
        var a = d.automation;
        var pill = model.Pill(a);
        if (Is("header", new { a.name, a.glyph, a.tint, a.enabled, a.running, a.settings.label, pill, Scope = Rust.AutomationProjectsText(d) })) Header(d, pill);
        if (Is("banner", d.stopped)) banner.Content = d.stopped ? Stopped() : null;
        if (Is("tabs", new { tab, a.queued, a.needsReview })) Strip(a);
        Body(d);
    }

    private void Header(AutomationDetail d, string pill)
    {
        var a = d.automation;
        var line = Kit.Row(5, Kit.Text(Rust.AutomationProjectsText(d), 12, "TextMuted"), Kit.Text("·", 12, "TextDim"), Kit.Text(Texts.Automation_LabelWord, 12, "TextMuted"),
            Kit.Box(Kit.Text(a.settings.label, 11.5, "TextMuted", mono: true), "CodeBg", radius: 4, padding: new Thickness(5, 1, 5, 1)));
        var night = new Border
        {
            CornerRadius = new CornerRadius(13), Padding = new Thickness(10, 4, 10, 4), VerticalAlignment = VerticalAlignment.Center, Background = Tokens.Brush("AutoPink", 0.12), BorderBrush = Tokens.Brush("AutoPink", 0.35), BorderThickness = new Thickness(1),
            Child = Kit.Row(6, a.running ? Pieces.Ring(12) : Kit.Text("🌙", 11).Decorative(), Kit.Text(pill, 12, "AutoPink", FontWeights.Medium)),
        }.Id("fd.automation.pill");
        stop = a.running ? SoftButton.Action(Texts.Automation_Stop, () => _ = model.DoAsync(id, new AutomationCall.StopNight(id)), height: 24, icon: AppIcon.Stop).Tip(Texts.Automation_StopTip).Id("fd.automation.stop").Pad(0, 0, 8, 0) : null;
        header.Content = Kit.Line(12, ("Auto", Pieces.Glyph(a.glyph, a.tint, 34, !a.enabled)),
            ("*", Kit.Column(1, Kit.Text(a.name, 16, "Fg", FontWeights.SemiBold).Heading(1).Id("fd.automation.name"), line).With(c => c.VerticalAlignment = VerticalAlignment.Center)), ("Auto", night), ("Auto", stop)).Pad(8, 0, 8, 0);
    }

    private Border Stopped() => Kit.Box(Kit.Line(8, ("Auto", Kit.Icon(AppIcon.StopCircle, 14, "DiffRed").With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled)), ("*", Kit.Text(Texts.Automation_AllStopped, 12.5, "Text", wrap: true)),
        ("Auto", SoftButton.Action(Texts.Automation_Resume, () => _ = model.DoAsync(id, new AutomationCall.ResumeAll()), height: 24, icon: AppIcon.Play).Id("fd.automation.resume"))), radius: 8, padding: new Thickness(10))
        .With(b => b.Background = Tokens.Brush("DiffRed", 0.08)).Pad(0, 0, 0, 8);

    private void Strip(Automation a)
    {
        // The keyboard stays on the tab it chose.
        var focused = tabs.Children.OfType<SoftButton>().Any(b => b.FocusState != FocusState.Unfocused);
        tabs.Children.Clear();
        foreach (var (key, title) in Tabs)
        {
            var on = key == tab;
            var words = Kit.Row(5, Kit.Text(title, 13, on ? "Fg" : "FgMuted", on ? FontWeights.SemiBold : FontWeights.Medium),
                key == "queue" && a.queued > 0 ? Kit.Text(a.queued.ToString(), 11, "TextMuted", FontWeights.Medium).Digits() : null, key == "overview" && a.needsReview > 0 ? Pieces.ReviewBadge(a.needsReview, 0.9) : null);
            var b = new SoftButton
            {
                CornerRadius = new CornerRadius(4), Padding = new Thickness(0),
                Content = Kit.Stack(0, ("Auto", words.Pad(2, 8, 2, 6)), ("Auto", new Border { Height = 2, Background = on ? Tokens.Brush("AutoPinkFill") : Tokens.Clear })),
            }.Colors(null, "Fg04").Does(() => Choose(key)).Named(title, "fd.automation.tab." + key).State(on ? "selected" : "");
            tabs.Children.Add(b);
            if (on && focused) b.Focus(FocusState.Programmatic);
        }
    }

    private void Choose(string key)
    {
        if (tab == key) return;
        tab = key;
        Draw();
    }

    /// <summary>The same place in the page after its rows are made again.</summary>
    private void Fill(string part, object state, Func<FrameworkElement> make)
    {
        if (!Is("body", new { part, state })) return;
        var at = body.Content is ScrollViewer { Tag: string was } old && was == part ? old.VerticalOffset : 0;
        var view = new ScrollViewer
        {
            Tag = part, HorizontalScrollMode = ScrollMode.Disabled, Padding = new Thickness(24, 18, 24, 18),
            Content = make().With(c => { c.MaxWidth = 920; c.HorizontalAlignment = HorizontalAlignment.Stretch; c.VerticalAlignment = VerticalAlignment.Top; }),
        }.Id("fd.automation.body");
        body.Content = view;
        if (at > 0) view.Loaded += (_, _) => view.ChangeView(null, at, null, true);
    }

    private void Body(AutomationDetail d)
    {
        var a = d.automation;
        switch (tab)
        {
            case "overview": Fill(tab, new { d.review, d.queue, d.stats, a.settings.label, One = a.scope is AutomationScope.Projects { projectIds.Count: 1 } }, () => OverviewTab.Make(services, model, d, Open)); break;
            case "queue": Fill(tab, new { d.queue, a.settings.label, a.scopeLine, refreshing }, () => QueueTab.Make(services, model, d, refreshing, () => _ = RefreshAsync())); break;
            case "runs":
                if (expanded is null && !read) { expanded = d.lastRun?.id; read = true; _ = RunsAsync(false); }
                Fill(tab, new { Rows = model.Runs(id), expanded, Items = expanded is null ? null : model.Items(id, expanded), a.trigger.timeOfDay }, () => RunsTab.Make(model, d, expanded, Expand));
                break;
            case "reports":
                if (!reported) { reported = true; _ = model.LoadReportsAsync(id); }
                Fill(tab, model.Reports(id), () => ReportsTab.Make(model, d, Open));
                break;
            default:
                settings ??= new SettingsTab(services, model, id, Leave);
                Fill(tab, "", () => { (settings.Parent as Panel)?.Children.Remove(settings); if (settings.Parent is ScrollViewer s) s.Content = null; return settings; });
                settings.Take(a, d.projects);
                break;
        }
        if (tab != "reports") reported = false;
        if (tab != "runs") read = false;
    }

    private string? expanded;
    private bool read, reported, refreshing;

    private void Expand(string run)
    {
        expanded = expanded == run ? null : run;
        Draw();
        if (expanded is not null) _ = model.LoadItemsAsync(id, run);
    }

    private async Task RunsAsync(bool again)
    {
        if (again && model.Detail(id)?.lastRun?.id is { } last) model.Forget(last);
        await model.LoadRunsAsync(id);
        if (expanded is { } run) await model.LoadItemsAsync(id, run);
    }

    private async Task RefreshAsync()
    {
        if (refreshing) return;
        refreshing = true;
        Draw();
        await model.DoAsync(id, new AutomationCall.RefreshQueue(id));
        refreshing = false;
        Draw();
    }

    private void Open(AutomationRunItem item) => _ = OpenAsync(item);

    private async Task OpenAsync(AutomationRunItem item)
    {
        if (await model.DownloadReportAsync(id, item) is not { } file) return;
        services.Shell.Overlays.Show(ReportSheet.Id, new ReportSheet.Page(item.title, file));
    }
}
