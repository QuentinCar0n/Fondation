using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Markdown;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;

namespace Fondation.App.Documents;

/// <summary>
/// The panel of an extension, drawn from the tree its daemon sends (Declarative/ of FondationKit). The core reads the
/// tree and makes the calls; an area gives it to a surface with the two ids.
/// </summary>
internal sealed partial class ExtensionView : UserControl
{
    private readonly AppServices services;
    private readonly string extension, contribution;
    private readonly ContentControl body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };

    public ExtensionView(AppServices services, string extension, string contribution)
    {
        (this.services, this.extension, this.contribution) = (services, extension, contribution);
        IsTabStop = false;
        Content = new ScrollViewer { Content = body.Pad(16, 16, 16, 16) };
        _ = LoadAsync();
    }

#if DEBUG
    /// <summary>A tree read from a file, for the tests.</summary>
    public ExtensionView(AppServices services, string tree)
    {
        (this.services, extension, contribution) = (services, "test", "test");
        IsTabStop = false;
        Content = new ScrollViewer { Content = body.Pad(16, 16, 16, 16) };
        Show(Rust.ExtensionPanel(200, tree));
    }
#endif

    private async Task LoadAsync()
    {
        body.Content = new ProgressRing { MinHeight = 120, Width = 24, HorizontalAlignment = HorizontalAlignment.Center };
        var answer = await services.Core.RunAsync(Rust.ExtensionPanelPlan(extension, contribution, UiPlatform.Desktop));
        Show(Rust.ExtensionPanel((ushort)answer.Status, answer.Body));
    }

    private async Task ActAsync(string action, Dictionary<string, string> values)
    {
        body.IsEnabled = false;
        var answer = await services.Core.RunAsync(Rust.ExtensionActionPlan(extension, contribution, action, values));
        body.IsEnabled = true;
        // Without a new tree in the answer, the panel is asked again.
        if (Rust.ExtensionActionAnswer((ushort)answer.Status, answer.Body) is { } next) Show(next);
        else await LoadAsync();
    }

    private void Show(ExtensionPanel panel) => body.Content = panel switch
    {
        ExtensionPanel.Ready r => Node(r.node),
        // "The Mac is not reachable." of the Mac app is this PC here.
        ExtensionPanel.Failed f => Kit.Column(10, Kit.Text(f.text.Replace("The Mac is", "The PC is"), 13, "TextMuted", wrap: true).With(t => t.TextAlignment = TextAlignment.Center),
            SoftButton.Action(Texts.Mcp_TryAgain, () => _ = LoadAsync()).With(b => b.HorizontalAlignment = HorizontalAlignment.Center)).With(c => c.MinHeight = 120),
        _ => null,
    };

    private FrameworkElement Node(UiNode node) => node switch
    {
        UiNode.Text t => Words(t),
        UiNode.Items i => Kit.Column(8, [.. i.items.Select(Node)]),
        UiNode.Stack { horizontal: true } s => Kit.Row(8, [.. s.children.Select(Node)]),
        UiNode.Stack s => Kit.Column(8, [.. s.children.Select(Node)]),
        UiNode.Button b => SoftButton.Action(b.title, () => _ = ActAsync(b.action, []), prominent: b.role is null, destructive: b.role == "destructive").Id("fd.declarative.button." + b.action).With(x => x.HorizontalAlignment = HorizontalAlignment.Left),
        UiNode.Form f => Form(f),
        UiNode.TimeChart c => Chart(c),
        UiNode.Gauge g => Kit.Column(4, Kit.Text(g.label, 12, "Text"), new ProgressBar { Minimum = g.min, Maximum = Math.Max(g.max, g.min + 1e-9), Value = Math.Clamp(g.value, g.min, Math.Max(g.max, g.min)), Foreground = Tokens.Brush("Accent") }.Named(g.label)),
        UiNode.Table t => Table(t),
        UiNode.Image i => Picture(i),
        UiNode.VideoStream => Notice(AppIcon.VideoOff, Texts.Ext_NoVideo, 120),
        UiNode.ApprovalCard a => Approval(a),
        _ => Notice(AppIcon.Unknown, Texts.Ext_NotSupported, 0),
    };

    private static TextBlock Words(UiNode.Text t)
    {
        var (size, brush, weight) = t.style switch
        {
            "title" => (20.0, "Text", FontWeights.SemiBold), "headline" => (13, "Text", FontWeights.SemiBold), "caption" => (11, "Text", FontWeights.Normal), "secondary" => (11, "TextMuted", FontWeights.Normal),
            _ => (13, "Text", FontWeights.Normal),
        };
        return Kit.Text(t.text, size, brush, weight, wrap: true, mono: t.style == "mono").Id("fd.declarative.text");
    }

    private static Border Notice(AppIcon icon, string words, double height) => new()
    {
        MinHeight = height, CornerRadius = new CornerRadius(8), Background = height > 0 ? Tokens.Brush("TextMuted", 0.08) : null,
        Child = Kit.Row(6, Kit.Icon(icon, 13, "TextMuted"), Kit.Text(words, 12, "TextMuted")).With(r => { r.VerticalAlignment = VerticalAlignment.Center; r.HorizontalAlignment = height > 0 ? HorizontalAlignment.Center : HorizontalAlignment.Left; }),
    };

    private StackPanel Form(UiNode.Form f)
    {
        var values = Rust.UiFormValues(f.fields);
        var column = Kit.Column(12);
        foreach (var field in f.fields)
        {
            void Set(string value) => values[field.id] = value;
            FrameworkElement control;
            if (field.kind == UiFieldKind.Toggle) control = Fields.Switch(values[field.id] == "true", on => Set(on ? "true" : "false"), field.label);
            else
            {
                var box = Fields.Text(values[field.id], field.placeholder ?? "", field.kind == UiFieldKind.Number ? 120 : double.NaN, label: field.label);
                if (field.kind == UiFieldKind.Number) box.TextAlignment = TextAlignment.Right;
                box.TextChanged += (_, _) => Set(box.Text);
                control = box;
            }
            column.Children.Add(field.kind is UiFieldKind.Toggle or UiFieldKind.Number ? Kit.Line(8, ("*", Kit.Text(field.label, 13)), ("Auto", control)) : Kit.Column(4, Kit.Text(field.label, 12, "TextMuted"), control));
        }
        column.Children.Add(SoftButton.Action(Texts.Ext_Save, () => _ = ActAsync(f.submit, values), prominent: true).With(b => b.HorizontalAlignment = HorizontalAlignment.Right));
        return column;
    }

    private static Grid Table(UiNode.Table t)
    {
        var grid = new Grid { ColumnSpacing = 16, RowSpacing = 6 };
        foreach (var _ in t.columns) grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        void Put(UIElement cell, int row, int column, int span = 1)
        {
            while (grid.RowDefinitions.Count <= row) grid.RowDefinitions.Add(new() { Height = GridLength.Auto });
            Grid.SetRow((FrameworkElement)cell, row);
            Grid.SetColumn((FrameworkElement)cell, column);
            Grid.SetColumnSpan((FrameworkElement)cell, span);
            grid.Children.Add(cell);
        }
        for (var c = 0; c < t.columns.Count; c++) Put(Kit.Text(t.columns[c], 11, "TextMuted", FontWeights.SemiBold), 0, c);
        Put(Kit.Rule("Divider"), 1, 0, Math.Max(1, t.columns.Count));
        for (var r = 0; r < t.rows.Count; r++) for (var c = 0; c < Math.Min(t.columns.Count, t.rows[r].Count); c++) Put(Kit.Text(t.rows[r][c], 12, wrap: true).With(x => x.MaxLines = 2), r + 2, c);
        return grid;
    }

    private Border Picture(UiNode.Image i)
    {
        var box = new Border { MinHeight = 44, CornerRadius = new CornerRadius(8), Background = Tokens.Brush("TextMuted", 0.08) }.Named(i.alt);
        box.Loaded += async (_, _) =>
        {
            if (box.Child is not null) return;
            // Its own files come through the daemon, with the credential of the connection.
            var data = i.assetUrl.StartsWith('/') ? await services.Conversation.Source.BytesAsync(i.assetUrl) is ( >= 200 and < 300, var body, _) ? body : null : (await services.Conversation.Media.LoadAsync(i.assetUrl, null)).Data;
            if (data is not null && await Pictures.OfAsync(data) is { } picture) box.Child = new Image { Source = picture.Source, Stretch = Stretch.Uniform };
        };
        return box;
    }

    /// <summary>The card of the approvals; the verb goes by the name the Mac gives it.</summary>
    private Approvals.ApprovalCard Approval(UiNode.ApprovalCard a) =>
        new(new Approvals.ApprovalAsk(Rust.ApprovalSummary(Texts.Ext_AsksApproval, null, null)) { Name = Texts.Ext_AsksApproval, Id = "fd.ext.approval" }, (verb, note) =>
        {
            var name = verb.ToString();
            _ = ActAsync("approval.answer", new() { ["request_id"] = a.requestId, ["verb"] = char.ToLowerInvariant(name[0]) + name[1..], ["feedback"] = note ?? "" });
        });

    /// <summary>Lines over the time, a color for each series.</summary>
    private static StackPanel Chart(UiNode.TimeChart c)
    {
        string[] inks = ["Accent", "HueOrange", "HueTeal", "ToneProactive"];
        const double height = 140;
        var canvas = new Canvas { Height = height }.Named($"{c.unit ?? Texts.Ext_Value}: {string.Join(", ", c.series.Select(s => $"{s.name} {(s.points.Count > 0 ? s.points[^1].value : 0):0.##}"))}");
        var points = c.series.SelectMany(s => s.points).ToList();
        canvas.SizeChanged += (_, e) =>
        {
            canvas.Children.Clear();
            if (points.Count == 0) return;
            double t0 = points.Min(p => p.atMs), t1 = Math.Max(t0 + 1, points.Max(p => p.atMs)), low = Math.Min(0, points.Min(p => p.value)), high = Math.Max(low + 1e-9, points.Max(p => p.value));
            for (var i = 0; i < c.series.Count; i++)
            {
                var line = new Polyline { Stroke = Tokens.Brush(inks[i % inks.Length]), StrokeThickness = 2, StrokeLineJoin = PenLineJoin.Round };
                foreach (var p in c.series[i].points.OrderBy(p => p.atMs)) line.Points.Add(new((p.atMs - t0) / (t1 - t0) * e.NewSize.Width, height - 4 - (p.value - low) / (high - low) * (height - 8)));
                canvas.Children.Add(line);
            }
        };
        var legend = c.series.Count < 2 ? null : new WrapRow(12).Fill(c.series.Select((s, i) => (UIElement)Kit.Row(4, new Ellipse { Width = 8, Height = 8, Fill = Tokens.Brush(inks[i % inks.Length]) }, Kit.Text(s.name, 11, "TextMuted"))));
        return Kit.Column(6, Kit.Text(c.unit ?? Texts.Ext_Value, 11, "TextMuted"), canvas, legend);
    }
}

/// <summary>"About this page": the long explanations of a page, behind a button (PageInfo.swift).</summary>
internal static class PageInfo
{
    /// <summary>What stays under the section, and what goes behind the button; "" for nothing.</summary>
    public static (string Inline, string Note) Split(string text)
    {
        var s = Rust.SplitPageInfo(text);
        return (s.inline ?? "", s.more ?? "");
    }

    /// <summary>Null for a page without notes.</summary>
    public static SoftButton? Button(string page, IReadOnlyList<(string Title, string Text)> notes)
    {
        if (notes.Count == 0) return null;
        var list = Kit.Column(18, [Kit.Text(page, 15, "Text", FontWeights.SemiBold, wrap: true).Heading(1), .. notes.Select(n => Kit.Column(4, n.Title.Length == 0 ? null : Kit.Text(n.Title, 12, "Text", FontWeights.SemiBold, wrap: true).Heading(2),
            Kit.Text(n.Text, 12, "TextMuted", wrap: true).With(t => { t.IsTextSelectionEnabled = true; t.LineHeight = 18; })))]);
        var button = SoftButton.OfIcon(AppIcon.Info, Texts.Page_About, null, 32, 17, "Text").Id("fd.page.info");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(button, Texts.Page_AboutHint);
        button.Flyout = new Flyout { Content = new ScrollViewer { MaxHeight = 460, Content = list.With(l => l.Width = 324) } };
        return button;
    }
}

/// <summary>"Save to workspace" of a plan: its path in the project.</summary>
internal static class SavePlanDialog
{
    public static async Task ShowAsync(XamlRoot root, AppServices services, string path, string plan)
    {
        var box = Fields.Text(path, Texts.Plan_Path, double.NaN, label: Texts.Plan_Path);
        var dialog = new ContentDialog
        {
            XamlRoot = root, Title = Texts.Plan_Save, Content = box, PrimaryButtonText = Texts.Ext_Save, CloseButtonText = Texts.Common_Cancel, DefaultButton = ContentDialogButton.Primary,
            IsPrimaryButtonEnabled = path.Trim().Length > 0, RequestedTheme = ((FrameworkElement)root.Content).ActualTheme,
        };
        box.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = box.Text.Trim().Length > 0;
        try { if (await dialog.ShowAsync() == ContentDialogResult.Primary) await services.Conversation.SavePlanAsync(box.Text.Trim(), plan); }
        catch (System.Runtime.InteropServices.COMException) { }
    }
}
