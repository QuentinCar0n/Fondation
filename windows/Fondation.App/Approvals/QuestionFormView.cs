using Fondation.App.Controls;
using Fondation.App.Markdown;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.Approvals;

/// <summary>
/// Several questions in one card (QuestionFormCard.swift): a section for each, options with what they say and a
/// preview, a free answer, then Skip and Submit. The fields stay while the rest is drawn again.
/// </summary>
internal sealed partial class QuestionFormView : UserControl
{
    private readonly PendingQuestion question;
    private readonly List<QuestionSection> sections;
    private readonly ContentPresenter progress = new();
    private readonly TextBlock error = Kit.Text("", 12, "DiffRed", wrap: true).Id("fd.question.error");
    private readonly SoftButton submit;
    private readonly SoftButton? skip;
    private readonly ProgressRing ring = new() { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0 };

    public QuestionFormView(PendingQuestion question)
    {
        this.question = question;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var several = question.Questions.Count > 1;
        sections = [.. question.Questions.Select((_, i) => new QuestionSection(question, i))];
        submit = SoftButton.Action(question.Form.submitLabel, () => _ = question.SubmitFormAsync(), prominent: true).Named(question.Form.submitAccessibilityLabel, "fd.question.submit");
        ((StackPanel)submit.Content).Children.Insert(0, ring);
        ring.Foreground = Tokens.Brush("OnAccent");
        skip = !question.Dismissible ? null : SoftButton.Action(Texts.Question_Skip, () => _ = question.DismissAsync()).Tip(Texts.Question_SkipTip).Named(Texts.Question_SkipLabel, "fd.question.skip");
        var column = Kit.Column(14, several ? progress : null);
        for (var i = 0; i < sections.Count; i++)
        {
            column.Children.Add(sections[i]);
            if (i < sections.Count - 1) column.Children.Add(Kit.Rule());
        }
        column.Children.Add(error);
        var hint = several ? Kit.Text(Texts.Question_Keys, 11, "FgMuted").With(t => t.Opacity = 0.8).Tip(Texts.Question_Keys) : (UIElement)new Border();
        column.Children.Add(Kit.Line(10, ("*", hint), ("Auto", skip), ("Auto", submit)));
        column.Padding = new Thickness(24, 4, 16, 12);
        Content = column;
        Draw();
    }

    /// <summary>Brings the views up to date in place: the keyboard stays where it is.</summary>
    public void Draw()
    {
        progress.Content = Progress();
        foreach (var s in sections) s.Draw();
        error.Text = question.Error;
        error.Shown(question.Error.Length > 0);
        var ready = question.Form.canSubmit && !question.Responding;
        (submit.IsEnabled, submit.Opacity) = (ready, ready ? 1 : 0.5);
        ring.Shown(question.Responding);
        if (skip is not null) skip.IsEnabled = !question.Responding;
    }

    private StackPanel Progress()
    {
        var form = question.Form;
        var bars = Kit.Row(4, [.. form.questions.Select((q, i) => new Border
        {
            Height = 4, Width = i == question.Active ? 18 : 8, CornerRadius = new CornerRadius(2), Background = q.answered ? Tokens.Brush("Accent") : Tokens.Brush("Fg", i == question.Active ? 0.35 : 0.12),
        })]).Decorative();
        return Kit.Row(8, bars, Kit.Text(form.progress ?? "", 11.5, "FgMuted").Digits().Id("fd.question.progress"));
    }

    internal static Border Chip(string header) => new()
    {
        CornerRadius = new CornerRadius(9), Padding = new Thickness(7, 2, 7, 2), Background = Tokens.Brush("Accent", 0.12), VerticalAlignment = VerticalAlignment.Center,
        Child = Kit.Text(header.ToUpper(System.Globalization.CultureInfo.CurrentCulture), 10, "Accent", FontWeights.SemiBold).With(t => t.CharacterSpacing = 80),
    };
}

/// <summary>One question of the form.</summary>
internal sealed partial class QuestionSection : GroupView
{
    private readonly PendingQuestion question;
    private readonly int at;
    private readonly RoleIcon answered = Kit.Icon(AppIcon.CheckCircle, 13, "Accent").Named(Texts.Question_Answered);
    private readonly List<QuestionOption> options = [];
    private readonly ContentPresenter preview = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly Border bar = new() { Width = 2, CornerRadius = new CornerRadius(1), Background = Tokens.Brush("Accent"), HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(0, 2, 0, 2) };
    private readonly StackPanel parts;
    private readonly TextBox? other;
    private readonly Border? free;
    private readonly RoleIcon pencil = Kit.Icon(AppIcon.Edit, 12);
    private string? hovered, shown;
    private bool writing;

    public QuestionSection(PendingQuestion question, int at)
    {
        (this.question, this.at) = (question, at);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var (q, view) = (question.Questions[at], question.Form.questions[at]);
        answered.IconVariant = FluentIcons.Common.IconVariant.Filled;
        var hint = !q.multiSelect || q.options.Count == 0 ? null : q.minSelections is > 1 and var least ? Texts.Question_AtLeast.Fill(("n", least)) : Texts.Question_All;
        var head = Kit.Line(6, ("Auto", q.header.Length == 0 ? null : QuestionFormView.Chip(q.header)), ("Auto", hint is null ? null : Kit.Text(hint, 11.5, "FgMuted")), ("*", new Border()), ("Auto", answered));
        var words = new SelectableText(new TextLook(14, "Fg") { Weight = FontWeights.Medium, Leading = 0.2 }).Set(Rust.MarkdownInline(q.question, new MarkdownOptions(false, [], [], false)));
        for (var n = 0; n < view.options.Count; n++) options.Add(new QuestionOption(question, at, n, Hover));
        if (view.allowsCustom)
        {
            other = Other(q);
            var line = new Grid { ColumnSpacing = 10, ColumnDefinitions = { new() { Width = new GridLength(16) }, new() { Width = new GridLength(1, GridUnitType.Star) } }, Children = { pencil, other } };
            Grid.SetColumn(other, 1);
            free = new Border { CornerRadius = new CornerRadius(7), Padding = new Thickness(8, 0, 8, 0), Background = Tokens.Brush("Pill", 0.6), BorderThickness = new Thickness(1), Child = line };
        }
        parts = Kit.Column(7, head, words.View, options.Count == 0 ? null : Kit.Column(2, [.. options.Select(o => o.View)]), preview, free);
        var body = new Grid { Background = Tokens.Clear, Children = { parts, bar } };
        body.Tapped += (_, _) => question.Activate(at);
        Content = body;
        this.Named(q.header.Length > 0 ? q.header : Texts.Question_Number.Fill(("n", at + 1)), "fd.question.section");
    }

    public void Draw()
    {
        var (q, view) = (question.Questions[at], question.Form.questions[at]);
        var active = at == question.Active && question.Questions.Count > 1;
        answered.Shown(view.answered);
        bar.Shown(active);
        parts.Margin = new Thickness(active ? 10 : 0, 0, 0, 0);
        AutomationProperties.SetItemStatus(this, active ? Texts.Question_Selected : "");
        for (var n = 0; n < options.Count; n++) options[n].Draw(view.options[n], active);
        Preview();
        if (other is null) return;
        var text = question.DraftOf(q.id)?.custom ?? q.initialAnswer ?? "";
        if (Plain(other.Text) != text) { writing = true; other.Text = text; writing = false; }
        other.IsEnabled = !question.Responding;
        var typed = text.Trim().Length > 0;
        pencil.Foreground = Tokens.Brush(typed ? "Accent" : "FgMuted");
        free!.BorderBrush = typed ? Tokens.Brush("Accent", 0.7) : Tokens.Clear;
    }

    private void Hover(string? text)
    {
        hovered = text;
        Preview();
    }

    /// <summary>Of the option under the pointer, else of the chosen one.</summary>
    private void Preview()
    {
        var text = hovered ?? question.Form.questions[at].options.Find(o => o.selected && o.preview is not null)?.preview;
        if (text == shown && preview.Content is null == text is null) return;
        shown = text;
        preview.Shown(text is not null);
        preview.Content = text is null ? null : new Grouped(Kit.Box(Kit.Column(4, Kit.Text(Texts.Question_Preview, 10.5, "FgMuted", FontWeights.SemiBold),
            Kit.Text(text, 11.5, "Fg", wrap: true, mono: true).With(t => { t.Opacity = 0.9; t.IsTextSelectionEnabled = true; })), "CodeBg", "Border", 7, new Thickness(9))).Named(Texts.Question_Preview, "fd.question.preview");
    }

    private static string Plain(string text) => text.Replace("\r\n", "\n").Replace('\r', '\n');

    private TextBox Other(UserInputQuestion q)
    {
        var box = new TextBox
        {
            PlaceholderText = q.options.Count == 0 ? Texts.Question_YourAnswer : Texts.Question_Other, FontSize = 13, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, BorderThickness = new Thickness(0),
            Background = Tokens.Clear, MinHeight = 28, MaxHeight = 88, Padding = new Thickness(0, 5, 0, 5), VerticalAlignment = VerticalAlignment.Center,
        }.Named(q.options.Count == 0 ? Texts.Question_YourAnswer : Texts.Question_OtherAnswer, "fd.question.other");
        foreach (var key in new[] { "TextControlBackgroundPointerOver", "TextControlBackgroundFocused", "TextControlBorderBrushFocused", "TextControlBorderBrushPointerOver" }) box.Resources[key] = Tokens.Clear;
        box.TextChanged += (_, _) => { if (!writing) question.Type(at, Plain(box.Text)); };
        box.GotFocus += (_, _) => question.OtherFocused = true;
        box.LostFocus += (_, _) => question.OtherFocused = false;
        box.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter || ChatViews.RowSurface.Down(VirtualKey.Shift)) return;
            e.Handled = true;
            question.Confirm(at);
        };
        return box;
    }
}

/// <summary>An option of a form: a mark, its label, what it says more, its digit.</summary>
internal sealed class QuestionOption
{
    // A class made from SoftButton cannot take its style: the button is a part.
    public SoftButton View { get; } = new();
    private readonly PendingQuestion question;
    private readonly bool several;
    private readonly ContentPresenter mark = new() { VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 1, 0, 0) };
    private readonly TextBlock label;
    private readonly Border? badge;

    public QuestionOption(PendingQuestion question, int section, int at, Action<string?> hover)
    {
        this.question = question;
        several = question.Questions[section].multiSelect;
        var o = question.Form.questions[section].options[at];
        label = Kit.Text(o.label, 13, "Fg", FontWeights.Medium, wrap: true);
        var words = Kit.Column(2, label, o.description is { } d ? Kit.Text(d, 12, "FgMuted", wrap: true) : null);
        if (at < 9)
        {
            badge = Kit.Box(Kit.Text((at + 1).ToString(), 10.5, "FgMuted", FontWeights.Medium).Digits().With(t => t.HorizontalAlignment = HorizontalAlignment.Center), "Pill", "Border", 4);
            (badge.Width, badge.Height, badge.VerticalAlignment) = (18, 18, VerticalAlignment.Top);
            AutomationProperties.SetHelpText(View, Texts.Question_Press.Fill(("n", at + 1)));
        }
        View.HorizontalAlignment = HorizontalAlignment.Stretch;
        View.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        View.CornerRadius = new CornerRadius(7);
        View.Padding = new Thickness(8, 6, 8, 6);
        View.BorderThickness = new Thickness(1);
        var eye = o.preview is null ? null : Kit.Icon(AppIcon.Eye, 12).With(e => e.VerticalAlignment = VerticalAlignment.Top).Pad(0, 2, 0, 0).Named(Texts.Question_HasPreview);
        View.Content = Kit.Line(10, ("15", mark), ("*", words), ("Auto", eye), ("Auto", badge));
        View.Named(o.description is { } more ? $"{o.label}, {more}" : o.label, "fd.question.option");
        View.Click += (_, _) => question.Toggle(section, o.value);
        if (o.preview is not { } preview) return;
        View.PointerEntered += (_, _) => hover(preview);
        View.PointerExited += (_, _) => hover(null);
    }

    public void Draw(QuestionOptionView o, bool keys)
    {
        mark.Content = QuestionDrawer.Mark(several, o.selected, 15, Tokens.Brush(o.selected ? "Accent" : "Fg"), Tokens.Brush("OnAccent"));
        label.Opacity = o.selected ? 1 : 0.85;
        badge?.Shown(keys);
        View.IsEnabled = !question.Responding;
        View.Background = o.selected ? Tokens.Brush("Accent", 0.10) : Tokens.Clear;
        View.HoverFill = o.selected ? Tokens.Clear : Tokens.Brush("Pill");
        View.BorderBrush = o.selected ? Tokens.Brush("Accent", 0.7) : Tokens.Clear;
        View.State(several ? o.selected ? Texts.Question_Checked : Texts.Question_Unchecked : o.selected ? Texts.Question_Selected : "");
    }
}
