using System.Runtime.InteropServices;
using Fondation.App.Composer;
using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.System;

namespace Fondation.App.Approvals;

/// <summary>
/// The open question, attached above the composer (ComposerPendingQuestionPanel): a head that folds it, the question,
/// its options with their digits, or the whole form.
/// </summary>
internal sealed partial class QuestionDrawer : GroupView
{
    private readonly AppServices services;
    private readonly QuestionWatch watch;
    private readonly Border sheet;
    private readonly Grid host = new();
    private PendingQuestion? question;
    private readonly ContentPresenter head = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private UserControl? body;
    private PendingQuestion? bodyOf;
    private (bool Folded, bool Responding)? folded;
    private UIElement? keys;
    private KeyEventHandler? handler;

    /// <param name="side">The question of a side chat, that has no keys of the window.</param>
    public QuestionDrawer(AppServices services, QuestionWatch? side = null)
    {
        this.services = services;
        watch = side ?? services.Approvals!.Questions;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        sheet = ComposerDrawer.Sheet(host, new Thickness(0, 0, 0, ComposerDrawer.Overlap));
        // Its bottom goes under the composer.
        sheet.Margin = new Thickness(ComposerDrawer.Inset, 0, ComposerDrawer.Inset, -ComposerDrawer.Overlap);
        Content = sheet;
        this.Named(Texts.Question_Title, "fd.question.card");
        this.While(() => { watch.Changed += Take; Take(); if (side is null) Listen(true); }, () => { watch.Changed -= Take; Leave(); if (side is null) Listen(false); });
    }

    private void Leave()
    {
        if (question is not null) question.Changed -= Draw;
        question = null;
    }

    private void Take()
    {
        if (watch.Current != question)
        {
            Leave();
            question = watch.Current;
            if (question is not null) question.Changed += Draw;
        }
        this.Shown(question is not null);
        AutomationProperties.SetItemStatus(this, question?.RequestId ?? "");
        Draw();
    }

    /// <summary>The head is made again; the options and the form stay, with the keyboard in them.</summary>
    private void Draw()
    {
        if (question is not { } q) { host.Children.Clear(); return; }
        if (body is null || bodyOf != q)
        {
            (body, bodyOf) = (q.IsForm ? new QuestionFormView(q) : new SingleQuestionView(q), q);
            var scroll = new ScrollViewer { MaxHeight = 440, Content = body, HorizontalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
            host.Children.Clear();
            host.Children.Add(Kit.Column(0, head, scroll));
            folded = null;
        }
        if (body is QuestionFormView form) form.Draw(); else ((SingleQuestionView)body).Draw();
        ((StackPanel)host.Children[0]).Children[1].Shown(!q.Folded);
        if (folded != (q.Folded, q.Responding)) head.Content = Head(q);
        folded = (q.Folded, q.Responding);
    }

    internal static TextBlock Words(string text, double size, Brush ink, bool wrap = false) => new()
    {
        Text = text, FontSize = size, Foreground = ink, VerticalAlignment = VerticalAlignment.Center, TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap,
        TextTrimming = wrap ? TextTrimming.None : TextTrimming.CharacterEllipsis,
    };

    private static Grid Head(PendingQuestion q)
    {
        var name = q.Folded ? Texts.Question_Show : Texts.Question_Hide;
        var line = Kit.Line(8, ("Auto", Words(Texts.Question_Title, 14, Ink.Secondary)), ("Auto", q.Folded ? new Border { Width = 1, Height = 12, Background = Ink.Outline } : null),
            ("*", q.Folded ? Words(q.Prompt.ReplaceLineEndings(" "), 14, Ink.Secondary) : new Border()), ("24", Kit.Icon(q.Folded ? AppIcon.Collapse : AppIcon.Expand, 12).With(i => i.HorizontalAlignment = HorizontalAlignment.Center)));
        var fold = new SoftButton
        {
            HoverFill = Tokens.Clear, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, Padding = new Thickness(16, 0, 0, 0), MinHeight = 36, Content = line,
        }.Does(q.Fold).Tip(name).Named(name, "fd.question.fold").State(q.Folded ? Texts.Setting_Collapsed : Texts.Setting_Expanded);
        var close = SoftButton.OfIcon(AppIcon.Close, Texts.Question_Dismiss, () => _ = q.DismissAsync(), 24, 11).Id("fd.question.dismiss").Pad(0, 0, 16, 0);
        close.IsEnabled = !q.Responding;
        return Kit.Line(0, ("*", fold), ("Auto", close));
    }

    /// <summary>A circle or a box, full when it is chosen.</summary>
    internal static Grid Mark(bool several, bool on, double size, Brush ink, Brush over)
    {
        var mark = new Grid { Width = size, Height = size, VerticalAlignment = VerticalAlignment.Center };
        var line = new Rectangle { RadiusX = several ? 4 : size / 2, RadiusY = several ? 4 : size / 2, Stroke = ink, StrokeThickness = 1, Opacity = on ? 1 : 0.55, Fill = on ? ink : null };
        mark.Children.Add(line);
        if (on && several) mark.Children.Add(Kit.Icon(AppIcon.Check, size - 5).With(i => { i.Foreground = over; i.HorizontalAlignment = HorizontalAlignment.Center; }));
        else if (on) mark.Children.Add(new Ellipse { Width = 6, Height = 6, Fill = over });
        return mark.Decorative();
    }

    // The keys

    /// <summary>The digits choose an option from anywhere in the window but a field with text; Tab and the arrows go through a form.</summary>
    private void Listen(bool on)
    {
        if (on)
        {
            keys = XamlRoot?.Content;
            handler = Pressed;
            keys?.AddHandler(PreviewKeyDownEvent, handler, true);
        }
        else if (handler is not null) keys?.RemoveHandler(PreviewKeyDownEvent, handler);
    }

    private void Pressed(object sender, KeyRoutedEventArgs e)
    {
        if (e.Handled || question is not { Folded: false, Responding: false } q || services.Shell.Overlays.Top is not null || services.Shell.Page is not null) return;
        // A dialog or an open menu has its own keys.
        if (VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot).Any(p => p.Child is ContentDialog or MenuFlyoutPresenter or FlyoutPresenter)) return;
        if (Held(VirtualKey.Control) || Held(VirtualKey.Menu)) return;
        var focused = FocusManager.GetFocusedElement(XamlRoot) as DependencyObject;
        if (q.IsForm && q.Questions.Count > 1 && e.Key is (VirtualKey.Tab or VirtualKey.Left or VirtualKey.Right))
        {
            // Inside the form the keyboard goes from one control to the next, as everywhere in Windows.
            if (q.OtherFocused || Within(focused) || focused is TextBox { Text.Length: > 0 }) return;
            q.Step(e.Key == VirtualKey.Left || (e.Key == VirtualKey.Tab && Held(VirtualKey.Shift)) ? -1 : 1);
            e.Handled = true;
            return;
        }
        if (!Typing(focused) && Character(e.Key, e.KeyStatus.ScanCode) is { } c && c is >= '1' and <= '9' && q.Digit(c - '0', e.KeyStatus.WasKeyDown)) e.Handled = true;
    }

    private bool Within(DependencyObject? element)
    {
        for (; element is not null; element = VisualTreeHelper.GetParent(element)) if (ReferenceEquals(element, this)) return true;
        return false;
    }

    /// <summary>A digit is a text, not an answer, in any field but the empty composer.</summary>
    private static bool Typing(DependencyObject? focused) => focused switch
    {
        TextBox t => t.Text.Length > 0 || AutomationProperties.GetAutomationId(t) != "fd.composer.field",
        PasswordBox or RichEditBox or AutoSuggestBox => true,
        // A terminal, a page of the web.
        FrameworkElement f when AutomationProperties.GetAutomationId(f).StartsWith("fd.terminal", StringComparison.Ordinal) => true,
        WebView2 => true,
        _ => false,
    };

    /// <summary>What the key types on this layout: on an AZERTY keyboard, Shift and the key 2 give "2".</summary>
    private static char? Character(VirtualKey key, uint scan)
    {
        var state = new byte[256];
        if (!GetKeyboardState(state)) return null;
        var text = new char[4];
        // 4: the state of the dead keys is left as it is.
        return ToUnicodeEx((uint)key, scan, state, text, text.Length, 4, GetKeyboardLayout(0)) == 1 ? text[0] : null;
    }

    [DllImport("user32.dll")]
    private static extern bool GetKeyboardState([Out] byte[] state);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int ToUnicodeEx(uint key, uint scan, byte[] state, [Out] char[] text, int size, uint flags, nint layout);

    [DllImport("user32.dll")]
    private static extern nint GetKeyboardLayout(uint thread);

    private static bool Held(VirtualKey key) => ChatViews.RowSurface.Down(key);
}

/// <summary>One question with its options.</summary>
internal sealed partial class SingleQuestionView : UserControl
{
    private readonly PendingQuestion question;
    private readonly List<(string Option, SoftButton Row, ContentPresenter Mark, TextBlock Label)> rows = [];
    private readonly TextBlock error = Kit.Text("", 12, "Removed", wrap: true).Pad(0, 6, 0, 0).Id("fd.question.error");

    public SingleQuestionView(PendingQuestion question)
    {
        this.question = question;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var column = Kit.Column(0, QuestionDrawer.Words(question.Prompt, 14, Ink.Text, wrap: true).With(t => { t.Opacity = 0.85; t.IsTextSelectionEnabled = true; }).Pad(0, 2, 0, 0).Id("fd.question.prompt"),
            question.Several && question.Options.Count > 0 ? QuestionDrawer.Words(Texts.Question_All, 12, Ink.Secondary).Pad(0, 4, 0, 0) : null);
        column.Padding = new Thickness(24, 0, 16, 4);
        if (question.Options.Count > 0) column.Children.Add(Kit.Column(0, [.. question.Options.Select(Option)]).Pad(-8, 6, 0, 0));
        column.Children.Add(error);
        Content = column;
    }

    public void Draw()
    {
        foreach (var (option, row, mark, label) in rows)
        {
            var on = question.IsOn(option);
            mark.Content = QuestionDrawer.Mark(question.Several, on, 16, Ink.Text, Tokens.Brush("Canvas"));
            label.Opacity = on ? 1 : 0.7;
            row.HoverFill = on ? Tokens.Clear : Ink.Line;
            row.IsEnabled = !question.Responding;
            row.State(question.Several ? on ? Texts.Question_Checked : Texts.Question_Unchecked : on ? Texts.Question_Selected : "");
        }
        error.Text = question.Error;
        error.Shown(question.Error.Length > 0);
    }

    private SoftButton Option(string option, int at)
    {
        var badge = at >= 9 ? null : new Border
        {
            MinWidth = 18, MinHeight = 18, CornerRadius = new CornerRadius(4), Background = Ink.Line, BorderBrush = Ink.Outline, BorderThickness = new Thickness(1), Margin = new Thickness(5, 0, 5, 0),
            Child = QuestionDrawer.Words((at + 1).ToString(), 11, Ink.Secondary).With(t => t.HorizontalAlignment = HorizontalAlignment.Center),
        };
        var label = QuestionDrawer.Words(option, 14, Ink.Text, wrap: true).With(t => t.FontWeight = FontWeights.Medium);
        var mark = new ContentPresenter { VerticalAlignment = VerticalAlignment.Center };
        var row = new SoftButton
        {
            HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 6, 0, 6),
            Content = Kit.Line(10, ("16", mark), ("*", label), ("Auto", badge)),
        }.Does(() => _ = question.ChooseAsync(option)).Named(option, "fd.question.option");
        if (at < 9) AutomationProperties.SetHelpText(row, Texts.Question_Press.Fill(("n", at + 1)));
        rows.Add((option, row, mark, label));
        return row;
    }
}
