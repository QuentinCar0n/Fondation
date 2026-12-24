using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Windows.UI.Text;

namespace Fondation.App.Controls;

/// <summary>The meaning of a pill, a status or a message (FTone).</summary>
public enum Tone { Neutral, Accent, Success, Warning, Danger, NeedsYou, Proactive }

/// <summary>Small pieces of a view made in code: texts, lines, columns, cards, names for the screen reader.</summary>
public static class Kit
{
    public static string Token(this Tone tone) => tone switch
    {
        Tone.Accent => "Accent", Tone.Success => "ToneSuccess", Tone.Warning => "ToneWarning", Tone.Danger => "ToneDanger",
        Tone.NeedsYou => "NeedsYou", Tone.Proactive => "ToneProactive", _ => "ToneNeutral",
    };

    public static TextBlock Text(string text, double size = 14, string brush = "Text", FontWeight? weight = null, bool wrap = false, bool mono = false) => new()
    {
        Text = text,
        FontSize = size,
        FontWeight = weight ?? FontWeights.Normal,
        Foreground = Tokens.Brush(brush),
        TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap,
        TextTrimming = wrap ? TextTrimming.None : TextTrimming.CharacterEllipsis,
        VerticalAlignment = VerticalAlignment.Center,
        FontFamily = mono ? Families.Mono : FontFamily.XamlAutoFontFamily,
    };

    /// <summary>Digits of one width: a timer that does not dance.</summary>
    public static TextBlock Digits(this TextBlock text)
    {
        Typography.SetNumeralAlignment(text, FontNumeralAlignment.Tabular);
        return text;
    }

    public static RoleIcon Icon(AppIcon role, double size = 16, string brush = "FgMuted") => new() { Role = role, FontSize = size, Foreground = Tokens.Brush(brush) };

    public static StackPanel Row(double spacing, params UIElement?[] children) => Fill(new StackPanel { Orientation = Orientation.Horizontal, Spacing = spacing }, children);

    public static StackPanel Column(double spacing, params UIElement?[] children) => Fill(new StackPanel { Spacing = spacing }, children);

    public static T Fill<T>(this T panel, IEnumerable<UIElement?> children) where T : Panel
    {
        foreach (var c in children) if (c is not null) panel.Children.Add(c);
        return panel;
    }

    /// <summary>A grid of one line; each width is "Auto", "*" or a number: <c>Line(8, ("Auto", icon), ("*", text))</c>.</summary>
    public static Grid Line(double spacing, params (string Width, UIElement? Child)[] cells)
    {
        var grid = new Grid { ColumnSpacing = spacing };
        foreach (var (width, child) in cells)
        {
            if (child is null) continue;
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = Length(width) });
            Grid.SetColumn((FrameworkElement)child, grid.ColumnDefinitions.Count - 1);
            grid.Children.Add(child);
        }
        return grid;
    }

    /// <summary>The same, from top to bottom.</summary>
    public static Grid Stack(double spacing, params (string Height, UIElement? Child)[] cells)
    {
        var grid = new Grid { RowSpacing = spacing };
        foreach (var (height, child) in cells)
        {
            if (child is null) continue;
            grid.RowDefinitions.Add(new RowDefinition { Height = Length(height) });
            Grid.SetRow((FrameworkElement)child, grid.RowDefinitions.Count - 1);
            grid.Children.Add(child);
        }
        return grid;
    }

    private static GridLength Length(string text) => text switch
    {
        "Auto" => GridLength.Auto,
        "*" => new GridLength(1, GridUnitType.Star),
        [.. var weight, '*'] => new GridLength(double.Parse(weight, System.Globalization.CultureInfo.InvariantCulture), GridUnitType.Star),
        _ => new GridLength(double.Parse(text, System.Globalization.CultureInfo.InvariantCulture)),
    };

    public static Border Box(UIElement? child, string? fill = null, string? border = null, double radius = 8, Thickness padding = default, double line = 1) => new()
    {
        Child = child,
        Background = fill is null ? null : Tokens.Brush(fill),
        BorderBrush = border is null ? null : Tokens.Brush(border),
        BorderThickness = new Thickness(border is null ? 0 : line),
        CornerRadius = new CornerRadius(radius),
        Padding = padding,
    };

    /// <summary>A line of one pixel.</summary>
    public static Border Rule(string brush = "Hairline", double inset = 0) => new() { Height = 1, Background = Tokens.Brush(brush), Margin = new Thickness(inset, 0, inset, 0) };

    public static T With<T>(this T element, Action<T> change)
    {
        change(element);
        return element;
    }

    public static T Pad<T>(this T element, double left, double top, double right, double bottom) where T : FrameworkElement
    {
        element.Margin = new Thickness(left, top, right, bottom);
        return element;
    }

    /// <summary>The name a screen reader says, and the id a test finds.</summary>
    public static T Named<T>(this T element, string name, string? id = null) where T : FrameworkElement
    {
        AutomationProperties.SetName(element, name);
        if (id is not null) AutomationProperties.SetAutomationId(element, id);
        return element;
    }

    public static T Id<T>(this T element, string id) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, id);
        return element;
    }

    public static T Tip<T>(this T element, string text) where T : FrameworkElement
    {
        ToolTipService.SetToolTip(element, text.Length == 0 ? null : text);
        return element;
    }

    public static T Heading<T>(this T element, int level) where T : FrameworkElement
    {
        AutomationProperties.SetHeadingLevel(element, (AutomationHeadingLevel)level);
        return element;
    }

    /// <summary>A drawing that says nothing the text beside it does not.</summary>
    public static T Decorative<T>(this T element) where T : FrameworkElement
    {
        AutomationProperties.SetAccessibilityView(element, AccessibilityView.Raw);
        return element;
    }

    public static T Shown<T>(this T element, bool visible) where T : UIElement
    {
        element.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        return element;
    }

    /// <summary>
    /// Runs while the element is on screen: subscribes on Loaded, and undoes it on Unloaded. An element that is moved to
    /// another place at once gets both events in any order: it stays subscribed, once.
    /// </summary>
    public static T While<T>(this T element, Action subscribe, Action unsubscribe) where T : FrameworkElement
    {
        var on = false;
        element.Loaded += (_, _) => { if (on) return; on = true; subscribe(); };
        element.Unloaded += (_, _) => { if (!on || element.IsLoaded) return; on = false; unsubscribe(); };
        return element;
    }
}
