using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Markdown;

/// <summary>
/// A block of code: its language, Run in terminal for a shell, Wrap lines, Copy code (MarkdownCodeBlock). No
/// colors, as on the Mac. One in Markdown can also be shown as a text.
/// </summary>
internal sealed partial class CodeView : UserControl, IMarkdownBlock
{
    private readonly MarkdownContext context;
    private readonly double size;
    private readonly MarkdownCodeKind kind;
    private readonly SelectableText code;
    private readonly TextBlock language = Kit.Text("", 10.5, "TextDim", mono: true);
    private readonly Border body = new();
    private readonly SoftButton wrap;
    private string text = "";
    private bool wraps;

    public CodeView(MarkdownContext context, double size, MarkdownCodeKind kind)
    {
        (this.context, this.size, this.kind) = (context, size, kind);
        IsTabStop = false;
        var s = context.Services;
        wraps = s.Prefs.Bool("pref.appearance.wordWrap");
        code = new SelectableText(new TextLook(CodeSize(s, size)) { Mono = true, Leading = 0.21 }) { ItemId = context.ItemId };
        if (Families.Of(s.Prefs.Text("pref.appearance.monoFontFamily")) is { } family) code.View.FontFamily = family;
        wrap = SoftButton.OfIcon(AppIcon.WrapText, Texts.Markdown_Wrap, () => { wraps = !wraps; Lay(); }, 24, 14, "TextMuted");
        var run = kind == MarkdownCodeKind.Shell && s.Conversation.Terminal is not null
            ? SoftButton.OfIcon(AppIcon.Terminal, Texts.Markdown_RunInTerminal, () => s.Conversation.Terminal?.Invoke(text), 24, 14, "TextMuted") : null;
        var head = Kit.Line(4, ("*", language), ("Auto", run), ("Auto", wrap), ("Auto", CopyButton.Of(() => text, Texts.Markdown_CopyCode, s, 24, 14))).Pad(12, 5, 6, 0);
        var card = Kit.Box(Kit.Column(0, head, body), "CodeCard", "Fg", 8).With(b => b.BorderBrush = Tokens.Brush("Fg", 0.10));
        Content = kind == MarkdownCodeKind.Markdown ? Both(card) : card;
        Lay();
    }

    internal static double CodeSize(AppServices s, double size) => s.Prefs.NumberOrNull("pref.appearance.codeFontSize") is > 0 and var own ? own : size - 1.5;

    public bool Take(MarkdownBlock block)
    {
        if (block is not MarkdownBlock.Code c || c.kind != kind || kind == MarkdownCodeKind.Mermaid) return false;
        text = c.code;
        language.Text = c.language.Length > 0 ? c.language : "text";
        code.Set(text);
        if (shown is not null) shown.Set(text);
        return true;
    }

    private void Lay()
    {
        code.View.TextWrapping = wraps ? TextWrapping.Wrap : TextWrapping.NoWrap;
        wrap.Tip(wraps ? Texts.Markdown_NoWrap : Texts.Markdown_Wrap).Named(wraps ? Texts.Markdown_NoWrap : Texts.Markdown_Wrap);
        ((RoleIcon)wrap.Content).Role = wraps ? AppIcon.TextLines : AppIcon.WrapText;
        // The text goes from one parent to the other.
        if (body.Child is ScrollViewer old) old.Content = null;
        body.Child = null;
        code.View.Margin = new Thickness(12, 4, 12, 12);
        body.Child = wraps ? code.View : Blocks.Sideways(code.View, ScrollBarVisibility.Auto);
    }

    private MarkdownView? shown;

    /// <summary>The source, or the text it makes, in the same place.</summary>
    private Grid Both(Border card)
    {
        var read = new Border { BorderBrush = Tokens.Brush("Fg", 0.10), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(8), Padding = new Thickness(12, 26, 12, 12) }.Shown(false);
        SoftButton toggle = null!;
        toggle = SoftButton.OfIcon(AppIcon.Eye, Texts.Markdown_ShowRendered, () =>
        {
            var rendered = read.Visibility == Visibility.Collapsed;
            if (rendered && shown is null)
            {
                read.Child = shown = new MarkdownView(context, size);
                shown.Set(text);
            }
            read.Shown(rendered);
            card.Shown(!rendered);
            ((RoleIcon)toggle.Content).Role = rendered ? AppIcon.Code : AppIcon.Eye;
            toggle.Margin = new Thickness(0, 5, rendered ? 8 : 64, 0);
            var words = rendered ? Texts.Markdown_ShowSource : Texts.Markdown_ShowRendered;
            toggle.Tip(words).Named(words);
        }, 24, 14, "TextMuted");
        toggle.HorizontalAlignment = HorizontalAlignment.Right;
        toggle.VerticalAlignment = VerticalAlignment.Top;
        toggle.Margin = new Thickness(0, 5, 64, 0);
        return new Grid { Children = { card, read, toggle } };
    }
}

/// <summary>A button that copies, and shows a check in green for 1.2 s.</summary>
internal static class CopyButton
{
    public static SoftButton Of(Func<string> text, string label, AppServices services, double size = 22, double iconSize = 14, AppIcon icon = AppIcon.Copy) =>
        Of(() => services.Copy(text(), ""), label, size, iconSize, icon);

    public static SoftButton Of(Func<bool> copy, string label, double size, double iconSize, AppIcon icon = AppIcon.Copy)
    {
        var button = SoftButton.OfIcon(icon, label, null, size, iconSize, "TextMuted");
        var glyph = (RoleIcon)button.Content;
        var turn = 0;
        button.Click += async (_, _) =>
        {
            if (!copy()) return;
            var mine = ++turn;
            Say(AppIcon.Check, "DoneGreen", Texts.Message_Copied);
            await Task.Delay(1200);
            if (mine == turn) Say(icon, "TextMuted", label);
        };
        return button;
        void Say(AppIcon role, string brush, string words)
        {
            (glyph.Role, glyph.Foreground) = (role, Tokens.Brush(brush));
            button.Tip(words).Named(words);
        }
    }
}
