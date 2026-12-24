using System.Globalization;
using Fondation.App.Automations;
using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.AutomationViews;

/// <summary>The settings of an automation (AutomationSettingsTab): nothing is sent before "Save", but for the switch On.</summary>
internal sealed partial class SettingsTab : UserControl
{
    private readonly AppServices services;
    private readonly AutomationsModel model;
    private readonly string id;
    private readonly Action deleted;
    private readonly AutomationForm form = new();
    private readonly ContentControl groups = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false };
    private readonly TextBlock message = Kit.Text("", 12, "TextMuted", wrap: true).Id("fd.automation.settings.message");
    private readonly SoftButton run;
    private Automation? shown;
    private IReadOnlyList<AutomationProject> projects = [];

    public SettingsTab(AppServices services, AutomationsModel model, string id, Action deleted)
    {
        (this.services, this.model, this.id, this.deleted) = (services, model, id, deleted);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        AutomationProperties.SetLiveSetting(message, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        run = SoftButton.Action(Texts.Automation_RunNow, () => _ = RunAsync(), height: 24, icon: AppIcon.Play).Tip(Texts.Automation_RunNowTip).Id("fd.automation.run");
        var delete = SoftButton.Action(Texts.Automation_Delete, () => _ = DeleteAsync(), destructive: true, height: 24).Id("fd.automation.delete");
        Content = Kit.Column(16, groups, Kit.Line(8, ("Auto", SoftButton.Action(Texts.Automation_Save, () => _ = SaveAsync(), prominent: true, height: 24, icon: AppIcon.Check).Id("fd.automation.save")), ("Auto", run), ("*", message),
            ("Auto", SoftButton.Action(Texts.Automation_StopAll, () => _ = model.DoAsync(id, new AutomationCall.StopAll()), height: 24, icon: AppIcon.Stop).Id("fd.automation.stopAll")), ("Auto", delete)));
    }

    /// <summary>What the machine has now. The fields follow it, unless something was typed.</summary>
    public void Take(Automation a, IReadOnlyList<AutomationProject> projects)
    {
        run.IsEnabled = !a.running;
        this.projects = projects;
        if (shown is { } was && was.updatedAt == a.updatedAt && was.enabled == a.enabled) return;
        var first = shown is null;
        shown = a;
        if (form.Load(a, first) || first || on?.IsOn != a.enabled) Draw();
    }

    private ToggleSwitch? on;

    private void Draw()
    {
        if (shown is not { } a) return;
        on = Fields.Switch(a.enabled, v => { if (v != shown.enabled) _ = SendAsync(new AutomationChange(enabled: v)); }, Texts.Automation_OnRow).Id("fd.automation.on");
        TextBox Box(string value, string placeholder, double width, string label, Action<string> set, bool mono = false) =>
            Fields.Text(value, placeholder, width, mono, label: label).With(b => b.TextChanged += (_, _) => set(b.Text));
        var chosen = new StackPanel { Spacing = 6 };
        foreach (var p in projects)
        {
            var box = new CheckBox { IsChecked = form.Projects.Contains(p.id), MinHeight = 0, MinWidth = 0, Padding = new Thickness(6, 2, 0, 0), Content = Kit.Row(6, Kit.Text(p.name, 12.5), p.repo is { } r ? Kit.Text(r, 11.5, "TextMuted") : null) }.Named(p.name);
            box.Checked += (_, _) => form.Projects.Add(p.id);
            box.Unchecked += (_, _) => form.Projects.Remove(p.id);
            chosen.Children.Add(box);
        }
        chosen.Pad(140, 0, 0, 0).Shown(!form.AllProjects);
        var scope = new Segmented([("all", Texts.Automation_AllProjects), ("some", Texts.Automation_SomeProjects)], form.AllProjects ? "all" : "some", v => { form.AllProjects = v == "all"; chosen.Shown(!form.AllProjects); }, Texts.Automation_Projects);
        groups.Content = Kit.Column(16,
            Group(Texts.Automation_General, Row(Texts.Automation_Name, Box(form.Name, Texts.Automation_Name, 260, Texts.Automation_Name, v => form.Name = v).Id("fd.automation.field.name")), Row(Texts.Automation_OnRow, on)),
            Group(Texts.Automation_Issues, Row(Texts.Automation_Label, Box(form.Label, Texts.Automation_LabelExample, 200, Texts.Automation_Label, v => form.Label = v, true).Id("fd.automation.field.label")), Row(Texts.Automation_Projects, scope), chosen),
            Group(Texts.Automation_Night,
                Row(Texts.Automation_Window, Kit.Row(6, Box(form.Start, "01:00", 72, Texts.Automation_WindowStart, v => form.Start = v), Kit.Text(Texts.Automation_To, 13, "TextMuted"), Box(form.End, "06:00", 72, Texts.Automation_WindowEnd, v => form.End = v), Kit.Text(Texts.Automation_LocalTime, 11.5, "TextMuted"))),
                Row(Texts.Automation_Days, Days()),
                Row(Texts.Automation_Budget, Kit.Row(6, Box(form.Budget.ToString("0.##", CultureInfo.CurrentCulture), "10", 78, Texts.Automation_Budget, v => { if (double.TryParse(v, NumberStyles.Float, CultureInfo.CurrentCulture, out var n) && n >= 0) form.Budget = Math.Round(n, 2); }), Kit.Text(Texts.Automation_BudgetDetail, 11.5, "TextMuted")))),
            Group(Texts.Automation_Agent, Row(Texts.Automation_Engine, Box(form.Engine, Texts.Automation_EngineUsual, 200, Texts.Automation_Engine, v => form.Engine = v)),
                Row(Texts.Automation_Tries, Fields.Stepper(form.Tries, 1, 5, v => form.Tries = v, Texts.Automation_Tries)), Row(Texts.Automation_DraftPr, Fields.Switch(form.Draft, v => form.Draft = v, Texts.Automation_DraftPr)),
                Kit.Text(Texts.Automation_AgentNote, 11.5, "TextDim", wrap: true)));
    }

    private StackPanel Days()
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        var letters = Texts.Automation_DayLetters.Split(' ');
        var names = CultureInfo.InvariantCulture.DateTimeFormat.DayNames;
        for (var i = 0; i < 7; i++)
        {
            long day = i;
            var text = Kit.Text(letters[i], 11.5, weight: FontWeights.SemiBold);
            var b = new SoftButton { Width = 24, Height = 24, CornerRadius = new CornerRadius(12), Content = text };
            void Paint()
            {
                var set = form.Days.Contains(day);
                b.Colors(set ? "AutoPinkFill" : "Pill", "Fg06").State(set ? "selected" : "");
                // A box behind the letter, as contrast themes draw, would hide the round button.
                text.HighContrastAdjustment = set ? ElementHighContrastAdjustment.None : ElementHighContrastAdjustment.Application;
                text.Foreground = Tokens.Brush(set ? "OnAutoPink" : "Text");
            }
            b.Does(() => { if (!form.Days.Remove(day)) form.Days.Add(day); Paint(); }).Named(names[i], "fd.automation.day." + i);
            Paint();
            row.Children.Add(b);
        }
        return row.Named(Texts.Automation_Days);
    }

    private static Border Group(string title, params UIElement[] rows) => Kit.Box(Kit.Column(10, [Kit.Text(title, 12, "TextMuted", FontWeights.SemiBold).Heading(2), .. rows]), "CardBg", "Hairline", 10, new Thickness(14));

    private static Grid Row(string title, FrameworkElement control) => Kit.Line(12, ("128", Kit.Text(title, 12.5, wrap: true)), ("*", control.With(c => c.HorizontalAlignment = HorizontalAlignment.Left)));

    private async Task SendAsync(AutomationChange change) => message.Text = await model.SendAsync(id, new AutomationCall.Update(id, change)) ?? "";

    private async Task SaveAsync()
    {
        var why = await model.SendAsync(id, new AutomationCall.Update(id, form.Change));
        if (why is null) form.Saved();
        message.Text = why ?? Texts.Automation_Saved;
    }

    private async Task RunAsync() => message.Text = await model.SendAsync(id, new AutomationCall.RunNow(id, null)) ?? Texts.Automation_Started;

    private async Task DeleteAsync()
    {
        if (shown is not { } a || !await Dialogs.AskAsync(XamlRoot, Texts.Automation_DeleteTitle.Fill(("name", a.name)), Texts.Automation_DeleteDetail, Texts.Automation_Delete, true)) return;
        if (await model.DeleteAsync(id) is { } why) message.Text = why;
        else deleted();
    }
}
