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
        new SettingsStore(file, _ => { }).Update(s => s with { DaemonPort = 7, Window = place });
        var read = new SettingsStore(file, _ => { }).Current;
        Assert.Equal((7, place), (read.DaemonPort, read.Window));
        File.WriteAllText(file, "{ not json");
        var log = "";
        Assert.Null(new SettingsStore(file, m => log = m).Current.Window);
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
