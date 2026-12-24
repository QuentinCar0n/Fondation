using Fondation.App.Automations;
using Fondation.App.Controls;
using Fondation.App.SettingsPages;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.AutomationViews;

/// <summary>Settings > Scheduled tasks (ScheduledSettingsPage).</summary>
public sealed partial class SchedulesPage : UserControl
{
    private readonly AppServices services;
    private readonly SchedulesModel model;
    private readonly ContentControl list = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };

    public SchedulesPage(AppServices services)
    {
        this.services = services;
        model = new SchedulesModel(services);
        IsTabStop = false;
        Content = Kit.Column(0, new SettingsPages.Rows(services).ScopeBar("scheduled-tasks"), list);
        this.While(() => { model.Changed += Draw; services.Scope.Changed += Draw; _ = model.LoadAsync(); }, () => { model.Changed -= Draw; services.Scope.Changed -= Draw; });
        Draw();
    }

    private void Draw()
    {
        var section = new SettingsSection(Texts.Schedule_Title, accessory: SoftButton.Ghost(Texts.Schedule_New, () => Edit(null), AppIcon.Add).Id("fd.settings.schedules.new"));
        if (model.UpdateError is { } why) section.Add(new SettingsRow(Texts.Schedule_UpdateFailed, why));
        var tasks = model.Shown;
        if (!model.Loaded) section.Add(Kit.Row(8, Pieces.Ring(), Fields.Muted(Texts.Schedule_Loading)).With(r => r.Padding = new Thickness(12)).Named(Texts.Schedule_Loading));
        else if (model.Failed && tasks.Count == 0) section.Add(new SettingsRow(Texts.Schedule_LoadError.Fill(("name", services.Core.Shell?.EnvironmentName is { Length: > 0 } n ? n : Texts.Daemon_ThisPc)), Texts.Schedule_NoAnswer));
        else if (tasks.Count == 0) section.Add(new SettingsRow(Texts.Schedule_None, Texts.Schedule_NoneDetail));
        foreach (var t in tasks) section.Add(Row(t));
        list.Content = section;
    }

    private SettingsRow Row(ScheduledTaskView t)
    {
        SoftButton? thread = null;
        if (t.lastThreadId is { } id)
        {
            var title = services.Facts.Thread(id)?.title ?? services.Shell.Sidebar.Settled.FirstOrDefault(s => s.id == id)?.title ?? Texts.Schedule_OpenThread;
            thread = new SoftButton { MaxWidth = 160, MinHeight = 24, Content = Kit.Text(title, 12, "SettingsMuted").With(x => x.TextDecorations = Windows.UI.Text.TextDecorations.Underline) }
                .Does(() => { services.Shell.Overlays.Close(OverlayIds.Settings); services.Shell.Open(id); }).Tip(title).Named(title, "fd.settings.schedule.thread." + t.id);
        }
        var more = SoftButton.OfIcon(AppIcon.More, Texts.Schedule_Actions.Fill(("title", t.title)), null, 24, 14, "SettingsMuted").Id("fd.settings.schedule.more." + t.id);
        more.Does(() => Activity.ShowMenu(more,
        [
            new("edit", Texts.Schedule_EditItem) { Run = () => Edit(t) },
            model.Options(t).mode == "webhook" ? new("deliveries", Texts.Schedule_Deliveries) { Run = () => Deliveries(t) } : new("run", Texts.Schedule_RunNow) { Run = () => _ = model.RunAsync(t.id) },
            new("delete", Texts.Schedule_Delete) { Run = () => _ = DeleteAsync(t), Destructive = true, SeparatorBefore = true },
        ], true));
        var on = Fields.Switch(t.enabled, v => _ = model.SetEnabledAsync(t, v), Texts.Schedule_Enable.Fill(("title", t.title)));
        return new SettingsRow(t.title, model.Line(t), Kit.Row(8, thread, on, more)).Id("fd.settings.schedule." + t.id);
    }

    private async Task DeleteAsync(ScheduledTaskView t)
    {
        if (services.Prefs.Bool(SchedulesModel.ConfirmDelete) && !await Dialogs.AskAsync(XamlRoot, Texts.Schedule_DeleteTitle.Fill(("title", t.title)), Texts.Schedule_DeleteDetail, Texts.Schedule_Delete, true)) return;
        await model.DeleteAsync(t.id);
    }

    private void Edit(ScheduledTaskView? t)
    {
        var users = (services.Core.Shell?.Projects ?? []).Where(p => p.Id != Core.ProjectInfo.NoProjectId && !Core.ProjectInfo.IsBotProject(p.Id)).ToList();
        var project = users.Any(p => p.Id == services.Scope.Project) ? services.Scope.Project : users.FirstOrDefault()?.Id ?? "";
        var usual = services.Daemon.Text("default_provider_instance_id", "");
        var editor = new ScheduleEditor(services, t, project, usual.Length > 0 ? usual : services.Providers.List.FirstOrDefault()?.instanceId ?? "");
        Sheets.Show(services, close => new ScheduleSheet(services, model, editor, () => { close(); _ = model.LoadAsync(); }));
    }

    private void Deliveries(ScheduledTaskView t) => Sheets.Show(services, close => new DeliveriesSheet(t.title, new DeliveriesModel(services, t.id), close));
}

/// <summary>The requests that came to the URL of a task (WebhookDeliveriesSheet).</summary>
internal sealed partial class DeliveriesSheet : GroupView
{
    private readonly DeliveriesModel model;
    private readonly ContentControl body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly SoftButton back;
    private readonly TextBlock error = Kit.Text("", 13, "ErrorText", wrap: true);

    public DeliveriesSheet(string title, DeliveriesModel model, Action close)
    {
        this.model = model;
        IsTabStop = false;
        (Width, Height, Margin) = (640, 520, new Thickness(16));
        back = SoftButton.Action(Texts.Schedule_Back, () => _ = model.SelectAsync(null)).Id("fd.schedule.deliveries.back");
        var end = SoftButton.Action(Texts.Schedule_Close, close).Id("fd.schedule.deliveries.close");
        var head = Kit.Line(8, ("Auto", back), ("*", Kit.Column(2, Kit.Text(Texts.Schedule_DeliveriesTitle.Fill(("title", title)), 16, "SettingsStrong", FontWeights.SemiBold).Heading(1), Fields.Muted(Texts.Schedule_DeliveriesDetail))),
            ("Auto", SoftButton.Action(Texts.Schedule_Refresh, () => _ = model.LoadAsync())), ("Auto", end));
        Content = Kit.Box(Kit.Stack(12, ("Auto", head), ("Auto", error), ("*", new ScrollViewer { Content = body, HorizontalScrollMode = ScrollMode.Disabled })), "SettingsWindow", "SettingsPanelBorder", 12, new Thickness(20));
        this.Named(Texts.Schedule_Deliveries, "fd.schedule.deliveries");
        this.While(() => { model.Changed += Draw; _ = model.LoadAsync(); }, () => model.Changed -= Draw);
        Loaded += (_, _) => end.Focus(FocusState.Programmatic);
        Draw();
    }

    private void Draw()
    {
        back.Shown(model.Selected is not null);
        error.Text = model.Error ?? "";
        error.Shown(error.Text.Length > 0);
        body.Content = model.Selected is not null ? model.Detail is { } d ? Detail(d) : model.Error is null ? Fields.Muted(Texts.Schedule_DeliveryLoading) : null
            : model.List is not { } list ? model.Error is null ? Fields.Muted(Texts.Schedule_DeliveriesLoading) : null
            : list.Count == 0 ? Fields.Muted(Texts.Schedule_DeliveriesNone) : Kit.Column(0, [.. list.Select(Row)]);
    }

    private static Border Badge(WebhookDelivery d)
    {
        var ink = d.tone switch { WebhookDeliveryTone.Good => "ToneSuccess", WebhookDeliveryTone.Bad => "ToneDanger", _ => "SettingsStrong" };
        return new Border { CornerRadius = new CornerRadius(10), Padding = new Thickness(7, 2, 7, 2), VerticalAlignment = VerticalAlignment.Center, Background = Tokens.Brush(d.tone == WebhookDeliveryTone.Neutral ? "SettingsMuted" : ink, 0.12), Child = Kit.Text(d.outcome, 11.5, ink, FontWeights.Medium) };
    }

    private UIElement Row(WebhookDelivery d) => Kit.Column(0, SoftButton.OfRow(Kit.Line(8, ("Auto", Badge(d)), ("Auto", Kit.Text(d.method, 13, "SettingsStrong")), ("Auto", Kit.Text(d.when, 13, "SettingsMuted")), ("*", d.error is { } e ? Kit.Text(e, 12, "SettingsMuted") : new Border())),
        () => _ = model.SelectAsync(d.id), 34, 4).With(b => b.Padding = new Thickness(4, 0, 4, 0)).Named($"{d.outcome}, {d.method}, {d.when}", "fd.schedule.delivery." + d.id), Kit.Rule("SettingsRowDivider"));

    private static StackPanel Detail(WebhookDeliveryDetail d)
    {
        var s = d.summary;
        static StackPanel Block(string title, string text) => Kit.Column(4, Kit.Text(title, 12, "SettingsMuted", FontWeights.Medium).Heading(2),
            Kit.Box(Kit.Text(text, 12, "SettingsStrong", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true), "SettingsFill", "SettingsFieldBorder", 8, new Thickness(10)));
        return Kit.Column(12, Kit.Row(8, Badge(s), Kit.Text($"{s.method} · {s.when}", 13, "SettingsStrong"), s.signatureVerified ? Kit.Text(Texts.Schedule_Verified, 13, "SettingsMuted") : null),
            s.error is { } e ? Kit.Text(e, 13, s.errorIsNote ? "SettingsMuted" : "ErrorText", wrap: true) : null, Block(d.promptTitle, d.prompt), d.missing is { } m ? Fields.Muted(m) : null, Block(Texts.Schedule_HeadersBlock, d.headers),
            d.query.Length > 0 ? Block(Texts.Schedule_QueryBlock, d.query) : null, Block(d.bodyTitle, d.body));
    }
}
