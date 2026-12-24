using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Core;
using Fondation.App.Navigation;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using Rows = Fondation.App.Conversation.Rows;
using TimelineEntry = Fondation.App.Core.TimelineEntry;

namespace Fondation.App.Approvals;

/// <summary>A row drawn from the raw fields of its item: made again only when they change.</summary>
internal abstract partial class RequestRow : UserControl, ITimelineRow
{
    private string? drawn;

    protected RequestRow(RowContext context)
    {
        Context = context;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
    }

    protected RowContext Context { get; }
    protected AppServices Services => Context.Services;
    protected ThreadPageViewModel Page => Context.Page ?? Services.Conversation.Page;
    protected RequestsModel Requests => Services.Approvals!.Requests;

    public void Update(TimelineEntry item)
    {
        if (RequestsModel.KindOf(Page.Model.ItemJson(item.Id)) is not { } kind || kind == drawn) return;
        drawn = kind;
        Draw(kind);
    }

    protected abstract void Draw(string kind);
}

/// <summary>An approval in the thread: the card while it waits, one gray line after (TimelineApprovalRow).</summary>
internal sealed partial class ApprovalRow : RequestRow
{
    private ApprovalCard? card;
    private DispatcherTimer? late;
    private string? request;

    public ApprovalRow(RowContext c) : base(c)
    {
        Update(c.Item);
        Unloaded += (_, _) => late?.Stop();
        this.While(() => { Services.Approvals!.PanelRequestsChanged += Hide; Hide(); }, () => Services.Approvals!.PanelRequestsChanged -= Hide);
    }

    /// <summary>The page of a bot asks for it in its own panel: nothing here until it is answered.</summary>
    private void Hide() => this.Shown(request is null || !Services.Approvals!.PanelRequests.Contains(request));

    protected override void Draw(string kind)
    {
        late?.Stop();
        (card, request) = (null, null);
        if (Rust.ApprovalCard(kind, ProjectInfo.IsBotProject(Page.Thread?.projectId), false) is not { } a) { Content = null; return; }
        if (!a.pending)
        {
            Hide();
            Content = new ApprovalTrace(a.outcome, a.action, a.detail).Pad(26, 0, 0, 0);
            return;
        }
        request = a.requestId;
        Hide();
        var ask = new ApprovalAsk(a.summary)
        {
            Subject = a.subject, Source = a.source, Command = a.command, Details = a.details, Name = a.accessibilityLabel, Id = "fd.approval.card",
            Preview = a.previewPath is { } path ? new ActionPreview(Services, path, a.previewTarget) : null,
        };
        card = new ApprovalCard(ask, Context.ReadOnly || request is not { } id ? null : (verb, note) => _ = AnswerAsync(id, verb, note));
        // At the left of the column, 480 at most.
        var place = new Grid { ColumnDefinitions = { new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MaxWidth = 480 }, new ColumnDefinition { Width = new GridLength(0.0001, GridUnitType.Star) } }, Children = { card } };
        Content = place.Pad(26, 4, 0, 4);
    }

    private async Task AnswerAsync(string requestId, ApprovalVerb verb, string? note)
    {
        if (card is not { } mine) return;
        mine.Waiting = true;
        // An answer that brings nothing back gives the buttons back after a while.
        late?.Stop();
        late = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(Rust.AnswerTimeout().afterMs) };
        late.Tick += (_, _) => { late?.Stop(); mine.Waiting = false; };
        late.Start();
        if (await Requests.ApproveAsync(Context.ThreadId, requestId, verb, note)) return;
        late?.Stop();
        mine.Waiting = false;
    }
}

/// <summary>A question in the thread: a line while it is open (the composer answers it), what was answered after.</summary>
internal sealed partial class QuestionRow : RequestRow
{
    public QuestionRow(RowContext c) : base(c) => Update(c.Item);

    protected override void Draw(string kind)
    {
        using var json = JsonDocument.Parse(kind);
        string? Field(string name) => json.RootElement.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        var (answer, prompt) = (Field("answer"), Field("prompt") ?? "");
        if (answer is not null && Rust.RequestQuestions(kind).Count > 0 && Rust.AnsweredForm(kind) is { } form) { Content = Record(form); return; }
        var words = answer is null ? Texts.Question_InputRequested : Texts.Question_AnsweredSeveral;
        var said = answer is { Length: > 0 } ? answer.ReplaceLineEndings(" ") : null;
        var line = Kit.Line(8, ("16", Kit.Icon(AppIcon.Chat, 12)), ("Auto", Kit.Text(words, 12, "FgMuted")),
            ("*", Kit.Row(8, Kit.Text("· " + prompt.ReplaceLineEndings(" "), 12, "FgMuted").With(t => { t.Opacity = 0.7; t.MaxWidth = 440; }),
                said is null ? null : Kit.Text(said, 12, "Fg", FontWeights.Medium).With(t => t.MaxWidth = 240))));
        Content = new Grouped(line.Pad(0, 4, 0, 4)).Named(said is null ? $"{words} · {prompt}" : $"{words} · {prompt}, {said}", "fd.question.record");
    }

    /// <summary>The form once it is settled (QuestionFormSummary).</summary>
    private static Grouped Record(AnsweredForm form)
    {
        var column = Kit.Column(6, Kit.Row(6, Rows.Symbol(form.outcome is null ? "checkmark.bubble" : "bubble.left", 12, "FgMuted"), Kit.Text(form.header, 12, "FgMuted", FontWeights.Medium)));
        foreach (var q in form.questions)
        {
            var answer = q.answer is { } a ? Kit.Text(a, 12.5, "Fg", FontWeights.Medium, wrap: true).With(t => t.IsTextSelectionEnabled = true) : null;
            column.Children.Add(Kit.Line(8, ("Auto", q.header.Length == 0 ? null : QuestionFormView.Chip(q.header).With(c => c.VerticalAlignment = VerticalAlignment.Top)),
                ("*", Kit.Column(2, Kit.Text(q.question, 12, "FgMuted", wrap: true), answer))));
        }
        if (form.chatAnswer is { } said) column.Children.Add(Kit.Text(said, 12.5, "Fg", wrap: true));
        return new Grouped(new Border { CornerRadius = new CornerRadius(9), Padding = new Thickness(10), Background = Tokens.Brush("Pill", 0.45), Child = column }).Named(Texts.Question_Several, "fd.question.summary");
    }
}

/// <summary>A report to the Fondation team, that leaves only with "Send" (FeedbackRequestCard).</summary>
internal sealed partial class FeedbackRow : RequestRow
{
    private bool include = true, sent;

    public FeedbackRow(RowContext c) : base(c) => Update(c.Item);

    protected override void Draw(string kind)
    {
        if (Rust.FeedbackCard(kind) is not { } f) { Content = null; return; }
        using var json = JsonDocument.Parse(kind);
        var prompt = json.RootElement.TryGetProperty("prompt", out var p) && p.ValueKind == JsonValueKind.String ? p.GetString()! : "";
        var report = prompt.Length == 0 ? null : new Border
        {
            CornerRadius = new CornerRadius(6), Padding = new Thickness(8), Background = Tokens.Brush("Fg04"),
            Child = Kit.Text(prompt, 12, "TextMuted", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true),
        };
        var column = Kit.Column(10, Cards.Title(Texts.Feedback_Title), Cards.Words(Texts.Feedback_Detail), report);
        if (f.answered is not null) column.Children.Add(Kit.Text(f.declined ? Texts.Feedback_NotSent : Texts.Feedback_Sent, 12, "TextMuted", FontWeights.Medium).Id("fd.feedback.status"));
        else if (f.requestId is { } id && !Context.ReadOnly) Ask(column, id);
        Content = new Grouped(Kit.Box(column, "WarmCard", "SurfaceBorder", 10, new Thickness(12))).Named(Texts.Feedback_Title, "fd.feedback.card");
    }

    private void Ask(StackPanel column, string id)
    {
        var note = Kit.Text(include ? Texts.Feedback_With : Texts.Feedback_Without, 11, "TextMuted", wrap: true);
        var with = Fields.Switch(include, on => { include = on; note.Text = on ? Texts.Feedback_With : Texts.Feedback_Without; }, Texts.Feedback_Include).Id("fd.feedback.include");
        column.Children.Add(Kit.Line(12, ("*", Kit.Column(1, Kit.Text(Texts.Feedback_Include, 13, "Text"), note)), ("Auto", with)));
        SoftButton no = null!, yes = null!;
        no = Cards.Button(Texts.Feedback_DontSend, () => Answer(false)).Id("fd.feedback.decline");
        yes = Cards.Button(Texts.Feedback_Send, () => Answer(true), primary: true).Id("fd.feedback.send");
        column.Children.Add(Cards.End(no, yes));

        async void Answer(bool send)
        {
            if (sent) return;
            sent = true;
            no.IsEnabled = yes.IsEnabled = false;
            if (await Requests.AnswerFeedbackAsync(Context.ThreadId, id, send, include)) return;
            sent = false;
            no.IsEnabled = yes.IsEnabled = true;
        }
    }
}
