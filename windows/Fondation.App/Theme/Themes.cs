using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.UI.ViewManagement;

namespace Fondation.App.Theme;

/// <summary>
/// Tokens from code, for the theme an element shows. XAML uses {ThemeResource}; code that paints must
/// paint again on ActualThemeChanged.
/// </summary>
public static class Themes
{
    private static readonly AccessibilitySettings Accessibility = new();

    public static Func<string, Brush> Of(FrameworkElement element)
    {
        var key = Accessibility.HighContrast ? "HighContrast" : element.ActualTheme == ElementTheme.Light ? "Light" : "Default";
        return name =>
        {
            foreach (var d in Application.Current.Resources.MergedDictionaries)
            {
                if (d.ThemeDictionaries.TryGetValue(key, out var t) && ((ResourceDictionary)t).TryGetValue(name, out var brush)) return (Brush)brush;
            }
            throw new KeyNotFoundException(name);
        };
    }
}
