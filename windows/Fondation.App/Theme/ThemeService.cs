using Fondation.App.Settings;
using Microsoft.UI;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.UI;
using Windows.UI.ViewManagement;

namespace Fondation.App.Theme;

/// <summary>
/// Gives every window the mode (the daemon's setting: light, dark, or the one of Windows), the theme and the
/// accent, live, and the fonts that go with them.
/// </summary>
public sealed class ThemeService
{
    // The keys a color comes from, and those of the fonts.
    private static readonly string[] ColorKeys = ["fondation.theme", "pref.appearance.theme", "pref.appearance.customThemes"];
    private static readonly string[] FontKeys =
    [
        "pref.appearance.uiFontSize", "pref.appearance.monoFontFamily", "pref.appearance.codeFontSize", "pref.appearance.separateFonts",
        "pref.appearance.promptFontFamily", "pref.appearance.promptFontSize", "pref.appearance.terminalFontFamily", "pref.appearance.terminalFontSize",
        "pref.appearance.renderMath", "fondation.theme", "fondation.theme.claudeSerif",
    ];

    private readonly Prefs prefs;
    private readonly DaemonSettings daemon;
    private readonly List<Window> windows = [];
    private readonly AccessibilitySettings accessibility = new();
    private readonly UISettings system = new();

    /// <param name="post">Brings a change made on another thread to the UI thread.</param>
    public ThemeService(Prefs prefs, DaemonSettings daemon, Action<Action> post)
    {
        this.prefs = prefs;
        this.daemon = daemon;
        Tokens.Take(Application.Current.Resources);
        ReadFonts();
        Paint();
        daemon.Changed += () => { foreach (var w in windows) ApplyMode(w); Paint(); };
        prefs.Changed += key => post(() =>
        {
            if (ColorKeys.Any(k => key.StartsWith(k, StringComparison.Ordinal))) Paint();
            if (!FontKeys.Contains(key)) return;
            ReadFonts();
            FontsChanged?.Invoke();
        });
        // The contrast theme, or the mode of Windows.
        system.ColorValuesChanged += (_, _) => post(Paint);
    }

    /// <summary>fondation, claude or codex.</summary>
    public string Theme => prefs.Text("fondation.theme") is { Length: > 0 } t ? t : "fondation";

    /// <summary>The fonts and sizes of the messages, the code and the terminal changed.</summary>
    public event Action? FontsChanged;

    /// <summary>1 for the usual size; the text of the messages is this times its own size, rounded.</summary>
    public double TextScale { get; private set; } = 1;
    public FontFamily Mono { get; private set; } = Families.Mono;
    public FontFamily Prompt { get; private set; } = FontFamily.XamlAutoFontFamily;
    public FontFamily Terminal { get; private set; } = Families.Mono;
    public double TerminalSize { get; private set; } = 12;

    /// <summary>Titles: a serif face with the Claude theme, unless it is turned off.</summary>
    public FontFamily Heading { get; private set; } = FontFamily.XamlAutoFontFamily;

    /// <summary>Status lines: monospaced with the Codex theme.</summary>
    public FontFamily Status { get; private set; } = FontFamily.XamlAutoFontFamily;

    public double TextSize(double size) => Rust.ScaledTextSize(Rust.DesktopFonts(prefs.State), size);
    public double CodeSize(double size) => Rust.ScaledCodeSize(Rust.DesktopFonts(prefs.State), size);
    public double PromptSize(double size) => Rust.PromptTextSize(Rust.DesktopFonts(prefs.State), size);

    /// <summary>Call once the content of the window is set.</summary>
    public void Attach(Window window)
    {
        windows.Add(window);
        window.Closed += (_, _) => windows.Remove(window);
        ApplyMode(window);
        ((FrameworkElement)window.Content).ActualThemeChanged += (_, _) => Paint();
        Paint();
    }

    private bool IsDark => daemon.Theme switch
    {
        "dark" => true,
        "light" => false,
        _ => windows.Count > 0 ? ((FrameworkElement)windows[0].Content).ActualTheme == ElementTheme.Dark : Application.Current.RequestedTheme == ApplicationTheme.Dark,
    };

    private void ApplyMode(Window window) => ((FrameworkElement)window.Content).RequestedTheme = daemon.Theme switch
    {
        "light" => ElementTheme.Light,
        "dark" => ElementTheme.Dark,
        _ => ElementTheme.Default,
    };

    private void Paint()
    {
        var dark = IsDark;
        var contrast = accessibility.HighContrast;
        Tokens.Paint(TokenTable.Of(prefs, dark), dark, token => contrast ? Contrast(token) : null);
        // WinUI reads these when it makes a control: those already shown keep the accent they have.
        var accent = Tokens.Color("Accent");
        foreach (var n in new[] { "", "Light1", "Light2", "Light3", "Dark1", "Dark2", "Dark3" }) Application.Current.Resources["SystemAccentColor" + n] = accent;
        foreach (var w in windows) ColorCaptionButtons(w);
    }

    private Color? Contrast(string token) => TokenTable.HighContrast(token) switch
    {
        "Window" => system.UIElementColor(UIElementType.Window),
        "WindowText" => system.UIElementColor(UIElementType.WindowText),
        "Highlight" => system.UIElementColor(UIElementType.Highlight),
        "HighlightText" => system.UIElementColor(UIElementType.HighlightText),
        _ => Colors.Transparent,
    };

    private void ReadFonts()
    {
        var f = Rust.DesktopFonts(prefs.State);
        TextScale = f.textScale;
        Mono = Families.Of(f.monoFamily) ?? Families.Mono;
        Prompt = Families.Of(f.promptFamily) ?? FontFamily.XamlAutoFontFamily;
        Terminal = Families.Of(f.terminalFamily) ?? Mono;
        TerminalSize = f.terminalSize;
        Heading = Theme == "claude" && prefs.Bool("fondation.theme.claudeSerif") ? Families.Serif : FontFamily.XamlAutoFontFamily;
        Status = Theme == "codex" ? Families.Mono : FontFamily.XamlAutoFontFamily;
    }

    /// <summary>Windows draws these buttons: they follow the mode of the app, not the one of Windows.</summary>
    private static void ColorCaptionButtons(Window window)
    {
        var fg = Tokens.Color("Fg");
        var bar = window.AppWindow.TitleBar;
        bar.ButtonBackgroundColor = bar.ButtonInactiveBackgroundColor = Colors.Transparent;
        bar.ButtonForegroundColor = bar.ButtonHoverForegroundColor = bar.ButtonPressedForegroundColor = fg;
        bar.ButtonInactiveForegroundColor = Color.FromArgb(0x80, fg.R, fg.G, fg.B);
        bar.ButtonHoverBackgroundColor = Color.FromArgb(0x14, fg.R, fg.G, fg.B);
        bar.ButtonPressedBackgroundColor = Color.FromArgb(0x0C, fg.R, fg.G, fg.B);
    }
}

/// <summary>The families that stand for those of the Mac: SF Mono, New York.</summary>
public static class Families
{
    public static readonly FontFamily Mono = new("Cascadia Mono, Consolas");
    public static readonly FontFamily Serif = new("Georgia");

    /// <summary>The family of a setting; null for the usual one.</summary>
    public static FontFamily? Of(string name) => name.Trim().Length == 0 ? null : new FontFamily(name.Trim());
}
