using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Conversation;

/// <summary>The surface "Subagents" of the right panel (SubagentsPanel.swift): the list by workflow, or one agent, read only.</summary>
internal sealed partial class AgentsPanel : UserControl
{
    private readonly AppServices services;
    private readonly AgentsViewModel model;
    private readonly StackPanel list = new() { Spacing = 4, Padding = new Thickness(8) };
    private readonly ScrollViewer lists;
    private readonly ContentPresenter bar = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private Grid? pane;

    public AgentsPanel(AppServices services)
    {
        (this.services, model) = (services, services.Conversation.Agents);
        IsTabStop = false;
        lists = new ScrollViewer { Content = list };
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
        Draw();
    }

    private void Draw()
    {
        if (model.Opened is { } agent)
        {
            if (pane is null)
            {
                var timeline = new TimelineView(services, model.Page, readOnly: true) { BottomInset = 0 };
                timeline.SizeChanged += (_, e) => { timeline.ColumnLeft = 12; timeline.ColumnWidth = Math.Max(0, e.NewSize.Width - 24); };
                pane = Kit.Stack(0, ("Auto", bar), ("Auto", Kit.Rule("Divider")), ("*", timeline), ("Auto", Kit.Text(Texts.Agents_ReadOnly, 12, "TextMuted", wrap: true).Pad(10, 10, 10, 10)));
            }
            bar.Content = Bar(agent);
            Content = pane;
            return;
        }
        Content = lists;
        list.Children.Clear();
        if (model.Groups.Count == 0)
        {
            list.Children.Add(Kit.Text(Texts.Agents_None, 13, "TextMuted").With(t => t.HorizontalAlignment = HorizontalAlignment.Center).Pad(0, 40, 0, 0));
            return;
        }
        foreach (var g in model.Groups)
        {
            if (g.Name.Length > 0) list.Children.Add(Group(g));
            if (g.Name.Length > 0 && model.IsClosed(g.Name)) continue;
            foreach (var m in g.Members) list.Children.Add(Row(m).Pad(g.Name.Length > 0 ? 26 : 8, 0, 0, 0));
        }
    }

    private static SoftButton Button(AppIcon icon, string tip, string name, Action run, bool red = false) => SoftButton.OfIcon(icon, tip, run, 24, 12, red ? "Stop" : "FgMuted").Named(name);

    private Grid Group(AgentGroup g)
    {
        var closed = model.IsClosed(g.Name);
        var head = SoftButton.OfRow(Kit.Line(6, ("Auto", Kit.Icon(closed ? AppIcon.Next : AppIcon.Expand, 11)), ("Auto", Kit.Icon(AppIcon.Bot, 13)), ("*", Kit.Text(g.Name, 13, "Text", FontWeights.Medium)),
            ("Auto", Kit.Text(g.Running > 0 ? Texts.Agents_RunningCount.Fill(("n", g.Running)) : g.Members.Count.ToString(), 12, "TextMuted"))), () => model.Toggle(g.Name), 30, 6)
            .Named((closed ? Texts.Agents_Expand : Texts.Agents_Collapse).Fill(("name", g.Name)));
        head.Padding = new Thickness(8, 0, g.Running > 0 ? 34 : 8, 0);
        var row = new Grid { Children = { head }, Background = Tokens.Clear };
        if (g.Running == 0) return row;
        var stop = Button(AppIcon.StopCircle, Texts.Agents_StopWorkflow, Texts.Agents_StopWorkflowOf.Fill(("name", g.Name)), () => model.StopWorkflow(g.Name), true);
        (stop.HorizontalAlignment, stop.Margin) = (HorizontalAlignment.Right, new Thickness(0, 0, 6, 0));
        row.Children.Add(stop);
        _ = new ActionBar(row, stop);
        return row;
    }

    private Grid Row(AgentRow m)
    {
        string With(string text) => text.Fill(("title", m.Title));
        var open = SoftButton.OfRow(new AgentRunRow(m.Title, m.State, m.StartedAt, m.EndedAt), () => model.Open(m.Id), 44, 10).Named(With(Texts.Agents_OpenAgent), "fd.agent." + m.Id);
        open.Padding = new Thickness(8, 0, 8, 0);
        AutomationProperties.SetItemStatus(open, m.Status);
        var actions = Kit.Row(2, Button(AppIcon.Maximize, Texts.Agents_OpenMain, Texts.Agents_OpenMain, () => services.Shell.Open(m.Id)),
            m.Running ? Button(AppIcon.StopCircle, Texts.Agents_Stop, With(Texts.Agents_StopOf), () => model.Stop(m), true) : null,
            m.Failed ? Button(AppIcon.Refresh, Texts.Agents_Retry, With(Texts.Agents_RetryOf), () => model.Retry(m)) : null);
        (actions.HorizontalAlignment, actions.VerticalAlignment, actions.Margin, actions.Background) = (HorizontalAlignment.Right, VerticalAlignment.Center, new Thickness(0, 0, 6, 0), Tokens.Brush("Canvas", 0.9));
        var row = new Grid { Children = { open, actions }, Background = Tokens.Clear };
        _ = new ActionBar(row, actions);
        return row;
    }

    private Grid Bar(AgentRow a) => Kit.Line(6, ("Auto", Button(AppIcon.Previous, Texts.Agents_Back, Texts.Agents_Back, model.Close).Id("fd.agents.back")), ("16", AgentRunRow.Mark(a.State, 14)),
        ("*", Kit.Text(a.Title, 12, "Text", FontWeights.Medium)), ("Auto", Button(AppIcon.Maximize, Texts.Agents_OpenMain, Texts.Agents_OpenMain, () => services.Shell.Open(a.Id))),
        ("Auto", a.Running ? Button(AppIcon.StopCircle, Texts.Agents_Stop, Texts.Agents_StopOf.Fill(("title", a.Title)), () => model.Stop(a), true) : null),
        ("Auto", model.WorkflowRuns ? Button(AppIcon.Stop, Texts.Agents_StopWorkflow, Texts.Agents_StopWorkflow, () => model.StopWorkflow(a.Thread.groupName!), true) : null),
        ("Auto", Button(AppIcon.Close, Texts.Agents_Close, Texts.Agents_ClosePanel, () => services.Commands.Run("rightPanel.close")))).With(g => { g.Height = 36; g.Padding = new Thickness(8, 0, 8, 0); });
}
