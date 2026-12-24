using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Surfaces;

internal static class Boxes
{
    /// <summary>A field that stands in something that is already drawn: no fill, no line, also with the keyboard in it.</summary>
    public static TextBox Bare(this TextBox box)
    {
        foreach (var key in new[] { "TextControlBackgroundPointerOver", "TextControlBackgroundFocused", "TextControlBorderBrushFocused", "TextControlBorderBrushPointerOver" }) box.Resources[key] = Tokens.Clear;
        return box;
    }

    /// <summary>The fill of what is chosen is not there in a contrast theme: a line says it.</summary>
    public static SoftButton Chosen(this SoftButton button, bool on)
    {
        if (!new Windows.UI.ViewManagement.AccessibilitySettings().HighContrast) return button;
        button.BorderBrush = on ? Tokens.Brush("Accent") : Tokens.Clear;
        button.BorderThickness = new Thickness(1);
        return button;
    }
}
