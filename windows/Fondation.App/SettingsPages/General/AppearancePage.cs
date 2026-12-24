using Fondation.App.Controls;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Animation;

namespace Fondation.App.SettingsPages;

/// <summary>Settings > Appearance (AppearanceSettingsPage). The simple interface has the theme, the color scheme and the text size.</summary>
public sealed partial class AppearancePage : UserControl
{
    private const string TextSize = "pref.appearance.uiFontSize", Mono = "pref.appearance.monoFontFamily", CodeSize = "pref.appearance.codeFontSize", Separate = "pref.appearance.separateFonts";

    public AppearancePage(AppServices services)
    {
        IsTabStop = false;
        var rows = new Rows(services);
        void Push() => _ = services.PushThemeAsync();
        Content = Kit.Column(0,
            new ThemePicker(services.Prefs, Push),
            rows.Advanced ? new IndicatorPicker(services.Prefs, Push) : null,
            new SchemeCards(services),
            rows.Advanced ? new PalettesSection(services) : new Border { Height = 24 },
            new SettingsSection(Texts.Look_Text)
            {
                rows.Row(rows.Int(TextSize), Texts.Look_TextSize, Texts.Look_TextSizeDetail, rows.Numbers(TextSize, 12, 20, Texts.Look_Px, Texts.Look_TextSize), Texts.Look_TextSizeReset),
            },
            rows.Advanced ? Interface(services, rows) : null,
            rows.Advanced ? Typography(services, rows) : null);
    }

    private static SettingsSection Interface(AppServices services, Rows rows) => new(Texts.Look_Interface)
    {
        new SettingsRow(Texts.Look_Glass, Texts.Look_GlassDetail, rows.Slider("pref.appearance.glassOpacity", 40, 100, 5, "{n}%", Texts.Look_Glass)),
        rows.Pick("pref.appearance.chatWidth", Texts.Look_ChatWidth, Texts.Look_ChatWidthDetail,
            [new("compact", Texts.Look_Compact), new("comfortable", Texts.Look_Comfortable), new("wide", Texts.Look_Wide), new("full", Texts.Look_FullWidth)], width: 160),
        new SettingsRow(Texts.Look_Details, Texts.Look_DetailsDetail, Details(rows)),
        new SettingsRow(Texts.Look_Rows, Texts.Look_RowsDetail, SoftButton.Action(Texts.Look_Customize, () => services.Shell.Overlays.Show("chats.rowLayout")).Id("fd.settings.rowLayout")),
        rows.Pick("pref.appearance.effortDisplay", Texts.Look_Effort, Texts.Look_EffortDetail, [new("label", Texts.Look_EffortWord), new("bars", Texts.Look_EffortBars)], width: 160),
        rows.Switch("pref.appearance.renderMath", Texts.Look_Math, Texts.Look_MathDetail, reset: Texts.Look_MathReset),
        SettingsStackRow.Advanced(
            new SettingsRow(Texts.Look_Panels, Texts.Look_PanelsDetail, Kit.Row(12, PanelPreview(services),
                rows.Slider("pref.appearance.panelAnimationMs", 0, 400, 25, Texts.Look_Ms, Texts.Look_PanelsName, 92))),
            rows.Switch("pref.appearance.composerContext", Texts.Look_Context, Texts.Look_ContextDetail, Texts.Look_ContextName, Texts.Look_ContextReset),
            rows.Switch(rows.Daemon("translucent_sidebar", true), Texts.Look_Translucent, Texts.Look_TranslucentDetail)),
    };

    /// <summary>What the card of the details shows; one choice for each opening of the menu.</summary>
    private static Border Details(Rows rows)
    {
        var items = rows.Text("pref.threadDetails.items");
        return Rows.Live(items, (now, _) =>
        {
            var all = Rust.ThreadDetailsItems(now);
            var (shown, total) = (all.Count(i => i.visible), all.Count);
            var button = (SoftButton)Rows.Wide(Fields.Dropdown(Kit.Text(Texts.Look_DetailsCount.Fill(("shown", shown), ("total", total)), 14, "SettingsStrong"),
                Texts.Look_DetailsName.Fill(("shown", shown), ("total", total))), 160);
            button.Click += (_, _) =>
            {
                var menu = new MenuFlyout();
                foreach (var i in all)
                {
                    var item = new ToggleMenuFlyoutItem { Text = i.label, IsChecked = i.visible };
                    // Written past the row: its label counts again.
                    item.Click += (_, _) => items.Set(Rust.ThreadDetailsToggled(now, i.id));
                    menu.Items.Add(item);
                }
                menu.ShowAt(button);
            };
            return button.Id("fd.settings.threadDetails");
        });
    }

    /// <summary>A small window whose panel slides in at the chosen speed; a click plays it again.</summary>
    private static SoftButton PanelPreview(AppServices services)
    {
        Border Bar(double width, double height, string fill, double opacity = 1) =>
            new() { Width = width, Height = height, CornerRadius = new CornerRadius(height > 4 ? 2 : 1), Background = Tokens.Brush(fill), Opacity = opacity, HorizontalAlignment = HorizontalAlignment.Left };
        var panel = Bar(14, 22, "SettingsKbd");
        var slide = new Microsoft.UI.Xaml.Media.TranslateTransform();
        panel.RenderTransform = slide;
        var lines = Kit.Column(3, [.. Enumerable.Range(0, 4).Select(i => Bar(40 - i * 6, 2, "SettingsMuted", 0.35))]).With(c => c.VerticalAlignment = VerticalAlignment.Center);
        var face = Kit.Line(3, ("10", Bar(10, 22, "SettingsKbd")), ("*", lines), ("14", panel)).With(g => { g.Padding = new Thickness(4); g.Clip = new Microsoft.UI.Xaml.Media.RectangleGeometry { Rect = new(0, 0, 74, 30) }; });
        return new SoftButton { Width = 76, Height = 32, CornerRadius = new CornerRadius(5), Padding = new Thickness(0), Content = face, HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch }
            .Colors(null, "SettingsFill", "SettingsFieldBorder").Named(Texts.Look_PanelsReplay, "fd.settings.panelPreview").Does(() =>
            {
                var ms = Motion.Reduced ? 0 : services.Prefs.Number("pref.appearance.panelAnimationMs");
                slide.X = 20;
                var move = new DoubleAnimation { From = 20, To = 0, BeginTime = TimeSpan.FromMilliseconds(50), Duration = TimeSpan.FromMilliseconds(ms), EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } };
                Storyboard.SetTarget(move, slide);
                Storyboard.SetTargetProperty(move, "X");
                new Storyboard { Children = { move } }.Begin();
            });
    }

    private static Border Typography(AppServices services, Rows rows)
    {
        // Its rows and their names depend on "Separate fonts", whose switch stays in sight.
        var drawn = 0;
        return Rows.Live(rows.Bool(Separate), (separate, _) =>
        {
            var mono = rows.Text(Mono);
            var size = rows.Int(CodeSize, 13);
            var both = new Source<(string, int)>(() => (mono.Get(), size.Get()), _ => { }, (e, act) => { mono.Follow(e, act); size.Follow(e, act); },
                () => mono.Changed!() || size.Changed!(), () => { mono.Reset!(); size.Reset!(); });
            var section = new SettingsSection(Texts.Look_Typography)
            {
                rows.Row(both, separate ? Texts.Look_Code : Texts.Look_Mono, separate ? Texts.Look_CodeDetail : Texts.Look_MonoDetail,
                    Kit.Row(8, new FontPicker(services, rows, Mono, "Cascadia Mono", Texts.Look_MonoFamily), rows.Numbers(CodeSize, 10, 18, Texts.Look_Px, Texts.Look_CodeSize, usual: 13)),
                    separate ? Texts.Look_CodeReset : Texts.Look_MonoReset),
                Rows.Live(both, (_, _) => new Border
                {
                    CornerRadius = new CornerRadius(7), Padding = new Thickness(10), Margin = new Thickness(12, 10, 12, 10), Background = Tokens.Brush("CodeBg"),
                    Child = Kit.Text(Texts.Look_Sample, size.Get(), "Text", mono: true).With(t => t.FontFamily = Families.Of(mono.Get()) ?? Families.Mono).Named(Texts.Look_SampleName, "fd.settings.monoSample"),
                }),
            };
            if (separate)
            {
                section.Add(new SettingsRow(Texts.Look_Prompt, Texts.Look_PromptDetail, Kit.Row(8, new FontPicker(services, rows, "pref.appearance.promptFontFamily", Texts.Look_SameAsMono, Texts.Look_PromptFamily),
                    rows.Numbers("pref.appearance.promptFontSize", 10, 20, Texts.Look_Px, Texts.Look_PromptSize, usual: 14))));
                section.Add(new SettingsRow(Texts.Look_Terminal, Texts.Look_TerminalDetail, Kit.Row(8, new FontPicker(services, rows, "pref.appearance.terminalFontFamily", Texts.Look_SameAsMono, Texts.Look_TerminalFamily),
                    rows.Numbers("pref.appearance.terminalFontSize", 9, 20, Texts.Look_Px, Texts.Look_TerminalSize, usual: 12))));
            }
            section.Add(rows.Switch("pref.appearance.wordWrap", Texts.Look_Wrap, Texts.Look_WrapDetail, Texts.Look_WrapName, Texts.Look_WrapReset));
            // "Font smoothing" of the Mac has no counterpart: WinUI always draws text in shades of gray.
            section.Add(SettingsStackRow.Advanced(drawn++ > 0, rows.Switch(Separate, Texts.Look_Separate, Texts.Look_SeparateDetail)));
            return section;
        });
    }
}

/// <summary>Color scheme: System, Light, Dark, each with a small drawing of the window (SchemePreview). Kept by the daemon.</summary>
public sealed partial class SchemeCards : UserControl
{
    public SchemeCards(AppServices services)
    {
        IsTabStop = false;
        var mode = new Rows(services).Daemon("theme", "system");
        var accents = Rust.SelectedAccents(services.Prefs.State, uniffi.fondation_client_core.SettingPlatform.Desktop);
        void Draw()
        {
            var cards = new CardGrid(200, 11.5, 273);
            foreach (var (id, title, name) in new[] { ("system", Texts.Appearance_System, Texts.Look_FollowSystem), ("light", Texts.Appearance_Light, Texts.Look_UseLight), ("dark", Texts.Appearance_Dark, Texts.Look_UseDark) })
            {
                var on = mode.Get() == id;
                UIElement picture = id == "system"
                    ? new Grid { Children = { Preview(false, accents.light), Preview(true, accents.dark).With(p => p.Clip = new Microsoft.UI.Xaml.Media.RectangleGeometry { Rect = new(126, 0, 130, 138) }) } }
                    : Preview(id == "dark", id == "dark" ? accents.dark : accents.light);
                var well = new Border
                {
                    CornerRadius = new CornerRadius(8), BorderBrush = Tokens.Brush("SettingsThemeCardBorder"), BorderThickness = new Thickness(1),
                    Child = new Viewbox { Child = picture, Stretch = Microsoft.UI.Xaml.Media.Stretch.Uniform },
                }.Decorative();
                cards.Children.Add(ThemePicker.Card(Kit.Column(8, well, Kit.Text(title, 12, on ? "SettingsStrong" : "SettingsMuted", FontWeights.Medium).With(t => t.HorizontalAlignment = HorizontalAlignment.Center)),
                    on, () => { mode.Set(id); Draw(); }).Named(name, "fd.settings.scheme." + id));
            }
            Content = Kit.Column(12, Kit.Text(Texts.Appearance_ColorScheme, 15, "SettingsStrong", FontWeights.SemiBold).Heading(2), cards.Named(Texts.Look_ModeName, SettingsSearch.Anchor(Texts.Appearance_ColorScheme))).Pad(16, 0, 16, 0);
        }
        Draw();
        mode.Follow(this, Draw);
    }

    /// <summary>The window at 255 x 138, with the figures of the Mac.</summary>
    private static Canvas Preview(bool dark, uint accent)
    {
        uint P(uint light, uint night) => dark ? night : light;
        var canvas = new Canvas { Width = 255, Height = 138, Background = Tokens.Fixed(P(0xFCFCFC, 0x0A0A0A)) };
        void Box(double x, double y, double w, double h, double radius, uint fill, double opacity = 1, bool border = false)
        {
            var b = new Border { Width = w, Height = h, CornerRadius = new CornerRadius(radius), Background = Tokens.Fixed(fill, opacity) };
            if (border) { b.BorderBrush = Tokens.Fixed(0x808080, 0.25); b.BorderThickness = new Thickness(1); }
            Canvas.SetLeft(b, x);
            Canvas.SetTop(b, y);
            canvas.Children.Add(b);
        }
        uint surface = P(0xFFFFFF, 0x121212), line = P(0xE4E4E7, 0x27272A);
        Box(0, 0, 56, 138, 0, P(0xFAFAFA, 0x0F0F10));
        Box(55, 0, 1, 138, 0, 0x808080, 0.25);
        Box(7, 11, 41, 11, 6, surface, border: true);
        Box(7, 30, 41, 10, 5, P(0xF4F4F5, 0x27272A));
        Box(7, 44, 41, 10, 5, line, 0.7);
        Box(7, 57, 41, 10, 5, line, 0.5);
        Box(122, 15, 61, 12, 6, line);
        Box(68, 38, 87, 7, 3.5, line);
        Box(68, 52, 66, 7, 3.5, line);
        Box(66, 106, 173, 21, 6, surface, border: true);
        Box(70, 114, 56, 5, 2.5, line);
        Box(223, 110, 12, 12, 6, accent);
        Box(191, 11, 51, 63, 8, surface, border: true);
        foreach (var (c, i) in new uint[] { 0x22C55E, 0x8B5CF6, 0xEAB308 }.Select((c, i) => (c, i)))
        {
            Box(198, 22 + 19 * i, 3, 3, 1.5, c);
            Box(204, 22 + 19 * i, 22, 3, 1.5, line);
        }
        return canvas;
    }
}
