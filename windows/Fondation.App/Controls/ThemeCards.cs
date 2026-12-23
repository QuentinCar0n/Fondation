using System.Text.Json;
using System.Text.Json.Nodes;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;

namespace Fondation.App.Controls;

/// <summary>A small window in the colors of an accent, light on the left and dark on the right (AccentPalettePreview).</summary>
public sealed partial class AccentPreview : UserControl
{
    public AccentPreview(uint light, uint dark)
    {
        Content = Kit.Line(0, ("*", Half(light, false)), ("*", Half(dark, true)));
        IsTabStop = false;
        this.Decorative();
    }

    private static Grid Half(uint accent, bool dark)
    {
        uint Pick(uint d, uint l) => dark ? d : l;
        SolidColorBrush B(uint c) => Tokens.Fixed(c);
        uint line = Pick(0x3A3A3E, 0xDCDCE0), soft = Pick(0x2A2A2E, 0xE9E9EC), border = Pick(0x2C2C30, 0xE2E2E6);
        Border Bar(double height, uint color, double width = double.NaN) => new()
        {
            Height = height, Width = width, Background = B(color), CornerRadius = new CornerRadius(height / 2), HorizontalAlignment = double.IsNaN(width) ? HorizontalAlignment.Stretch : HorizontalAlignment.Left,
        };
        var rows = Kit.Column(4, Bar(3, line, 9).Pad(0, 0, 0, 1));
        for (var i = 0; i < 3; i++)
        {
            var on = i == 1;
            rows.Children.Add(new Border
            {
                Height = 9, CornerRadius = new CornerRadius(3), Background = on ? B(Rust.ColorMix(Pick(0x161618, 0xFFFFFF), accent, dark ? 0.24 : 0.14)) : null, Padding = new Thickness(2, 0, 2, 0),
                Child = Kit.Line(2, ("Auto", new Border { Width = 3, Height = 3, CornerRadius = new CornerRadius(1.5), Background = B(on ? accent : line) }),
                    ("*", Bar(2.5, on ? Pick(0xE6E6EA, 0x2A2A2E) : line))),
            });
        }
        var side = new Border { Background = B(Pick(0x161618, 0xF5F5F6)), BorderBrush = B(border), BorderThickness = new Thickness(0, 0, 1, 0), Padding = new Thickness(3, 6, 3, 4), Child = rows };
        var bubble = new Border
        {
            Width = 34, Height = 10, CornerRadius = new CornerRadius(4), HorizontalAlignment = HorizontalAlignment.Right, Background = B(Rust.ColorMix(Pick(0x1E1E21, 0xF1F1F3), accent, dark ? 0.10 : 0.07)),
        };
        var send = new Border { Width = 9, Height = 9, CornerRadius = new CornerRadius(4.5), Background = B(accent), Child = Kit.Icon(AppIcon.Up, 6).With(i => i.Foreground = B(Rust.ColorBestOn(accent))) };
        var composer = new Border
        {
            Height = 15, CornerRadius = new CornerRadius(5), Background = B(Pick(0x18181B, 0xFFFFFF)), BorderBrush = B(border), BorderThickness = new Thickness(1), Padding = new Thickness(4, 0, 2, 0),
            VerticalAlignment = VerticalAlignment.Bottom, Child = Kit.Line(4, ("*", Bar(3, soft, 24)), ("Auto", send)),
        };
        var page = new Grid
        {
            Padding = new Thickness(6, 8, 6, 6),
            Children = { Kit.Column(5, bubble, Bar(3, line, 52), Bar(3, soft, 38), Kit.Row(4, Bar(3, accent, 16), Bar(3, line, 21))), composer },
        };
        var half = Kit.Line(0, ("24", side), ("*", page));
        half.Background = B(Pick(0x0E0E10, 0xFFFFFF));
        return half;
    }
}

/// <summary>An accent to choose (AccentPaletteCards). <c>half</c>: chosen for one mode only.</summary>
public sealed partial class AccentCard : UserControl
{
    private readonly Border card, ring;

    public AccentCard(string name, uint light, uint dark, bool selected, string half, Action choose, Func<MenuFlyout>? menu)
    {
        IsTabStop = false;
        var preview = new SoftButton
        {
            Height = 76, CornerRadius = new CornerRadius(8), HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch, Content = new AccentPreview(light, dark),
        }.Colors(null, "Fg04", "SettingsThemeCardBorder").Does(choose).Named((selected ? Texts.Accent_UseActive : Texts.Accent_Use).Fill(("name", name)), "fd.accent." + name);
        Border Swatch(uint c) => new() { Width = 10, Height = 10, CornerRadius = new CornerRadius(5), Background = Tokens.Fixed(c), BorderBrush = Tokens.Brush("SettingsThemeCardBorder"), BorderThickness = new Thickness(0.5) };
        var more = menu is null ? null : SoftButton.OfIcon(AppIcon.More, Texts.Accent_Options.Fill(("name", name)), null, 20, 12, "SettingsMuted");
        if (more is not null)
        {
            more.Opacity = selected ? 1 : 0.55;
            more.Click += (_, _) => menu!().ShowAt(more);
        }
        var foot = Kit.Line(8, ("Auto", Kit.Row(3, Swatch(light), Swatch(dark))), ("*", Kit.Row(6, Kit.Text(name, 13, "SettingsStrong", FontWeights.Medium),
            half.Length == 0 ? null : Kit.Text(half, 11, "SettingsMuted", FontWeights.Medium))),
            ("Auto", selected ? Kit.Icon(AppIcon.CheckCircle, 14, "Accent").With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled) : null), ("Auto", more)).Pad(4, 8, 4, 0);
        foot.MinHeight = 20;
        card = Kit.Box(Kit.Column(0, preview, foot), "SettingsThemeCard", "SettingsThemeCardBorder", 12, new Thickness(8));
        ring = new Border { CornerRadius = new CornerRadius(12), BorderBrush = Tokens.Brush("Accent"), BorderThickness = new Thickness(2), IsHitTestVisible = false }.Shown(selected);
        Content = new Grid { Children = { card, ring } };
        PointerEntered += (_, _) => Hover(true);
        PointerExited += (_, _) => Hover(false);
        void Hover(bool on)
        {
            if (selected) return;
            card.BorderBrush = Tokens.Brush(on ? "SettingsThemeCardHover" : "SettingsThemeCardBorder");
            if (more is not null) more.Opacity = on ? 1 : 0.55;
            card.Translation = new System.Numerics.Vector3(0, on && !Motion.Reduced ? -1 : 0, 0);
        }
    }

    /// <summary>The eight accents and those of the user, on lines of cards that fill the width.</summary>
    internal static CardGrid All(Prefs prefs, Action<string> edit)
    {
        var grid = new CardGrid(160, 11.5);
        void Draw()
        {
            grid.Children.Clear();
            var basis = prefs.Text("pref.appearance.theme");
            string Half(string key) => prefs.Text(key) is { Length: > 0 } v ? v : basis;
            string light = Canonical(Half("pref.appearance.themeLight")), dark = Canonical(Half("pref.appearance.themeDark"));
            foreach (var (id, name, l, d, own) in List(prefs))
            {
                var (inLight, inDark) = (id == light, id == dark);
                grid.Children.Add(new AccentCard(name, l, d, inLight || inDark, inLight == inDark ? "" : inLight ? Texts.Appearance_Light : Texts.Appearance_Dark, () =>
                {
                    prefs.Reset("pref.appearance.themeLight");
                    prefs.Reset("pref.appearance.themeDark");
                    prefs.Set("pref.appearance.theme", id);
                }, own ? () =>
                {
                    var item = new MenuFlyoutItem { Text = Texts.Editor_Edit };
                    item.Click += (_, _) => edit(name);
                    return new MenuFlyout { Items = { item } };
                } : null));
            }
        }
        void Follow(string key) { if (key.StartsWith("pref.appearance.theme", StringComparison.Ordinal) || key == "pref.appearance.customThemes") Draw(); }
        Draw();
        return grid.While(() => { prefs.Changed += Follow; Tokens.Changed += Draw; }, () => { prefs.Changed -= Follow; Tokens.Changed -= Draw; });
    }

    private static string Canonical(string id) => id.StartsWith("custom:", StringComparison.Ordinal) ? id : Rust.AccentPalette(id)?.id ?? "indigo";

    private static IEnumerable<(string Id, string Name, uint Light, uint Dark, bool Own)> List(Prefs prefs)
    {
        foreach (var p in Rust.AccentPalettes()) yield return (p.id, p.name, p.light, p.dark, false);
        foreach (var t in CustomThemes.Read(prefs)) yield return ("custom:" + t.Name, t.Name, t.Accent, t.Accent, true);
    }
}

/// <summary>Cards of one width on each line: as many as fit, at least this wide.</summary>
public sealed partial class CardGrid(double least, double spacing, double most = double.PositiveInfinity) : Panel
{
    private (int Columns, double Width) Fit(double available)
    {
        if (double.IsInfinity(available)) return (Math.Max(1, Children.Count), least);
        var columns = Math.Max(1, (int)((available + spacing) / (least + spacing)));
        return (columns, Math.Min(most, (available - spacing * (columns - 1)) / columns));
    }

    protected override Windows.Foundation.Size MeasureOverride(Windows.Foundation.Size available)
    {
        var (columns, width) = Fit(available.Width);
        double height = 0, line = 0;
        for (var i = 0; i < Children.Count; i++)
        {
            Children[i].Measure(new(width, double.PositiveInfinity));
            if (i % columns == 0) { height += line + (i > 0 ? spacing : 0); line = 0; }
            line = Math.Max(line, Children[i].DesiredSize.Height);
        }
        return new(double.IsInfinity(available.Width) ? columns * (width + spacing) - spacing : available.Width, height + line);
    }

    protected override Windows.Foundation.Size ArrangeOverride(Windows.Foundation.Size final)
    {
        var (columns, width) = Fit(final.Width);
        double y = 0;
        for (var i = 0; i < Children.Count; i += columns)
        {
            var line = Children.Skip(i).Take(columns).ToList();
            var height = line.Max(c => c.DesiredSize.Height);
            for (var j = 0; j < line.Count; j++) line[j].Arrange(new(j * (width + spacing), y, width, height));
            y += height + spacing;
        }
        return final;
    }
}

/// <summary>The three themes (MacThemePicker), with the option each one has.</summary>
public sealed partial class ThemePicker : UserControl
{
    private readonly Prefs prefs;
    private readonly Action push;

    /// <param name="push">Sends the theme to the daemon, for the other devices.</param>
    public ThemePicker(Prefs prefs, Action push)
    {
        this.prefs = prefs;
        this.push = push;
        IsTabStop = false;
        void Follow(string key) { if (key.StartsWith("fondation.theme", StringComparison.Ordinal)) DispatcherQueue.TryEnqueue(Draw); }
        this.While(() => prefs.Changed += Follow, () => prefs.Changed -= Follow);
        Draw();
    }

    private void Set(string key, object value)
    {
        if (value is bool b) prefs.Set(key, b); else prefs.Set(key, (string)value);
        push();
    }

    private void Draw()
    {
        var now = Rust.ThemeSettings(prefs.State);
        var cards = new CardGrid(200, 11.5);
        foreach (var t in Rust.ThemeChoices())
        {
            var minis = Kit.Line(6, ("*", Mini(t.id, false, now.codexGreen)), ("*", Mini(t.id, true, now.codexGreen))).With(g => g.Height = 110);
            cards.Children.Add(Card(Kit.Column(8, minis, Kit.Column(2, Kit.Text(t.title, 13, "SettingsStrong", FontWeights.SemiBold), Kit.Text(t.subtitle, 11.5, "SettingsMuted"))),
                t.id == now.theme, () => Set("fondation.theme", t.id)).Named((t.id == now.theme ? Texts.Accent_UseActive : Texts.Accent_Use).Fill(("name", t.title)), "fd.theme." + t.id));
        }
        var option = now.theme switch
        {
            "claude" => new SettingsSection("Claude") { new SettingsRow(Texts.Theme_SerifHeadings, Texts.Theme_SerifDetail, Fields.Switch(now.claudeSerif, v => Set("fondation.theme.claudeSerif", v))) },
            "codex" => new SettingsSection("Codex") { new SettingsRow(Texts.Theme_GreenAccent, Texts.Theme_GreenDetail, Fields.Switch(now.codexGreen, v => Set("fondation.theme.codexAccent", v))) },
            _ => null,
        };
        Content = Kit.Column(8, Kit.Text(Texts.Theme_Title, 15, "SettingsStrong", FontWeights.SemiBold).Pad(16, 0, 16, 0).Heading(2), cards.Pad(16, 0, 16, 28), option);
    }

    /// <summary>A card to choose: a border of 2 in the accent when it is on.</summary>
    internal static SoftButton Card(UIElement content, bool selected, Action choose) => new SoftButton
    {
        Padding = new Thickness(selected ? 7 : 8), CornerRadius = new CornerRadius(12), HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalAlignment = VerticalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Top, Content = content,
    }.Colors("SettingsThemeCard", "Fg04", selected ? "Accent" : "SettingsThemeCardBorder").With(b => b.BorderThickness = new Thickness(selected ? 2 : 1)).Does(choose).State(selected ? "selected" : "");

    /// <summary>A window in the colors of a theme, drawn from its palette (ThemeMiniWindow).</summary>
    internal static Border Mini(string id, bool dark, bool codexGreen)
    {
        var p = Rust.ThemePalette(id, dark, false, codexGreen);
        SolidColorBrush B(uint c, double o = 1) => Tokens.Fixed(c, o);
        Border Bar(double w, uint c, double o) => new() { Width = w, Height = 3, CornerRadius = new CornerRadius(1.5), Background = B(c, o), HorizontalAlignment = HorizontalAlignment.Left };
        var side = new Border { Background = B(p.sidebar), Padding = new Thickness(6), Child = Kit.Column(4, Bar(22, p.fgMuted, 0.6), Bar(18, p.fgMuted, 0.3), Bar(18, p.fgMuted, 0.3), Bar(18, p.fgMuted, 0.3)) };
        var send = id == "fondation" || p.accent == p.fg ? p.fg : p.accent;
        var composer = new Border
        {
            Height = 15, CornerRadius = new CornerRadius(5), Background = B(p.composerBg), BorderBrush = B(p.composerBorder), BorderThickness = new Thickness(0.5), Padding = new Thickness(5, 0, 2, 0),
            VerticalAlignment = VerticalAlignment.Bottom,
            Child = Kit.Line(3, ("*", Bar(30, p.fgMuted, 0.3)), ("Auto", new Border { Width = 10, Height = 10, CornerRadius = new CornerRadius(5), Background = B(send) })),
        };
        var aa = Kit.Text("Aa", 10, "Fg", FontWeights.SemiBold).With(t =>
        {
            t.Foreground = B(p.fg);
            if (id == "claude") t.FontFamily = Families.Serif;
            if (id == "codex") t.FontFamily = Families.Mono;
        });
        var page = new Grid
        {
            Background = B(p.canvas), Padding = new Thickness(6),
            Children = { Kit.Column(5, aa, Bar(40, p.fgMuted, 0.45), new Border { Width = 30, Height = 9, CornerRadius = new CornerRadius(4), Background = B(p.bubble), HorizontalAlignment = HorizontalAlignment.Right }), composer },
        };
        return new Border { CornerRadius = new CornerRadius(7), BorderBrush = B(p.border), BorderThickness = new Thickness(0.5), Child = Kit.Line(0, ("34", side), ("*", page)) }.Decorative();
    }
}

/// <summary>The styles of the working row, each one alive in its card (MacWorkingIndicatorPicker).</summary>
public sealed partial class IndicatorPicker : UserControl
{
    private const string Key = "fondation.theme.workingIndicator";

    public IndicatorPicker(Prefs prefs, Action push)
    {
        IsTabStop = false;
        void Follow(string key) { if (key.StartsWith("fondation.theme", StringComparison.Ordinal)) DispatcherQueue.TryEnqueue(Draw); }
        this.While(() => prefs.Changed += Follow, () => prefs.Changed -= Follow);
        Draw();
        void Draw()
        {
            var now = Rust.ThemeSettings(prefs.State);
            var cards = new CardGrid(196, 11.5, 400);
            foreach (var c in Rust.WorkingIndicatorChoices())
            {
                var on = c.id == now.workingIndicator;
                var shown = Rust.ResolvedWorkingIndicator(c.id, now.theme, "");
                var well = new Border
                {
                    MinHeight = 52, Padding = new Thickness(12, 0, 12, 0), CornerRadius = new CornerRadius(8), Background = Tokens.Brush("Canvas"), BorderBrush = Tokens.Brush("SettingsThemeCardBorder"),
                    BorderThickness = new Thickness(0.5), Child = WorkingRow.Preview(shown).With(r => r.VerticalAlignment = VerticalAlignment.Center),
                };
                var chip = c.id != "auto" ? null : Kit.Box(Kit.Text(Rust.WorkingIndicatorChoices().First(x => x.id == shown).title, 10.5, "SettingsMuted", FontWeights.Medium), "SettingsThemeCardBorder", radius: 8, padding: new Thickness(6, 1, 6, 1));
                var head = Kit.Line(6, ("*", Kit.Row(6, Kit.Text(c.title, 13, "SettingsStrong", FontWeights.SemiBold), chip)),
                    ("Auto", on ? Kit.Icon(AppIcon.CheckCircle, 13, "Accent").With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled) : null));
                var card = ThemePicker.Card(Kit.Column(8, well, Kit.Column(2, head, Kit.Text(c.subtitle, 11.5, "SettingsMuted"))), on, () => { prefs.Set(Key, c.id); push(); });
                AutomationProperties.SetHelpText(card, c.subtitle);
                cards.Children.Add(card.Named((on ? Texts.Indicator_Selected : Texts.Indicator_Name).Fill(("title", c.title)), "fd.indicator." + c.id));
            }
            Content = Kit.Column(8, Kit.Text(Texts.Indicator_Title, 15, "SettingsStrong", FontWeights.SemiBold).Pad(16, 0, 16, 0).Heading(2), cards.Pad(16, 0, 16, 28)).Id("working-indicator-picker");
        }
    }
}

/// <summary>An accent made by the user, with all the fields the Mac keeps.</summary>
public sealed record CustomTheme(string Name, uint Accent, JsonObject Json);

public static class CustomThemes
{
    private const string Key = "pref.appearance.customThemes";

    internal static List<CustomTheme> Read(Prefs prefs)
    {
        try
        {
            return [.. (JsonNode.Parse(prefs.Text(Key) is { Length: > 0 } t ? t : "[]") as JsonArray ?? []).OfType<JsonObject>()
                .Where(o => o["name"] is JsonValue && o["accent"] is JsonValue).Select(o => new CustomTheme(o["name"]!.GetValue<string>(), o["accent"]!.GetValue<uint>(), o))];
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException) { return []; }
    }

    /// <summary>False when another theme has this name.</summary>
    internal static bool Save(Prefs prefs, JsonObject theme, string? replacing)
    {
        var all = Read(prefs);
        var name = theme["name"]!.GetValue<string>();
        if (name != replacing && all.Any(t => t.Name == name)) return false;
        var list = new JsonArray();
        var placed = false;
        foreach (var t in all)
        {
            if (t.Name == replacing) { list.Add(theme.DeepClone()); placed = true; }
            else list.Add(t.Json.DeepClone());
        }
        if (!placed) list.Add(theme.DeepClone());
        if (!prefs.Set(Key, list.ToJsonString())) return false;
        // The renamed theme stays the chosen one.
        foreach (var key in new[] { "pref.appearance.theme", "pref.appearance.themeLight", "pref.appearance.themeDark" })
        {
            if (replacing is not null && prefs.Text(key) == "custom:" + replacing) prefs.Set(key, "custom:" + name);
        }
        return true;
    }
}

/// <summary>Create theme, Edit theme (ThemeEditorSheet).</summary>
public sealed partial class ThemeEditor : UserControl
{
    public ThemeEditor(Prefs prefs, string? editing, Action close)
    {
        IsTabStop = false;
        var old = editing is null ? null : CustomThemes.Read(prefs).FirstOrDefault(t => t.Name == editing);
        uint Color(string field, uint otherwise) => old?.Json[field] is JsonValue v && v.TryGetValue(out uint c) ? c : otherwise;
        uint accent = Color("accent", 0x5D63E6), background = Color("background", 0x161616), foreground = Color("foreground", 0xEDEDED), border = Color("border", 0x2A2A2A);
        var mode = (string?)old?.Json["appearance"] ?? "dark";
        var advanced = old?.Json["foreground"] is not null || old?.Json["border"] is not null;

        var name = Fields.Text(old?.Name ?? "", Texts.Editor_NameExample, double.NaN, label: Texts.Editor_Name);
        var css = Fields.Area((string?)old?.Json["customCSS"] ?? "", "", 110, Texts.Editor_CustomCss, mono: true);
        css.FontSize = 12;
        AutomationProperties.SetHelpText(css, Texts.Editor_CssHint);
        // Tab moves on: AcceptsReturn alone keeps it a way out.
        var clear = SoftButton.Ghost(Texts.Editor_ClearCss, () => css.Text = "").With(b => b.IsEnabled = css.Text.Length > 0);
        css.TextChanged += (_, _) => clear.IsEnabled = css.Text.Length > 0;

        var filter = Fields.Text("", Texts.Editor_Filter, double.NaN);
        var rows = new StackPanel { Spacing = 8 };
        void Filter()
        {
            rows.Children.Clear();
            bool Has(string label) => label.Contains(filter.Text.Trim(), StringComparison.CurrentCultureIgnoreCase);
            if (Has(Texts.Editor_Foreground)) rows.Children.Add(ColorRow(Texts.Editor_Foreground, foreground, c => foreground = c));
            if (Has(Texts.Editor_Border)) rows.Children.Add(ColorRow(Texts.Editor_Border, border, c => border = c));
            if (rows.Children.Count == 0) rows.Children.Add(Kit.Text(Texts.Editor_NoMatches, 12, "SettingsMuted"));
        }
        filter.TextChanged += (_, _) => Filter();
        Filter();
        var more = Kit.Column(8, filter, rows).Shown(advanced);

        var error = Kit.Text("", 12, "ErrorText", wrap: true).Shown(false);
        AutomationProperties.SetLiveSetting(error, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Assertive);
        void Save()
        {
            var title = name.Text.Trim();
            var json = new JsonObject { ["name"] = title, ["accent"] = accent, ["appearance"] = mode, ["background"] = background };
            if (advanced) { json["foreground"] = foreground; json["border"] = border; }
            if (css.Text.Length > 0) json["customCSS"] = css.Text;
            var problem = title.Length == 0 ? Texts.Editor_NameFirst : CustomThemes.Save(prefs, json, old?.Name) ? "" : old is null ? Texts.Editor_CreateFailed : Texts.Editor_SaveFailed;
            error.Text = problem;
            error.Shown(problem.Length > 0);
            if (problem.Length == 0) close();
        }

        var body = Kit.Column(14, new ScrollViewer
        {
            MaxHeight = 520, HorizontalScrollMode = ScrollMode.Disabled,
            Content = Kit.Column(16,
                Section(Texts.Editor_Name, "", name),
                Section(Texts.Editor_Appearance, "", new Segmented([("light", Texts.Appearance_Light), ("dark", Texts.Appearance_Dark)], mode, m => mode = m, Texts.Editor_AppearanceLabel).With(s => s.Width = 180)),
                Section(Texts.Editor_Colors, Texts.Editor_ColorsDetail, ColorRow(Texts.Editor_Accent, accent, c => accent = c), ColorRow(Texts.Editor_Background, background, c => background = c)),
                Section(Texts.Editor_Advanced, "", Kit.Line(8, ("*", Kit.Text(Texts.Editor_UseAdvanced, 13, "SettingsStrong")),
                    ("Auto", Fields.Switch(advanced, on => { advanced = on; more.Shown(on); }, Texts.Editor_UseAdvanced))), more),
                Section(Texts.Editor_Css, "", Kit.Line(8, ("*", Kit.Text(Texts.Editor_CustomCss, 13, "SettingsStrong", FontWeights.Medium)), ("Auto", clear)), css,
                    Kit.Text(Texts.Editor_CssNote, 12, "SettingsMuted", wrap: true))).Pad(0, 0, 12, 0),
        }, error, Kit.Row(8, SoftButton.Action(Texts.Editor_Cancel, close), SoftButton.Action(old is null ? Texts.Editor_Create : Texts.Editor_Save, Save, prominent: true).Id("fd.themeEditor.save"))
            .With(r => r.HorizontalAlignment = HorizontalAlignment.Right));

        SoftButton? fold = null;
        fold = SoftButton.OfIcon(AppIcon.Expand, Texts.Editor_Minimize, () =>
        {
            var small = body.Visibility == Visibility.Visible;
            body.Shown(!small);
            ((RoleIcon)fold!.Content).Role = small ? AppIcon.Collapse : AppIcon.Expand;
            fold.Named(small ? Texts.Editor_Expand : Texts.Editor_Minimize).Tip(small ? Texts.Editor_Expand : Texts.Editor_Minimize);
        }, 24, 14, "SettingsMuted");
        var title = Kit.Text(old is null ? Texts.Editor_Create : Texts.Editor_Edit, 16, "SettingsStrong", FontWeights.SemiBold).Heading(1);
        Content = Kit.Box(Kit.Column(14, Kit.Line(4, ("*", title), ("Auto", fold), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Editor_Close, close, 24, 14, "SettingsMuted"))), body),
            "SettingsWindow", "SettingsPanelBorder", 12, new Thickness(20)).With(b => b.Width = 440);
        Loaded += (_, _) => name.Focus(FocusState.Programmatic);
    }

    private static StackPanel Section(string title, string detail, params UIElement[] content) =>
        Kit.Column(8, [Kit.Row(6, Kit.Text(title, 12, "SettingsMuted", FontWeights.Medium), detail.Length == 0 ? null : Kit.Text(detail, 12, "SettingsNavMuted")), .. content]);

    private static Grid ColorRow(string label, uint color, Action<uint> changed)
    {
        var hex = Kit.Text($"#{color:X6}", 12, "SettingsMuted", mono: true).Named(Texts.Editor_HexLabel.Fill(("label", label)));
        var well = new SoftButton { Width = 38, Height = 22, CornerRadius = new CornerRadius(5) }.Colors(null, "Fg04", "SettingsFieldBorder").Named(label);
        well.Background = Tokens.Fixed(color);
        well.Click += (_, _) =>
        {
            var picker = new ColorPicker { Color = Tokens.Rgb(color | 0xFF000000), IsAlphaEnabled = false, IsMoreButtonVisible = false };
            picker.ColorChanged += (_, e) =>
            {
                color = (uint)(e.NewColor.R << 16 | e.NewColor.G << 8 | e.NewColor.B);
                hex.Text = $"#{color:X6}";
                well.Background = Tokens.Fixed(color);
                changed(color);
            };
            new Flyout { Content = picker, Placement = FlyoutPlacementMode.Left }.ShowAt(well);
        };
        return Kit.Line(8, ("*", Kit.Text(label, 13, "SettingsStrong")), ("Auto", hex), ("Auto", well));
    }
}
