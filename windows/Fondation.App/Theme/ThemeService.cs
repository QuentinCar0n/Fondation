using Fondation.App.Settings;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Fondation.App.Theme;

/// <summary>Applies the mode (system, light, dark) and the accent of the settings to every window, live.</summary>
public sealed class ThemeService
{
    private readonly SettingsStore settings;
    private readonly List<Window> windows = [];
    private AppSettings applied;

    public ThemeService(SettingsStore settings)
    {
        this.settings = settings;
        applied = settings.Current;
        ApplyAccent();
        settings.Changed += next =>
        {
            var before = applied;
            applied = next;
            if (next.Accent != before.Accent) ApplyAccent();
            if (next.Theme != before.Theme) foreach (var w in windows) ApplyMode(w);
        };
    }

    /// <summary>Call once the content of the window is set.</summary>
    public void Attach(Window window)
    {
        windows.Add(window);
        window.Closed += (_, _) => windows.Remove(window);
        ApplyMode(window);
        var root = (FrameworkElement)window.Content;
        root.ActualThemeChanged += (_, _) => ColorCaptionButtons(window);
        ColorCaptionButtons(window);
    }

    private void ApplyMode(Window window) => ((FrameworkElement)window.Content).RequestedTheme = settings.Current.Theme switch
    {
        ThemeMode.Light => ElementTheme.Light,
        ThemeMode.Dark => ElementTheme.Dark,
        _ => ElementTheme.Default,
    };

    /// <summary>The brushes of Tokens.xaml are shared by all that uses them: a new color shows at once.</summary>
    private void ApplyAccent()
    {
        var tokens = Application.Current.Resources.MergedDictionaries.First(d => d.ThemeDictionaries.ContainsKey("HighContrast")
            && ((ResourceDictionary)d.ThemeDictionaries["Default"]).ContainsKey("AccentSoftBrush"));
        var palette = AccentPalette.Resolve(settings.Current.Accent);
        // WinUI reads these once per control: those already shown keep their accent until they are made again.
        foreach (var n in new[] { "", "Dark1", "Dark2", "Dark3" }) Application.Current.Resources["SystemAccentColor" + n] = ToColor(palette.Light);
        foreach (var n in new[] { "Light1", "Light2", "Light3" }) Application.Current.Resources["SystemAccentColor" + n] = ToColor(palette.Dark);
        foreach (var (key, dark) in new[] { ("Default", true), ("Light", false) })
        {
            var theme = (ResourceDictionary)tokens.ThemeDictionaries[key];
            var t = AccentTokens.Of(palette, dark);
            void Set(string name, uint color, byte alpha = 0xFF) => ((SolidColorBrush)theme[name + "Brush"]).Color = ToColor(color, alpha);
            Set("Accent", t.Accent);
            Set("OnAccent", t.OnAccent);
            Set("AccentSoft", t.AccentSoft);
            Set("SelectedRow", t.SelectedRow);
            Set("Bubble", t.Bubble);
            // 45 and 55 percent.
            Set("AccentBorder", t.Accent, 0x73);
            Set("FocusRing", t.Accent, 0x8C);
        }
    }

    public static Color ToColor(uint rgb, byte alpha = 0xFF) =>
        Color.FromArgb(alpha, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb);

    /// <summary>Windows draws these buttons: they follow the mode of the app, not the one of Windows.</summary>
    private static void ColorCaptionButtons(Window window)
    {
        var dark = ((FrameworkElement)window.Content).ActualTheme == ElementTheme.Dark;
        var fg = dark ? Color.FromArgb(0xFF, 0xF5, 0xF5, 0xF5) : Color.FromArgb(0xFF, 0x0A, 0x0A, 0x0A);
        var bar = window.AppWindow.TitleBar;
        bar.ButtonBackgroundColor = bar.ButtonInactiveBackgroundColor = Colors.Transparent;
        bar.ButtonForegroundColor = bar.ButtonHoverForegroundColor = bar.ButtonPressedForegroundColor = fg;
        bar.ButtonInactiveForegroundColor = Color.FromArgb(0x80, fg.R, fg.G, fg.B);
        bar.ButtonHoverBackgroundColor = Color.FromArgb(0x14, fg.R, fg.G, fg.B);
        bar.ButtonPressedBackgroundColor = Color.FromArgb(0x0C, fg.R, fg.G, fg.B);
    }
}
