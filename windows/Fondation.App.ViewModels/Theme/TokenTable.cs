using Fondation.App.Settings;
using uniffi.fondation_client_core;

namespace Fondation.App.Theme;

/// <summary>
/// Every color token of the app for one mode, as ARGB by name. The palettes of the themes and the
/// colors that follow the accent come from the core; the rest are the constants of the Mac app
/// (FStyle, SettingsColors, AU, DataSurface, PaletteColor...).
///
/// To add a token: a line here, then run the tests once with <c>FONDATION_UPDATE_TOKENS=1</c>, which
/// writes <c>Theme/Tokens.xaml</c>. A view names it with <c>{ThemeResource NameBrush}</c>.
/// </summary>
public static class TokenTable
{
    /// <summary>The tokens of the theme, the accent and the options saved on this device.</summary>
    public static IReadOnlyDictionary<string, uint> Of(Prefs prefs, bool dark) =>
        Of(Rust.ThemeColors(prefs.State, SettingPlatform.Desktop, dark), Rust.SelectedAccents(prefs.State, SettingPlatform.Desktop), dark);

    /// <summary>The default theme with its default accent: what Tokens.xaml holds.</summary>
    public static IReadOnlyDictionary<string, uint> Default(bool dark)
    {
        using var folder = new TemporaryPrefs();
        return Of(folder.Prefs, dark);
    }

    internal static Dictionary<string, uint> Of(ThemeColors c, AccentPair accents, bool dark)
    {
        var p = c.palette;
        uint Pick(uint d, uint l) => dark ? d : l;
        // The value of the theme, or the one of the default theme.
        uint Themed(uint? themed, uint d, uint l) => Solid(themed ?? Pick(d, l));
        var fg = Themed(p?.fg, 0xF5F5F5, 0x0A0A0A);
        var fgMuted = Themed(p?.fgMuted, 0xA1A1A1, 0x636363);
        var border = Themed(p?.border, 0x303030, 0xE3E3E3);
        var divider = Themed(p?.divider, 0x1D1D1D, 0xEDEDED);
        var textDim = Themed(p?.textDim, 0x6A6A6A, 0x9A9A9A);
        var composerBorder = Themed(p?.composerBorder, 0x333333, 0xDADADA);
        var accent = Solid(c.accent);

        var t = new Dictionary<string, uint>
        {
            // FStyle.swift
            ["Canvas"] = Themed(p?.canvas, 0x000000, 0xFFFFFF),
            ["Sidebar"] = Themed(p?.sidebar, 0x050503, 0xF7F7F7),
            ["Border"] = border,
            ["Divider"] = divider,
            ["Pill"] = Themed(p?.pill, 0x282828, 0xEBEBEB),
            ["ComposerBg"] = Themed(p?.composerBg, 0x0B0B0B, 0xFFFFFF),
            ["ComposerBorder"] = composerBorder,
            ["CardBg"] = Themed(p?.cardBg, 0x0C0C0C, 0xFFFFFF),
            ["CardBorder"] = Themed(p?.cardBorder, 0x3E3E3E, 0xDADADA),
            ["CodeBg"] = Themed(p?.codeBg, 0x191919, 0xF2F2F2),
            ["Text"] = Themed(p?.text, 0xE2E2E2, 0x1A1A1A),
            ["TextStrong"] = Themed(p?.textStrong, 0xF9F9FB, 0x000000),
            ["TextMuted"] = Themed(p?.textMuted, 0x8A8A8B, 0x6E6E6E),
            ["TextDim"] = textDim,
            ["Fg"] = fg,
            ["FgMuted"] = fgMuted,
            ["FieldBg"] = Themed(p?.composerBg, 0x161617, 0xFFFFFF),
            ["FieldBorder"] = border,
            ["ControlFg"] = Alpha(fg, 0.8),
            ["Hairline"] = p is null ? Pick(0xFF2A2A2A, 0x1A000000) : Alpha(p.hairline, p.hairlineAlpha),
            ["NewComposerBg"] = Themed(p?.composerBg, 0x0B0B0B, 0xFFFFFF),
            ["NewComposerBorder"] = Themed(p?.border, 0x1B1B1B, 0xE5E5E5),
            ["PanelDivider"] = Themed(p?.panelDivider, 0x121212, 0xEDEDED),
            ["CardDivider"] = 0xFF1C1C1C,
            ["Claude"] = 0xFFD97757,
            ["Working"] = 0xFF7186D0,
            ["Done"] = 0xFF7DCA96,
            ["Added"] = 0xFF7DCA96,
            ["Removed"] = 0xFFE5646B,
            ["Stop"] = 0xFFD9453F,
            ["SelectedRow"] = Solid(c.selectedRow),
            ["Bubble"] = Solid(c.bubble),
            // FondationPalette and MarkdownView: links, cards of code, borders of cards, the mark of a failure
            ["Link"] = 0xFF5EA0F7,
            ["DoneGreen"] = 0xFF45C983,
            ["DiffRed"] = 0xFFE55A5E,
            ["CodeCard"] = Pick(0xFF0F0F0F, 0xFFF5F5F5),
            ["SurfaceBorder"] = Pick(0x16FFFFFF, 0x14000000),
            ["FailureMark"] = Pick(0xFFDBA861, 0xFFA86B14),
            ["Guest"] = 0xFFD946EF,
            // AutomationColors: its pink as words and lines, then as a fill with what is written on it.
            ["AutoPink"] = Pick(0xFFF472B6, 0xFFDB2777),
            ["AutoPinkFill"] = 0xFFDB2777,
            ["OnAutoPink"] = 0xFFFFFFFF,
            ["AutoOk"] = Pick(0xFF22C55E, 0xFF15803D),
            ["AutoWarn"] = Pick(0xFFF59E0B, 0xFFB45309),
            ["AutoBad"] = Pick(0xFFEF4444, 0xFFDC2626),
            ["AutoRunning"] = Pick(0xFF60A5FA, 0xFF2563EB),
            ["Selection"] = Mix(Themed(p?.canvas, 0x000000, 0xFFFFFF), accent, dark ? 0.45 : 0.30),
            // Accent
            ["Accent"] = accent,
            ["OnAccent"] = Solid(c.onAccent),
            ["AccentSoft"] = Solid(c.accentSoft),
            ["AccentBorder"] = Alpha(accent, 0.45),
            ["AccentToggle"] = Alpha(accent, 0.30),
            ["FocusRing"] = Alpha(accent, c.focusRingAlpha),
            ["Send"] = Solid(c.sendFill),
            ["OnSend"] = Solid(c.sendGlyph),
            // FErrorParts: a fill that stands out from the page, and its label.
            ["ControlFill"] = Solid(Rust.ColorControlFill(c.accent, Rust.ColorPageBackground(dark))),
            ["OnControlFill"] = Solid(Rust.ColorBestOn(Rust.ColorControlFill(c.accent, Rust.ColorPageBackground(dark)))),
            ["AccentText"] = Solid(Rust.ColorReadableOn(Rust.ColorPageBackground(dark), c.accent)),
            // Veils of the text color: rows, buttons, tabs, menus.
            ["Fg04"] = Alpha(fg, 0.04),
            ["Fg06"] = Alpha(fg, 0.06),
            ["Fg08"] = Alpha(fg, 0.08),
            ["Fg14"] = Alpha(fg, 0.14),
            ["FgHover"] = Alpha(fg, dark ? 0.06 : 0.07),
            ["FgActive"] = Alpha(fg, dark ? 0.04 : 0.06),
            ["FgActiveTab"] = Alpha(fg, dark ? 0.07 : 0.08),
            // The row the keyboard is on, in a list that has no other mark.
            ["RowHighlight"] = Alpha(fg, 0.06),
            ["FooterIcon"] = 0xFF8B8B8B,
            // FStatus and FTone. The system colors are those of macOS.
            ["NeedsYou"] = Pick(0xFFE0A030, 0xFF9C5B00),
            ["OnNeedsYou"] = Pick(0xFF1F1400, 0xFFFFFFFF),
            ["Danger"] = Pick(0xFFFF453A, 0xFFFF3B30),
            ["Success"] = Pick(0xD930D158, 0xD934C759),
            ["Amber"] = 0xFFE8AD4A,
            ["ToneNeutral"] = Pick(0xFF98989D, 0xFF8E8E93),
            ["ToneSuccess"] = Pick(0xFF30D158, 0xFF34C759),
            ["ToneWarning"] = Pick(0xFFFF9F0A, 0xFFFF9500),
            ["ToneDanger"] = Pick(0xFFFF453A, 0xFFFF3B30),
            ["ToneProactive"] = 0xFFDB2777,
            // StatusCapsule
            ["CapsuleProgress"] = Pick(0xFFFFB020, 0xFFD97706),
            ["CapsuleFailure"] = Pick(0xFFFF6467, 0xFFDC2626),
            ["CapsuleSuccess"] = Pick(0xFF4ADE80, 0xFF16A34A),
            ["CapsuleAction"] = Alpha(Themed(p?.textStrong, 0xF9F9FB, 0x000000), dark ? 0.10 : 0.07),
            // Popovers, menus, the palette (MacChrome, PaletteColor)
            ["Popover"] = Pick(0xFF0C0C0C, 0xFFFFFFFF),
            ["Palette"] = Pick(0xFF010101, 0xFFFFFFFF),
            ["PaletteBorder"] = dark ? 0x14FFFFFF : border,
            ["PaletteKbd"] = Pick(Alpha(0xF5F5F5, 0.08), Alpha(0, 0.06)),
            ["PaletteFooter"] = Pick(Alpha(0xF5F5F5, 0.025), Alpha(0, 0.02)),
            ["PaletteFooterBorder"] = dark ? Alpha(0xF5F5F5, 0.07) : divider,
            ["PaletteScrim"] = Alpha(0, 0.64),
            ["SheetScrim"] = Alpha(0, 0.80),
            // FondationUI: groups of rows
            // The card of an approval: solid, a step above the page (ApprovalCardSurface).
            ["DetailsCard"] = p is null ? Pick(0xFF0C0C0C, 0xFFFFFFFF) : Solid(p.cardBg),
            ["ApprovalFill"] = p is null ? Pick(0xFF1C1C1E, 0xFFFFFFFF) : Solid(p.cardBg),
            ["ApprovalBorder"] = p is null ? Pick(0x14FFFFFF, border) : Solid(p.cardBorder),
            ["GroupFill"] = Pick(0x0DFFFFFF, Alpha(0, 0.035)),
            ["GroupBorder"] = Pick(Alpha(0xFFFFFF, 0.07), Alpha(0, 0.06)),
            ["GlassTint"] = p is null ? Pick(0xFF1C1C1E, 0xFFFCFCFC) : Solid(p.composerBg),
            ["GlassBorder"] = Pick(Alpha(0xFFFFFF, 0.10), Alpha(0, 0.10)),
            // Warm palette of the first versions (Theme.swift), where a screen still uses it
            ["WarmContent"] = Themed(p?.canvas, 0x0D0D0C, 0xFAF9F5),
            ["WarmPanel"] = Themed(p?.canvas, 0x0A0A09, 0xF6F5F0),
            ["WarmCard"] = Themed(p?.cardBg, 0x151514, 0xFFFFFF),
            ["WarmBubble"] = Themed(p?.bubble, 0x1E1E1C, 0xEFECE4),
            ["WarmCode"] = Themed(p?.codeBg, 0x111110, 0xF2F1ED),
        };
        Settings(t, p, dark);
        Activity(t, dark);
        Data(t, p, accents, dark);
        return t;
    }

    /// <summary>SettingsColors: veils of the main text color, so they hold on every theme.</summary>
    private static void Settings(Dictionary<string, uint> t, ThemePalette? p, bool dark)
    {
        uint Themed(uint? themed, uint d, uint l) => Solid(themed ?? (dark ? d : l));
        var strong = Themed(p?.fg, 0xECECEC, 0x1A1A1A);
        var muted = Themed(p?.fgMuted, 0x9E9E9E, 0x6B6B6B);
        void Veil(string name, double d, double l) => t["Settings" + name] = Alpha(strong, dark ? d : l);

        t["SettingsWindow"] = Themed(p?.canvas, 0x1D1D1D, 0xFFFFFF);
        t["SettingsSidebar"] = Themed(p?.sidebar, 0x181818, 0xF7F7F7);
        t["SettingsStrong"] = strong;
        t["SettingsMuted"] = muted;
        t["SettingsPlaceholder"] = Alpha(muted, 0.72);
        t["SettingsNavMuted"] = Alpha(muted, 0.85);
        t["SettingsNavIcon"] = Alpha(strong, 0.85);
        Veil("Hairline", 0.10, 0.09);
        Veil("RowDivider", 0.055, 0.07);
        Veil("Fill", 0.055, 0.05);
        Veil("FillHover", 0.085, 0.075);
        Veil("FillStrong", 0.14, 0.075);
        Veil("FillStrongHover", 0.19, 0.11);
        t["SettingsSegmentSelected"] = dark ? Alpha(strong, 0.22) : 0xFFFFFFFF;
        Veil("NavPill", 0.12, 0.075);
        Veil("NavHover", 0.05, 0.04);
        t["SettingsHighlight"] = dark ? Alpha(0xC9A227, 0.42) : Alpha(0xFFD84D, 0.55);
        t["SettingsCard"] = Themed(p?.cardBg, 0x232323, 0xFAFAFA);
        Veil("CardBorder", 0.08, 0.10);
        Veil("NavBorder", 0.075, 0.08);
        Veil("PanelBorder", 0.10, 0.12);
        t["SettingsField"] = Themed(p?.composerBg, 0x262626, 0xF2F2F2);
        Veil("FieldBorder", 0.10, 0.12);
        t["SettingsThemeCard"] = Themed(p?.cardBg, 0x242424, 0xF7F7F7);
        Veil("ThemeCardBorder", 0.09, 0.10);
        Veil("ThemeCardHover", 0.22, 0.22);
        Veil("Kbd", 0.08, 0.06);
        Veil("KbdHalf", 0.04, 0.03);
        t["SettingsSwitchOn"] = Themed(p?.accent, 0x2B71D6, 0x2A6FDB);
        t["SettingsSwitchOnSoft"] = Alpha(t["SettingsSwitchOn"], 0.35);
        t["SettingsSwitchThumb"] = Solid(p?.onAccent ?? 0xFFFFFF);
        Veil("SwitchOff", 0.20, 0.14);
        t["SettingsTrack"] = dark ? 0xFF272727 : 0xFFE4E4E7;
        t["SettingsThumb"] = dark ? 0xFF000000 : 0xFFFFFFFF;
        // SettingsSegmented.swift
        t["SegmentTrack"] = dark ? Alpha(0xFFFFFF, 0.075) : Alpha(0, 0.077);
        t["SegmentGray"] = dark ? Alpha(0xFFFFFF, 0.128) : Alpha(0, 0.123);
        t["SegmentHover"] = dark ? Alpha(0xFFFFFF, 0.04) : Alpha(0, 0.035);
        t["SegmentLine"] = dark ? Alpha(0xFFFFFF, 0.26) : Alpha(0, 0.237);
        t["SegmentText"] = dark ? Alpha(0xFFFFFF, 0.85) : Alpha(0, 0.85);
        // Keybindings and the theme editor
        t["ErrorText"] = 0xFFF87171;
        t["CautionText"] = 0xFFFBBF24;
    }

    /// <summary>AU of ActivityPages.swift: fixed values, the same in every theme.</summary>
    private static void Activity(Dictionary<string, uint> t, bool dark)
    {
        uint White(double a) => Alpha(0xFFFFFF, a);
        uint Black(double a) => Alpha(0, a);
        var fg = dark ? 0xFFF5F5F5 : 0xFF0A0A0A;
        t["AuFg"] = fg;
        t["AuFgHover"] = Alpha(fg, 0.07);
        t["AuFgHighlight"] = Alpha(fg, 0.08);
        t["AuMuted"] = dark ? 0xFFA1A1A1 : 0xFF636363;
        t["AuControl"] = dark ? White(0.0352) : Black(0.02);
        t["AuControlBorder"] = dark ? White(0.11) : Black(0.12);
        t["AuHairline"] = dark ? White(0.08) : Black(0.08);
        t["AuTopLight"] = dark ? White(0.06) : 0x00FFFFFF;
        t["AuCard"] = dark ? 0xFF111111 : 0xFFFFFFFF;
        t["AuBlue"] = 0xFF2D61E8;
        t["AuBlueRing"] = Alpha(0x2D61E8, 0.24);
        t["AuMenu"] = dark ? 0xFF111111 : 0xFFFFFFFF;
        t["AuMenuBorder"] = dark ? Alpha(0xF5F5F5, 0.10) : Black(0.10);
        t["AuTabTrack"] = dark ? White(0.044) : Black(0.05);
        t["AuTabThumb"] = dark ? White(0.0792) : 0xFFFFFFFF;
        t["AuUsageCard"] = dark ? 0xFF070707 : 0xFFFFFFFF;
        t["AuUsageCardBorder"] = dark ? White(0.048) : Black(0.08);
        t["AuSwitchOff"] = dark ? White(0.16) : Black(0.14);
        t["AuSwitchKnob"] = dark ? 0xFF000000 : 0xFFFFFFFF;
    }

    /// <summary>DataSurface and DataHue: the cards and the colors of the charts.</summary>
    private static void Data(Dictionary<string, uint> t, ThemePalette? p, AccentPair accents, bool dark)
    {
        var s = Rust.ChartSurface(
            p is null ? null : new ChartThemeColors(p.canvas, p.groupedCard, p.sidebar, p.cardBg, p.textStrong, p.fgMuted), dark, true);
        t["DataPage"] = Solid(s.page);
        t["DataCard"] = Solid(s.card);
        t["DataInset"] = Solid(s.inset);
        t["DataPrimary"] = Solid(s.primary);
        t["DataSecondary"] = Solid(s.secondary);
        t["DataTertiary"] = Solid(s.tertiary);
        t["DataHairline"] = Alpha(s.line, s.hairlineAlpha);
        t["DataGrid"] = Alpha(s.line, s.gridAlpha);
        t["DataSeparator"] = Alpha(s.line, s.separatorAlpha);
        t["DataHover"] = Alpha(s.primary, 0.025);
        t["DataPressed"] = Alpha(s.primary, 0.06);
        t["DataSkeletonLight"] = Alpha(s.card, 0.55);

        void Hue(string name, ChartHueColors h)
        {
            t[$"Hue{name}"] = Solid(h.mark);
            t[$"Hue{name}Ink"] = Solid(h.ink);
            t[$"Hue{name}Wash"] = Alpha(h.mark, h.washAlpha);
            t[$"Hue{name}Track"] = Alpha(h.mark, h.trackAlpha);
            t[$"Hue{name}Sweep"] = Solid(h.sweepStart);
        }
        foreach (var hue in Enum.GetValues<ChartHue>()) Hue(hue.ToString(), Rust.ChartHueColors(hue, dark));
        var a = dark ? accents.dark : accents.light;
        Hue("Accent", Rust.ChartAccentColors(a, a, dark));
    }

    /// <summary>
    /// The color of Windows' own contrast theme that stands for a token: <c>Window</c>,
    /// <c>WindowText</c>, <c>Highlight</c>, <c>HighlightText</c>, or <c>Clear</c> for a veil.
    /// Nothing of ours shows there.
    /// </summary>
    public static string HighContrast(string token)
    {
        if (Marks.Contains(token)) return "Highlight";
        if (OnMarks.Contains(token)) return "HighlightText";
        if (Texts.Contains(token) || token.EndsWith("Ink", StringComparison.Ordinal)
            || token.EndsWith("Border", StringComparison.Ordinal) || token.EndsWith("Divider", StringComparison.Ordinal)
            || token.EndsWith("Hairline", StringComparison.Ordinal))
        {
            return "WindowText";
        }
        if (token.StartsWith("Fg0", StringComparison.Ordinal) || token.StartsWith("Fg1", StringComparison.Ordinal)
            || Veils.Contains(token)) return "Clear";
        return token.StartsWith("Hue", StringComparison.Ordinal) && !token.EndsWith("Wash", StringComparison.Ordinal)
            && !token.EndsWith("Track", StringComparison.Ordinal) ? "WindowText" : "Window";
    }

    private static readonly HashSet<string> Marks =
    [
        "Accent", "AccentBorder", "AccentSoft", "FocusRing", "Send", "ControlFill", "SelectedRow", "SettingsSwitchOn",
        "SettingsSwitchOnSoft", "SettingsNavPill", "SettingsHighlight", "AuBlue", "AuBlueRing", "AccentToggle", "HueAccent", "RowHighlight", "AutoPinkFill",
    ];
    private static readonly HashSet<string> OnMarks = ["OnAutoPink", "OnAccent", "OnSend", "OnControlFill", "SettingsSwitchThumb", "SettingsSegmentSelected"];
    private static readonly HashSet<string> Veils =
    [
        "FgHover", "FgActive", "FgActiveTab", "AuFgHover", "AuFgHighlight", "AuTopLight", "DataHover", "DataPressed", "SegmentHover",
        "SettingsNavHover", "SettingsFillHover", "DataSkeletonLight",
    ];
    private static readonly HashSet<string> Texts =
    [
        "Text", "TextStrong", "TextMuted", "TextDim", "Fg", "FgMuted", "ControlFg", "Claude", "Working", "Done", "Added", "Removed", "Stop", "Link", "DoneGreen", "DiffRed", "FailureMark", "Guest",
        "AccentText", "FooterIcon", "NeedsYou", "Danger", "Success", "Amber", "ToneNeutral", "ToneSuccess", "ToneWarning", "ToneDanger",
        "ToneProactive", "CapsuleProgress", "CapsuleFailure", "CapsuleSuccess", "SettingsStrong", "SettingsMuted", "SettingsPlaceholder",
        "SettingsNavMuted", "SettingsNavIcon", "SettingsThemeCardHover", "SettingsSwitchOff", "SegmentLine", "SegmentText", "ErrorText",
        "CautionText", "AuFg", "AuMuted", "AuSwitchOff", "DataPrimary", "DataSecondary", "DataTertiary", "DataGrid", "DataSeparator", "Border", "Divider",
        "Hairline", "AutoPink", "AutoOk", "AutoWarn", "AutoBad", "AutoRunning",
    ];

    private static uint Solid(uint rgb) => rgb | 0xFF000000;

    /// <summary>This part of the second color over the first.</summary>
    private static uint Mix(uint under, uint over, double part)
    {
        uint At(int shift) => (uint)Math.Round(((under >> shift) & 0xFF) * (1 - part) + ((over >> shift) & 0xFF) * part) << shift;
        return Solid(At(16) | At(8) | At(0));
    }

    /// <summary>The color at this opacity, 0 to 1.</summary>
    public static uint Alpha(uint rgb, double opacity) =>
        (rgb & 0xFFFFFF) | (uint)Math.Round(Math.Clamp(opacity, 0, 1) * 255, MidpointRounding.AwayFromZero) << 24;

    private sealed class TemporaryPrefs : IDisposable
    {
        private readonly string folder = Directory.CreateTempSubdirectory("fondation-tokens-").FullName;

        public TemporaryPrefs() => Prefs = new Prefs(folder, _ => { });

        public Prefs Prefs { get; }

        public void Dispose()
        {
            Prefs.Dispose();
            try { Directory.Delete(folder, true); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }
}
