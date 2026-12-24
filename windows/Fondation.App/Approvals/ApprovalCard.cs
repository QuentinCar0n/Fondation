using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Markdown;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using uniffi.fondation_client_core;

namespace Fondation.App.Approvals;

/// <summary>What an approval card shows; the words come from the core (<c>approval_card</c>, <c>approval_summary</c>).</summary>
internal sealed record ApprovalAsk(ApprovalSummary Summary)
{
    public ApprovalSubject Subject { get; init; } = ApprovalSubject.Command;

    /// <summary>Right of the header: the sub-agent that asks.</summary>
    public string? Source { get; init; }

    /// <summary>The command or the path, in the font of code.</summary>
    public string? Command { get; init; }
    public IReadOnlyList<string> Details { get; init; } = [];

    /// <summary>The app of "Always allow {app}", for a bot.</summary>
    public string? App { get; init; }

    /// <summary>In place of the icon: the face of a bot.</summary>
    public FrameworkElement? Face { get; init; }

    /// <summary>What the action is about, as the bot sees it.</summary>
    public UIElement? Preview { get; init; }

    /// <summary>False where the daemon takes no note.</summary>
    public bool Note { get; init; } = true;
    public string Name { get; init; } = "";
    public string? Id { get; init; }
}

/// <summary>
/// The card of an approval, for a thread, a sub-agent, a bot and an extension (ApprovalCard.swift): one line of plain
/// words, the command, what it risks, and Not now, Allow. The rarer answers are in the menu. Solid: it must be read.
/// </summary>
internal sealed partial class ApprovalCard : GroupView
{
    private readonly ApprovalActions actions;

    /// <param name="ask">What is asked.</param>
    /// <param name="answer">Gets the verb, and the note of "Decline with a note". Null: nobody can answer here.</param>
    public ApprovalCard(ApprovalAsk ask, Action<ApprovalVerb, string?>? answer)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var s = ask.Summary;
        actions = new ApprovalActions(ask.Subject, ask.App, ask.Note, answer ?? ((_, _) => { }));
        var details = ask.Details.Count == 0 ? null : Kit.Column(4, [.. ask.Details.Select(d => Kit.Text(d, 11.5, "FgMuted", wrap: true).With(t => t.IsTextSelectionEnabled = true))]);
        Content = Kit.Box(Kit.Column(12, Header(ask), ask.Command is { } c ? new CommandBox(c) : null, s.risk is { } r ? Risk(r) : null, details, ask.Preview, answer is null ? null : actions.Pad(0, 2, 0, 0)),
            "ApprovalFill", "ApprovalBorder", 12, new Thickness(12));
        this.Named(ask.Name.Length > 0 ? ask.Name : Texts.Approval_Header.Fill(("header", Rust.ApprovalWords().header), ("headline", s.headline)), ask.Id);
    }

    /// <summary>An answer is on its way: the buttons wait.</summary>
    public bool Waiting { set => actions.Waiting = value; }

    private static Grid Header(ApprovalAsk ask)
    {
        var tile = ask.Face ?? new Border
        {
            Width = 24, Height = 24, CornerRadius = new CornerRadius(8), Background = Tokens.Brush("Fg", Tokens.Dark ? 0.08 : 0.05),
            Child = Rows.Symbol(ask.Summary.symbol, 14, "FgMuted").With(i => i.HorizontalAlignment = HorizontalAlignment.Center),
        }.Decorative();
        var title = Kit.Line(8, ("*", Kit.Text(ask.Summary.headline, 13, "Fg", FontWeights.SemiBold, wrap: true)),
            ("Auto", ask.Source is { } source ? Kit.Text(source, 11.5, "FgMuted").With(t => t.MaxWidth = 180) : null));
        title.MinHeight = 24;
        var under = ask.Summary.subtitle is { } more
            ? Kit.Text(more, 12, "FgMuted", wrap: true).With(t => { t.MaxLines = 6; t.TextTrimming = TextTrimming.CharacterEllipsis; t.IsTextSelectionEnabled = true; }) : null;
        return Kit.Line(10, ("Auto", tile.With(t => t.VerticalAlignment = VerticalAlignment.Top)), ("*", Kit.Column(2, title, under)));
    }

    /// <summary>The only amber of the card.</summary>
    private static StackPanel Risk(ApprovalRisk risk)
    {
        var words = Rust.ApprovalRiskLabel(risk);
        return Kit.Row(5, Kit.Icon(AppIcon.Warning, 12, "NeedsYou").With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled),
            Kit.Text(words, 11.5, "NeedsYou", FontWeights.Medium).Named(Texts.Approval_Risk.Fill(("label", words)), "fd.approval.risk"));
    }
}

/// <summary>A command or a path: its first lines, with "Show all"; the middle of a huge one is left out.</summary>
internal sealed partial class CommandBox : UserControl
{
    private const int FirstLines = 4;
    private readonly ApprovalTarget target;
    private readonly ContentPresenter body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly SoftButton toggle;
    private bool open;

    public CommandBox(string text)
    {
        target = Rust.ApprovalTarget(text);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        toggle = SoftButton.Ghost(Texts.Approval_ShowAll, () => { open = !open; Draw(); }, size: 11.5, text: "FgMuted").Pad(-6, 0, 0, 0).Shown(target.folds).Id("fd.approval.showAll");
        toggle.HorizontalAlignment = HorizontalAlignment.Left;
        Content = new Border
        {
            CornerRadius = new CornerRadius(10), Padding = new Thickness(12, 10, 12, 10), Background = Tokens.Brush("Fg", Tokens.Dark ? 0.07 : 0.045), Child = Kit.Column(6, body, toggle),
        };
        Draw();
    }

    private void Draw()
    {
        if (!target.folds) body.Content = Line(target.head);
        // One line more than is shown, so that the last one ends with the mark of a cut.
        else if (!open) body.Content = Line(string.Join('\n', target.head.Split('\n', FirstLines + 2).Take(FirstLines + 1)), FirstLines);
        else
        {
            var count = target.hidden.ToString("N0", System.Globalization.CultureInfo.CurrentCulture);
            body.Content = target.hidden == 0 ? Scroll(target.head, false)
                : Kit.Column(6, Scroll(target.head, false), Kit.Text(Rust.ApprovalCutNotice(target.hidden, count), 11.5, "NeedsYou", wrap: true), Scroll(target.tail, true));
            Motion.FadeIn(body);
        }
        var words = open ? Texts.Approval_ShowLess : Texts.Approval_ShowAll;
        ((TextBlock)((StackPanel)toggle.Content).Children[0]).Text = words;
        AutomationProperties.SetHelpText(toggle.Named(words), open ? Texts.Approval_ShowLessHint : Texts.Approval_ShowAllHint);
    }

    private static TextBlock Line(string text, int lines = 0) => Kit.Text(text, 12, "Fg", wrap: true, mono: true).With(t =>
    {
        t.LineHeight = 17;
        t.IsTextSelectionEnabled = true;
        (t.MaxLines, t.TextTrimming) = (lines, lines > 0 ? TextTrimming.CharacterEllipsis : TextTrimming.None);
    });

    private static ScrollViewer Scroll(string text, bool fromEnd)
    {
        var view = new ScrollViewer { MaxHeight = 220, Content = Line(text), HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        if (fromEnd) view.Loaded += (_, _) => view.DispatcherQueue.TryEnqueue(() => view.ChangeView(null, view.ScrollableHeight, null, true));
        return view;
    }
}

/// <summary>"...", Not now, Allow (ApprovalActions.swift). The words and what each sends are the core's.</summary>
internal sealed partial class ApprovalActions : UserControl
{
    private readonly Action<ApprovalVerb, string?> answer;

    public ApprovalActions(ApprovalSubject subject, string? app, bool note, Action<ApprovalVerb, string?> answer)
    {
        this.answer = answer;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var choices = Rust.ApprovalChoices(subject, app, note);
        var words = Rust.ApprovalWords();
        SoftButton more = null!;
        more = new SoftButton { Width = 28, Height = 28, CornerRadius = new CornerRadius(14), Content = Kit.Icon(AppIcon.More, 14, "Fg"), Background = Tokens.Brush("Fg", Tokens.Dark ? 0.10 : 0.06) }
            .Does(() => Menu(more, choices.more)).Tip(words.moreOptions).Named(words.moreOptions, "fd.approval.more");
        AutomationProperties.SetHelpText(more, Texts.Approval_MoreHint);
        // The last one is Allow.
        var buttons = Kit.Row(8, [.. choices.buttons.Select((c, i) => Button(c, i == choices.buttons.Count - 1))]);
        Content = Kit.Line(8, ("Auto", more), ("*", new Border()), ("Auto", buttons));
    }

    public bool Waiting
    {
        set { IsEnabled = !value; Opacity = value ? 0.5 : 1; }
    }

    private SoftButton Button(ApprovalChoice choice, bool primary)
    {
        var text = Kit.Text(choice.title, 13, primary ? "OnAccent" : "Fg", primary ? FontWeights.SemiBold : FontWeights.Medium);
        var b = new SoftButton { MinWidth = 64, MinHeight = 28, CornerRadius = new CornerRadius(14), Padding = new Thickness(14, 0, 14, 0), Content = text };
        if (primary) b.Colors("Accent", "Fg06"); else b.Background = Tokens.Brush("Fg", Tokens.Dark ? 0.10 : 0.06);
        b.Does(() => answer(choice.verb, null)).Named(choice.title, primary ? "fd.approval.approve" : "fd.approval.decline");
        AutomationProperties.SetHelpText(b, choice.hint);
        return b;
    }

    private void Menu(FrameworkElement at, IReadOnlyList<ApprovalChoice> more)
    {
        var menu = new MenuFlyout();
        foreach (var c in more)
        {
            var declines = c.scope == ApprovalScope.Decline;
            var item = new MenuFlyoutItem { Text = c.title, Icon = Rows.Symbol(c.symbol, 16, declines ? "ToneDanger" : "Fg") };
            if (declines) item.Foreground = Tokens.Brush("ToneDanger");
            AutomationProperties.SetHelpText(item, c.hint);
            item.Click += async (_, _) =>
            {
                if (c.verb != ApprovalVerb.DeclineWithNote) answer(c.verb, null);
                else if (await AskNoteAsync(XamlRoot) is { } note) answer(c.verb, note);
            };
            menu.Items.Add(item.Id("fd.approval.verb." + c.verb));
        }
        menu.ShowAt(at);
    }

    /// <summary>What to tell the agent; null: it was cancelled.</summary>
    private static async Task<string?> AskNoteAsync(XamlRoot root)
    {
        var words = Rust.ApprovalWords();
        var box = Fields.Text("", words.notePlaceholder, double.NaN, label: words.notePlaceholder).Id("fd.approval.note");
        var dialog = new ContentDialog
        {
            XamlRoot = root, Title = words.noteTitle, Content = Kit.Column(10, Kit.Text(words.notePrompt, 14, "FgMuted", wrap: true), box), PrimaryButtonText = words.noteSend, CloseButtonText = words.cancel,
            DefaultButton = ContentDialogButton.Primary, RequestedTheme = ((FrameworkElement)root.Content).ActualTheme,
        };
        dialog.Opened += (_, _) => box.Focus(FocusState.Programmatic);
        try { return await dialog.ShowAsync() == ContentDialogResult.Primary ? box.Text : null; }
        catch (System.Runtime.InteropServices.COMException) { return null; }
    }
}

/// <summary>An answered approval: "Allowed · git push", with the whole request a click away (ApprovalTraceLine).</summary>
internal sealed partial class ApprovalTrace : UserControl
{
    private bool open;

    public ApprovalTrace(ApprovalOutcome outcome, string action, string? detail)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var chevron = Kit.Icon(AppIcon.Expand, 9, "FgMuted");
        var line = Kit.Line(4, ("14", Rows.Symbol(outcome.symbol, 11, "FgMuted").Decorative()), ("Auto", Kit.Text(outcome.word, 12, "FgMuted")),
            ("*", Kit.Row(4, action.Length == 0 ? null : Kit.Text("· " + action, 12, "FgMuted").With(t => t.MaxWidth = 520), detail is null ? null : chevron)));
        var name = action.Length == 0 ? outcome.word : $"{outcome.word} · {action}";
        if (detail is null)
        {
            Content = new Grouped(line.Pad(0, 4, 0, 4)).Named(name, "fd.approval.decision");
            AutomationProperties.SetItemStatus((Grouped)Content, outcome.decision);
            return;
        }
        var body = new Border().Shown(false);
        var head = Rows.Head(line, name).Id("fd.approval.decision").State(outcome.decision);
        head.Does(() =>
        {
            open = !open;
            body.Child ??= new CommandBox(detail);
            body.Shown(open);
            if (open) Motion.FadeIn(body);
            Motion.Turn(chevron, open ? 180 : 0);
            AutomationProperties.SetHelpText(head, open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        });
        AutomationProperties.SetHelpText(head, Texts.Setting_Collapsed);
        Content = Kit.Column(4, head, body);
    }
}

/// <summary>The capture of the screen a bot wants to act on, with a ring on its target (BotApprovalPreview).</summary>
internal sealed partial class ActionPreview : UserControl
{
    public ActionPreview(AppServices services, string path, IReadOnlyList<double>? target, double most = 200)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Left;
        Content = new Border
        {
            Width = most * 0.6 * 1.6, Height = most * 0.6, CornerRadius = new CornerRadius(12), Background = Tokens.Brush("Fg06"),
            Child = new ProgressRing { Width = 16, Height = 16, MinWidth = 0, MinHeight = 0 },
        }.Named(Texts.Approval_PreviewLoading);
        _ = LoadAsync(services, path, target, most);
    }

    private async Task LoadAsync(AppServices services, string path, IReadOnlyList<double>? target, double most)
    {
        // Only a capture of a bot: the credential of the daemon goes with the request.
        var (status, body) = (404, Array.Empty<byte>());
        for (var i = 0; Rust.IsBotCard(path) && i < 3; i++)
        {
            if (i > 0) await Task.Delay(1000 * i);
            (status, body, _) = await services.Conversation.Source.BytesAsync(path);
            if (status is (>= 200 and < 300) or (>= 400 and < 500)) break;
        }
        // The card was closed meanwhile, or the path is not one of a capture.
        if (status is >= 400 and < 500) { Content = null; return; }
        if (status is < 200 or >= 300 || await Pictures.OfAsync(body) is not { } picture)
        {
            Content = Kit.Row(5, Kit.Icon(AppIcon.EyeOff, 12), Kit.Text(Texts.Approval_PreviewUnavailable, 11, "FgMuted"));
            return;
        }
        var height = Math.Min(most, picture.Size.Height);
        var width = height * picture.Size.Width / Math.Max(1, picture.Size.Height);
        var layer = new Grid { Width = width, Height = height, Children = { new Image { Source = picture.Source, Stretch = Stretch.Uniform } } };
        if (target is { Count: 4 })
        {
            layer.Children.Add(new Rectangle
            {
                Stroke = Tokens.Brush("Amber"), StrokeThickness = 2, RadiusX = 3, RadiusY = 3, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top,
                Width = Math.Max(4, target[2] * width), Height = Math.Max(4, target[3] * height), Margin = new Thickness(target[0] * width, target[1] * height, 0, 0),
            });
        }
        Content = new Viewbox { MaxHeight = most, StretchDirection = StretchDirection.DownOnly, HorizontalAlignment = HorizontalAlignment.Left, Child = Kit.Box(layer, null, "Hairline", 12) }.Named(Texts.Approval_Preview);
    }
}

/// <summary>A group a screen reader names, around any view.</summary>
internal sealed partial class Grouped : GroupView
{
    public Grouped(UIElement child)
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        Content = child;
    }
}
