using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Fondation.App.Theme;

/// <summary>
/// The tokens for code: <c>Tokens.Brush("Fg")</c> is the brush of <c>{ThemeResource FgBrush}</c>. A brush
/// lives as long as the app and changes its color with the theme, the accent, the mode and Windows' contrast
/// themes: a view sets it once and never paints again.
/// </summary>
public static class Tokens
{
    private static readonly string[] Keys = ["Default", "Light", "HighContrast"];
    private static readonly Dictionary<string, SolidColorBrush> Live = [];
    private static readonly List<(string Token, SolidColorBrush Brush)> All = [];

    public static readonly SolidColorBrush Clear = new(Colors.Transparent);

    /// <summary>The app shows its dark colors.</summary>
    public static bool Dark { get; private set; } = true;

    /// <summary>After the colors changed, for what is not a brush: a drawing, an image.</summary>
    public static event Action? Changed;

    public static SolidColorBrush Brush(string token) => Live.TryGetValue(token, out var b) ? b : throw new KeyNotFoundException($"no token {token}: see TokenTable.cs");

    /// <summary>A token at an opacity, 0 to 1: one brush for each pair, that follows the token.</summary>
    public static SolidColorBrush Brush(string token, double opacity)
    {
        if (Tints.TryGetValue((token, opacity), out var brush)) return brush;
        return Tints[(token, opacity)] = new SolidColorBrush(Color(token)) { Opacity = opacity };
    }

    private static readonly Dictionary<(string Token, double Opacity), SolidColorBrush> Tints = [];

    public static Color Color(string token) => Brush(token).Color;

    public static Color Rgb(uint argb) => Windows.UI.Color.FromArgb((byte)(argb >> 24), (byte)(argb >> 16), (byte)(argb >> 8), (byte)argb);

    /// <summary>A fixed color, 0xRRGGBB: a preview, a logo. Everything else has a token.</summary>
    public static SolidColorBrush Fixed(uint rgb, double opacity = 1) => new(Rgb(rgb | 0xFF000000)) { Opacity = opacity };

    /// <summary>Takes the brushes of Tokens.xaml and gives them to the controls of WinUI too. Once, before the first window.</summary>
    internal static void Take(ResourceDictionary resources)
    {
        var file = resources.MergedDictionaries.First(d => d.ThemeDictionaries.TryGetValue("Default", out var t) && ((ResourceDictionary)t).ContainsKey("CanvasBrush"));
        foreach (var key in Keys)
        {
            var theme = (ResourceDictionary)file.ThemeDictionaries[key];
            foreach (var token in TokenTable.Default(true).Keys)
            {
                var brush = (SolidColorBrush)theme[token + "Brush"];
                All.Add((token, brush));
                if (key == "Default") Live[token] = brush;
            }
            if (key == "HighContrast") continue;
            foreach (var (names, token) in WinUi) foreach (var name in names.Split(' ')) theme[name] = token.Length == 0 ? Clear : theme[token + "Brush"];
        }
    }

    internal static void Paint(IReadOnlyDictionary<string, uint> colors, bool dark, Func<string, Color?> contrast)
    {
        Dark = dark;
        // All three: an element may have read its brush before the window had its mode.
        foreach (var (token, brush) in All) brush.Color = contrast(token) ?? Rgb(colors[token]);
        foreach (var ((token, _), brush) in Tints) brush.Color = Live[token].Color;
        Changed?.Invoke();
    }

    /// <summary>The brushes of the WinUI controls and the token each takes; "" is clear.</summary>
    private static readonly (string Names, string Token)[] WinUi =
    [
        ("ToggleSwitchFillOn ToggleSwitchFillOnPointerOver ToggleSwitchFillOnPressed", "SettingsSwitchOn"),
        ("ToggleSwitchKnobFillOn ToggleSwitchKnobFillOnPointerOver ToggleSwitchKnobFillOnPressed", "SettingsSwitchThumb"),
        ("ToggleSwitchFillOff ToggleSwitchFillOffPointerOver ToggleSwitchFillOffPressed", "SettingsSwitchOff"),
        ("ToggleSwitchStrokeOff ToggleSwitchStrokeOffPointerOver ToggleSwitchStrokeOffPressed", ""),
        ("ListViewItemBackgroundSelected ListViewItemBackgroundSelectedPointerOver ListViewItemBackgroundSelectedPressed", "SettingsNavPill"),
        ("ListViewItemBackgroundPointerOver ListViewItemBackgroundPressed", "SettingsNavHover"),
        ("ButtonBackground", "SettingsFillStrong"), ("ButtonBackgroundPointerOver ButtonBackgroundPressed", "SettingsFillStrongHover"),
        ("ButtonForeground ButtonForegroundPointerOver ButtonForegroundPressed", "SettingsStrong"),
        ("ButtonBorderBrush ButtonBorderBrushPointerOver ButtonBorderBrushPressed ButtonBorderBrushDisabled", ""),
        ("AccentButtonBackground AccentButtonBackgroundPointerOver AccentButtonBackgroundPressed", "Accent"),
        ("AccentButtonForeground AccentButtonForegroundPointerOver AccentButtonForegroundPressed", "OnAccent"),
        ("AccentButtonBorderBrush AccentButtonBorderBrushPointerOver AccentButtonBorderBrushPressed", ""),
        ("ComboBoxBackground", "SettingsFill"), ("ComboBoxBackgroundPointerOver ComboBoxBackgroundPressed", "SettingsFillHover"),
        ("ComboBoxBorderBrush ComboBoxBorderBrushPointerOver ComboBoxBorderBrushPressed", ""),
        ("ComboBoxForeground ComboBoxForegroundPointerOver ComboBoxForegroundPressed ComboBoxItemForeground", "SettingsStrong"),
        ("ComboBoxDropDownBackground MenuFlyoutPresenterBackground FlyoutPresenterBackground", "Popover"),
        ("ComboBoxDropDownBorderBrush MenuFlyoutPresenterBorderBrush FlyoutBorderThemeBrush", "Hairline"),
        ("MenuFlyoutItemForeground MenuFlyoutItemForegroundPointerOver MenuFlyoutItemForegroundPressed MenuFlyoutSubItemForeground", "Fg"),
        ("MenuFlyoutItemBackgroundPointerOver MenuFlyoutItemBackgroundPressed MenuFlyoutSubItemBackgroundPointerOver MenuFlyoutSubItemBackgroundSubMenuOpened", "Fg08"),
        ("MenuFlyoutItemKeyboardAcceleratorTextForeground MenuFlyoutItemKeyboardAcceleratorTextForegroundPointerOver", "FgMuted"),
        ("MenuFlyoutSeparatorBackground", "Hairline"),
        ("TextControlBackground", "SettingsFill"), ("TextControlBackgroundPointerOver", "SettingsFillHover"), ("TextControlBackgroundFocused", "SettingsFill"),
        ("TextControlForeground TextControlForegroundPointerOver TextControlForegroundFocused", "SettingsStrong"),
        ("TextControlPlaceholderForeground TextControlPlaceholderForegroundPointerOver TextControlPlaceholderForegroundFocused", "SettingsPlaceholder"),
        ("TextControlBorderBrush TextControlBorderBrushPointerOver", ""), ("TextControlBorderBrushFocused", "FocusRing"),
        ("ContentDialogBackground ContentDialogTopOverlay", "Popover"), ("ContentDialogForeground", "Fg"), ("ContentDialogBorderBrush", "Hairline"),
        ("ContentDialogSmokeFill", "PaletteScrim"),
        ("ProgressRingForegroundThemeBrush", "FgMuted"),
        ("SliderTrackValueFill SliderTrackValueFillPointerOver SliderTrackValueFillPressed", "SettingsSwitchOn"),
        ("SliderTrackFill SliderTrackFillPointerOver SliderTrackFillPressed", "SettingsTrack"),
        ("SliderThumbBackground SliderThumbBackgroundPointerOver SliderThumbBackgroundPressed", "SettingsSwitchOn"),
        ("SliderOuterThumbBackground", "SettingsThumb"),
    ];
}
