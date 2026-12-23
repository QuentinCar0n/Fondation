using Fondation.App.Settings;
using Fondation.App.Theme;
using Xunit;

namespace Fondation.App.Tests;

public sealed class SettingsAndThemeTests : IDisposable
{
    private readonly TempFolder temp = new();

    public void Dispose() => temp.Dispose();

    [Fact]
    public void Settings_come_back_and_a_broken_file_gives_the_defaults()
    {
        var file = temp.File("a/settings.json");
        var place = new WindowPlace(-10, 20, 1200, 800, true);
        new SettingsStore(file, _ => { }).Update(s => s with { Theme = ThemeMode.Dark, Window = place, SidebarWidth = 9999 });
        var read = new SettingsStore(file, _ => { }).Current;
        Assert.Equal((ThemeMode.Dark, place, AppSettings.MaxSidebar), (read.Theme, read.Window, read.SidebarWidth));
        File.WriteAllText(file, "{ not json");
        var log = "";
        Assert.Equal(ThemeMode.System, new SettingsStore(file, m => log = m).Current.Theme);
        Assert.Contains("defaults", log);
    }

    private static readonly ScreenArea[] Screens = [new(0, 0, 1920, 1040), new(1920, 0, 1280, 984)];

    [Fact]
    public void The_window_comes_back_where_it_was_and_never_off_screen()
    {
        ScreenArea At(WindowPlace? w, double scale = 1) => WindowPlacement.Restore(w, Screens, scale);
        Assert.Equal(new ScreenArea(2000, 50, 1120, 700), At(new(2000, 50, 1120, 700, false)));
        // Larger than its display, and out of it by the right.
        Assert.Equal(new ScreenArea(1920, 0, 1280, 984), At(new(2400, 100, 1700, 1000, false)));
        // The display it was on is gone: the default, centered.
        Assert.Equal(new ScreenArea(96, 52, 1728, 936), At(new(5000, 0, 1200, 800, false)));
        Assert.Equal(new ScreenArea(96, 52, 1728, 936), At(null, 2));
    }

    [Fact]
    public void Accent_tokens_are_the_ones_of_the_apple_apps()
    {
        // AccentMath.swift by hand: 2E2E30 to 8EA5FD at 14 %, EAEAEB to 4353D6 at 10 %.
        var dark = AccentTokens.Of(AccentPalette.Default, true);
        Assert.Equal((0x8EA5FDu, 0x3B3F4Du), (dark.Accent, dark.SelectedRow));
        Assert.Equal(0xD9DBE9u, AccentTokens.Of(AccentPalette.Default, false).SelectedRow);
        foreach (var p in AccentPalette.All)
        {
            foreach (var isDark in new[] { true, false })
            {
                var t = AccentTokens.Of(p, isDark);
                Assert.True(AccentMath.Contrast(t.Accent, t.OnAccent) >= 4.5, $"{p.Id} dark={isDark}");
            }
        }
        Assert.Same(AccentPalette.Default, AccentPalette.Resolve("custom:x"));
    }

    [Theory]
    [InlineData("FondationMac", ProjectGlyph.Desktop)]
    [InlineData("my-api", ProjectGlyph.Server)]
    [InlineData("web-shop", ProjectGlyph.Globe)]
    [InlineData("maison", null)]
    public void Project_icons_follow_the_words_of_the_name(string name, ProjectGlyph? glyph)
    {
        var icon = ProjectIconStyle.Of(name);
        if (glyph is { } g) Assert.Equal(g, icon.Glyph); else Assert.True((int)icon.Glyph < 16);
        Assert.Equal(icon, ProjectIconStyle.Of(name.ToUpperInvariant()) with { Glyph = icon.Glyph });
    }
}
