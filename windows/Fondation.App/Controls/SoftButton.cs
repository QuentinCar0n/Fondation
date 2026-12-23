using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Fondation.App.Controls;

/// <summary>
/// The button under all those of the app: a fill, a fill under the pointer, a border, a radius. The
/// makers below are the buttons of the Mac app by name.
/// </summary>
public partial class SoftButton : Button
{
    public static readonly DependencyProperty HoverFillProperty = DependencyProperty.Register(
        nameof(HoverFill), typeof(Brush), typeof(SoftButton), new PropertyMetadata(null));

    public SoftButton()
    {
        Style = (Style)Application.Current.Resources["SoftButtonStyle"];
        HoverFill = Tokens.Brush("Fg06");
    }

    public Brush? HoverFill { get => (Brush?)GetValue(HoverFillProperty); set => SetValue(HoverFillProperty, value); }

    /// <summary>Fill, fill under the pointer and border by token.</summary>
    public SoftButton Colors(string? fill, string hover, string? border = null, string? text = null)
    {
        Background = fill is null ? Tokens.Clear : Tokens.Brush(fill);
        HoverFill = Tokens.Brush(hover);
        BorderBrush = border is null ? Tokens.Clear : Tokens.Brush(border);
        BorderThickness = new Thickness(border is null ? 0 : 1);
        if (text is not null) Foreground = Tokens.Brush(text);
        return this;
    }

    public SoftButton Does(Action click)
    {
        Click += (_, _) => click();
        return this;
    }

    /// <summary>
    /// FIconButton: 28 x 28, muted icon of 16, the text color under the pointer. <paramref name="tip"/> is also
    /// its name.
    /// </summary>
    public static SoftButton OfIcon(AppIcon icon, string tip, Action? click = null, double size = 28, double iconSize = 16, string rest = "FgMuted", bool active = false)
    {
        var glyph = Kit.Icon(icon, iconSize, active ? "Fg" : rest);
        var b = new SoftButton { Width = size, Height = size, Content = glyph };
        b.Colors(active ? "FgActive" : null, "FgHover");
        b.PointerEntered += (_, _) => glyph.Foreground = Tokens.Brush("Fg");
        b.PointerExited += (_, _) => glyph.Foreground = Tokens.Brush(active ? "Fg" : rest);
        if (click is not null) b.Does(click);
        return b.Tip(tip).Named(tip);
    }

    /// <summary>
    /// SButton: 24, 28 or 32 high. Prominent takes the accent, destructive is red. <paramref name="icon"/> before
    /// the title, <paramref name="trailing"/> after it.
    /// </summary>
    public static SoftButton Action(string title, Action? click = null, bool prominent = false, bool destructive = false, double height = 28,
        AppIcon icon = AppIcon.None, AppIcon trailing = AppIcon.None)
    {
        var ink = prominent ? destructive ? "OnRed" : "OnAccent" : destructive ? "ToneDanger" : "SettingsStrong";
        var iconSize = height <= 24 ? 12.0 : 14.0;
        Brush Ink() => ink == "OnRed" ? Tokens.Fixed(0xFFFFFF) : Tokens.Brush(ink);
        var text = Kit.Text(title, height <= 24 ? 12 : 13, weight: FontWeights.Medium);
        text.Foreground = Ink();
        var content = Kit.Row(5, icon == AppIcon.None ? null : Kit.Icon(icon, iconSize).With(i => i.Foreground = Ink()), text,
            trailing == AppIcon.None ? null : Kit.Icon(trailing, iconSize - 2).With(i => { i.Foreground = Ink(); i.Opacity = 0.7; }));
        var b = new SoftButton
        {
            MinHeight = height, Padding = new Thickness(height <= 24 ? 8 : 12, 0, height <= 24 ? 8 : 12, 0), CornerRadius = new CornerRadius(height <= 24 ? 5 : 6), Content = content,
        };
        if (prominent) b.Colors(destructive ? "ToneDanger" : "Accent", "Fg06"); else b.Colors("SettingsFillStrong", "SettingsFillStrongHover");
        if (click is not null) b.Does(click);
        return b.Named(title);
    }

    /// <summary>SGhostButton: only a text, and an icon before it.</summary>
    public static SoftButton Ghost(string title, Action? click = null, AppIcon icon = AppIcon.None, double size = 12, string text = "SettingsMuted")
    {
        var b = new SoftButton
        {
            MinHeight = 24, Padding = new Thickness(6, 0, 6, 0), CornerRadius = new CornerRadius(5),
            Content = Kit.Row(4, icon == AppIcon.None ? null : Kit.Icon(icon, 12, text), Kit.Text(title, size, text, FontWeights.Medium)),
        };
        if (click is not null) b.Does(click);
        return b.Named(title);
    }

    /// <summary>FErrorRetryButton: a fill that shows on every accent, with the text that reads on it.</summary>
    public static SoftButton Retry(Action click)
    {
        var b = new SoftButton
        {
            MinHeight = 24, Padding = new Thickness(10, 0, 10, 0), CornerRadius = new CornerRadius(5), Content = Kit.Text(Texts.Connection_Retry, 12, "OnControlFill", FontWeights.Medium),
        };
        return b.Colors("ControlFill", "Fg06").Does(click).Named(Texts.Connection_RetryNow);
    }

    /// <summary>A row the whole width: FRowButtonStyle.</summary>
    public static SoftButton OfRow(UIElement content, Action? click = null, double height = 28, double radius = 8)
    {
        var b = new SoftButton
        {
            MinHeight = height, CornerRadius = new CornerRadius(radius), Content = content, HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };
        if (click is not null) b.Does(click);
        return b;
    }

    /// <summary>Says to a screen reader whether the button is on.</summary>
    public SoftButton State(string value)
    {
        AutomationProperties.SetItemStatus(this, value);
        return this;
    }
}
