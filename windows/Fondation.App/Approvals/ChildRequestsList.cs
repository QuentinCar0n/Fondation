using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Approvals;

/// <summary>
/// The questions and approvals of the sub-agents of the open thread, above its composer (MacChildRequestsInline): at
/// most 320 high. Read again every 3 seconds while the thread is on screen.
/// </summary>
internal sealed partial class ChildRequestsList : UserControl
{
    private static readonly TimeSpan Pace = TimeSpan.FromSeconds(3);
    private readonly AppServices services;
    private readonly ChildRequests model;
    private readonly StackPanel rows = new();
    private readonly Dictionary<string, IChildRow> views = [];

    public ChildRequestsList(AppServices services)
    {
        this.services = services;
        model = services.Approvals!.Children;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Content = new Border
        {
            CornerRadius = new CornerRadius(16), Background = Glass.Brush(), BorderBrush = Tokens.Brush("GlassBorder"), BorderThickness = new Thickness(1),
            Child = new ScrollViewer { MaxHeight = 320, Content = rows, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
        }.With(b => Motion.Shadow(b, 16));
        this.While(() => { model.Changed += Draw; Draw(); }, () => model.Changed -= Draw);
        Motion.Every(this, Pace, () => { if (XamlRoot is { IsHostVisible: true }) _ = model.RefreshAsync(); });
        this.Shown(false);
    }

    private void Draw()
    {
        var list = model.All;
        this.Shown(list.Count > 0 && services.Shell.HasThread);
        foreach (var gone in views.Keys.Where(k => list.All(r => r.id != k)).ToList())
        {
            rows.Children.Remove((UIElement)views[gone]);
            views.Remove(gone);
        }
        for (var i = 0; i < list.Count; i++)
        {
            var r = list[i];
            if (!views.TryGetValue(r.id, out var view))
            {
                views[r.id] = view = r.kind is ChildRequestKind.Question q ? new ChildQuestionRow(model, r, q) : new ChildApprovalRow(model, r, (ChildRequestKind.Approval)r.kind);
                rows.Children.Insert(Math.Min(i, rows.Children.Count), (UIElement)view);
            }
            view.Draw(model.IsAnswering(r.id), model.Errors.GetValueOrDefault(r.id, ""));
        }
    }

    internal interface IChildRow
    {
        void Draw(bool waiting, string error);
    }
}

/// <summary>"Approval from Fix login tests", and the shared card without a note.</summary>
internal sealed partial class ChildApprovalRow : GroupView, ChildRequestsList.IChildRow
{
    private readonly ApprovalCard card;
    private readonly TextBlock error = Kit.Text("", 13, "Stop", wrap: true).Id("fd.child.error");

    public ChildApprovalRow(ChildRequests model, ChildRequest r, ChildRequestKind.Approval a)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var command = a.command is { } c && c.Trim().Length > 0 ? c : null;
        card = new ApprovalCard(new ApprovalAsk(Rust.ApprovalSummary(a.message, command, null)) { Command = command, Note = false }, r.requestId is null ? null : (Action<ApprovalVerb, string?>)((verb, _) => model.ApproveAsync(r, verb)));
        Content = Kit.Column(8, Kit.Text(r.title, 13, "Fg", FontWeights.SemiBold), card, error).With(p => p.Padding = new Thickness(14, 8, 14, 8));
        this.Named(r.title, "fd.child.approval");
    }

    public void Draw(bool waiting, string error)
    {
        card.Waiting = waiting;
        this.error.Text = error;
        this.error.Shown(error.Length > 0);
    }
}

/// <summary>"Fix login tests asks": its options, or a typed answer.</summary>
internal sealed partial class ChildQuestionRow : GroupView, ChildRequestsList.IChildRow
{
    private readonly ChildRequests model;
    private readonly ChildRequest request;
    private readonly List<SoftButton> options = [];
    private readonly TextBox field;
    private readonly SoftButton send;
    private bool waiting;

    public ChildQuestionRow(ChildRequests model, ChildRequest r, ChildRequestKind.Question q)
    {
        (this.model, request) = (model, r);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var fill = Tokens.Brush("Fg", Tokens.Dark ? 0.08 : 0.05);
        foreach (var o in q.options)
        {
            options.Add(new SoftButton
            {
                MinHeight = 44, CornerRadius = new CornerRadius(12), Padding = new Thickness(14, 0, 14, 0), HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left, Background = fill,
                Content = Kit.Text(o, 15, "Fg", FontWeights.Medium, wrap: true),
            }.Does(() => _ = SendAsync(o)).Named(o, "fd.child.question.option"));
        }
        field = new TextBox
        {
            PlaceholderText = q.placeholder, FontSize = 15, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 44, MaxHeight = 104, CornerRadius = new CornerRadius(22), Padding = new Thickness(14, 11, 14, 11),
            Background = fill, BorderThickness = new Thickness(0),
        }.Named(q.placeholder, "fd.child.question.field");
        foreach (var key in new[] { "TextControlBackgroundPointerOver", "TextControlBackgroundFocused" }) field.Resources[key] = fill;
        field.Resources["TextControlBorderThemeThicknessFocused"] = new Thickness(0);
        field.TextChanged += (_, _) => Ready();
        field.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter || ChatViews.RowSurface.Down(VirtualKey.Shift)) return;
            e.Handled = true;
            _ = SendAsync(field.Text);
        };
        send = new SoftButton { Width = 44, Height = 44, CornerRadius = new CornerRadius(22), Content = Kit.Icon(AppIcon.Send, 18, "OnAccent") }
            .Colors("Accent", "Fg06").Does(() => _ = SendAsync(field.Text)).Tip(q.sendLabel).Named(q.sendLabel, "fd.child.question.send");
        Content = Kit.Column(8, Kit.Text(r.title, 14, "Fg", FontWeights.Bold), Kit.Text(q.prompt, 15, "Fg", wrap: true), options.Count == 0 ? null : Kit.Column(6, [.. options]), Kit.Line(8, ("*", field), ("Auto", send)))
            .With(p => p.Padding = new Thickness(14, 8, 14, 8));
        this.Named(r.title, "fd.child.question");
        Ready();
    }

    public void Draw(bool waiting, string error)
    {
        this.waiting = waiting;
        foreach (var o in options) o.IsEnabled = !waiting;
        Ready();
    }

    private void Ready() => (send.IsEnabled, send.Opacity) = !waiting && field.Text.Trim().Length > 0 ? (true, 1.0) : (false, 0.5);

    private async Task SendAsync(string text)
    {
        // Refused or lost, the answer stays for another try.
        if (!waiting && await model.AnswerAsync(request, text)) field.Text = "";
    }
}
