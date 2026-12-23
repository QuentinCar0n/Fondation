using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Markdown;

/// <summary>"Use template": a document the agent offers to start from (MarkdownTemplates.swift).</summary>
internal static class TemplateCard
{
    public static FrameworkElement Make(MarkdownTemplate t, MarkdownContext c)
    {
        var use = SoftButton.Action(Texts.Markdown_UseTemplate, () => c.Services.Conversation.Composer?.Append(t.prompt), height: 24).Named(Texts.Markdown_UseTemplateOf.Fill(("name", t.displayName)));
        use.IsEnabled = c.Services.Conversation.Composer is not null;
        void Follow() => use.IsEnabled = c.Services.Conversation.Composer is not null;
        use.While(() => { c.Services.Conversation.Changed += Follow; Follow(); }, () => c.Services.Conversation.Changed -= Follow);
        var (symbol, variant) = SfSymbols.Of(t.symbol);
        var mark = new FluentIcons.WinUI.SymbolIcon { Symbol = symbol, IconVariant = variant, FontSize = 16, Foreground = Tokens.Brush("TextMuted") };
        return Kit.Box(Kit.Line(12,
            ("Auto", Kit.Box(mark, border: "SurfaceBorder", radius: 8).With(b => { (b.Width, b.Height) = (36, 36); b.Background = Tokens.Brush("Fg", 0.03); })),
            ("*", Kit.Column(1, Kit.Text(t.displayName, 13, "Text", FontWeights.Medium), Kit.Text(t.kindLabel, 11.5, "TextMuted")).With(p => p.VerticalAlignment = VerticalAlignment.Center)),
            ("Auto", use)), border: "SurfaceBorder", radius: 12, padding: new Thickness(12, 10, 12, 10))
            .With(b => b.Background = Tokens.Brush("WarmCard", 0.6)).Named(Texts.Markdown_TemplateOf.Fill(("name", t.displayName)));
    }
}
