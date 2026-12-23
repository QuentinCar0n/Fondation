using System.Runtime.CompilerServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Xml.Linq;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>
/// The tokens against the Swift sources they copy, and Tokens.xaml against the tokens: a color changed
/// there fails here. <c>FONDATION_UPDATE_TOKENS=1</c> writes Tokens.xaml.
/// </summary>
public sealed partial class TokensTests
{
    private static string Repo([CallerFilePath] string file = "") => Path.GetFullPath(Path.Combine(Path.GetDirectoryName(file)!, "..", ".."));

    private static readonly IReadOnlyDictionary<string, uint> Dark = TokenTable.Default(true), Light = TokenTable.Default(false);

    // One function of FStyle or SettingsColors: name, dark, light; a themed value may come first.
    [GeneratedRegex(@"static func (\w+)\(_ s: ColorScheme\) -> Color \{.*?\(?s == \.dark \? (?:FStyle\.)?hex\(0x([0-9A-F]{6})\) : (?:FStyle\.)?hex\(0x([0-9A-F]{6})\)\)? \}")]
    private static partial Regex Pair();

    [GeneratedRegex(@"static func (\w+)\(_ s: ColorScheme\) -> Color \{ strong\(s\)\.opacity\(s == \.dark \? ([0-9.]+) : ([0-9.]+)\) \}")]
    private static partial Regex Veil();

    [GeneratedRegex(@"static let (\w+) = hex\(0x([0-9A-F]{6})\)")]
    private static partial Regex Single();

    private static string Swift(string path) => File.ReadAllText(Path.Combine(Repo(), "apple", path));

    private static string Name(string swift) => char.ToUpperInvariant(swift[0]) + swift[1..];

    private static string Hex(uint c) => $"#{c:X8}";

    [Theory]
    [InlineData("Packages/FondationKit/Sources/FondationKit/FStyle.swift", "", 20)]
    [InlineData("Apps/FondationMac/Sources/SettingsComponents.swift", "Settings", 7)]
    public void Colors_are_those_of_the_swift_sources(string file, string prefix, int atLeast)
    {
        var compared = 0;
        foreach (Match m in Pair().Matches(Swift(file)))
        {
            var name = m.Groups[1].Value == "sidebarOpaque" ? "Sidebar" : prefix + Name(m.Groups[1].Value);
            Assert.True(Dark.ContainsKey(name), $"no token {name}");
            Assert.Equal(("#FF" + m.Groups[2].Value, "#FF" + m.Groups[3].Value, name), (Hex(Dark[name]), Hex(Light[name]), name));
            compared++;
        }
        Assert.True(compared >= atLeast, $"only {compared} colors found in {file}: did its form change?");
    }

    [Fact]
    public void The_veils_of_the_settings_are_those_of_the_swift_sources()
    {
        // Names of the same veil: divider is rowDivider.
        var compared = 0;
        foreach (Match m in Veil().Matches(Swift("Apps/FondationMac/Sources/SettingsComponents.swift")))
        {
            var name = "Settings" + Name(m.Groups[1].Value);
            var dark = double.Parse(m.Groups[2].Value, System.Globalization.CultureInfo.InvariantCulture);
            var light = double.Parse(m.Groups[3].Value, System.Globalization.CultureInfo.InvariantCulture);
            Assert.Equal((name, Hex(TokenTable.Alpha(0xECECEC, dark))), (name, Hex(Dark[name])));
            Assert.Equal((name, Hex(TokenTable.Alpha(0x1A1A1A, light))), (name, Hex(Light[name])));
            compared++;
        }
        Assert.True(compared >= 13, $"only {compared} veils found");
    }

    [Fact]
    public void Colors_that_are_the_same_in_both_modes_are_those_of_the_swift_sources()
    {
        var swift = Single().Matches(Swift("Packages/FondationKit/Sources/FondationKit/FStyle.swift"))
            .ToDictionary(m => m.Groups[1].Value, m => "#FF" + m.Groups[2].Value);
        foreach (var name in new[] { "claude", "working", "done", "added", "removed", "stop", "cardDivider" })
        {
            Assert.Equal((swift[name], swift[name]), (Hex(Dark[Name(name)]), Hex(Light[Name(name)])));
        }
        Assert.Equal(swift["surfaceDark"], Hex(Dark["Popover"]));
        var status = Swift("Packages/FondationKit/Sources/FondationWidgetCore/FStatus.swift");
        Assert.Contains($"needsYouHexLight: UInt32 = 0x{Light["NeedsYou"] & 0xFFFFFF:X6}", status);
        Assert.Contains($"needsYouHexDark: UInt32 = 0x{Dark["NeedsYou"] & 0xFFFFFF:X6}", status);
    }

    [Theory]
    [InlineData("claude", false, true, "Canvas", 0xFF262624u)]
    [InlineData("claude", false, false, "Canvas", 0xFFFAF9F5u)]
    [InlineData("claude", false, true, "Accent", 0xFFD97757u)]
    [InlineData("claude", false, true, "OnAccent", 0xFF0E0E10u)]
    [InlineData("claude", false, true, "SettingsWindow", 0xFF262624u)]
    [InlineData("claude", false, true, "SettingsSwitchOn", 0xFFD97757u)]
    [InlineData("codex", false, true, "Send", 0xFFFFFFFFu)]
    [InlineData("codex", false, true, "OnSend", 0xFF0D0D0Du)]
    [InlineData("codex", true, true, "Accent", 0xFF10A37Fu)]
    [InlineData("codex", true, false, "Send", 0xFF10A37Fu)]
    public void A_theme_gives_its_own_palette(string theme, bool green, bool dark, string token, uint expected)
    {
        using var folder = new TempFolder();
        using var prefs = new Prefs(folder.Path, _ => { });
        Assert.True(prefs.Set("fondation.theme", theme));
        Assert.True(prefs.Set("fondation.theme.codexAccent", green));
        Assert.Equal(Hex(expected), Hex(TokenTable.Of(prefs, dark)[token]));
    }

    [Fact]
    public void An_accent_can_differ_by_mode_and_be_made_by_the_user()
    {
        using var folder = new TempFolder();
        using var prefs = new Prefs(folder.Path, _ => { });
        prefs.Set("pref.appearance.theme", "rose");
        prefs.Set("pref.appearance.themeDark", "tide");
        Assert.Equal("#FFBE2357", Hex(TokenTable.Of(prefs, false)["Accent"]));
        Assert.Equal("#FF67C4F2", Hex(TokenTable.Of(prefs, true)["Accent"]));
        prefs.Set("pref.appearance.customThemes", """[{"name":"Rosewood","accent":6111974}]""");
        prefs.Set("pref.appearance.themeDark", "custom:Rosewood");
        Assert.Equal("#FF5D42E6", Hex(TokenTable.Of(prefs, true)["Accent"]));
    }

    [Fact]
    public void Tokens_xaml_holds_the_default_theme()
    {
        var file = Path.Combine(Repo(), "windows/Fondation.App/Theme/Tokens.xaml");
        var wanted = Write();
        if (Environment.GetEnvironmentVariable("FONDATION_UPDATE_TOKENS") == "1") File.WriteAllText(file, wanted);
        var found = XDocument.Parse(File.ReadAllText(file)).ToString();
        Assert.True(XDocument.Parse(wanted).ToString() == found, "Tokens.xaml is not the one of TokenTable: run the tests with FONDATION_UPDATE_TOKENS=1");
    }

    private static string Write()
    {
        var x = new StringBuilder("""
            <!-- Written by TokensTests from TokenTable.cs: change that file, not this one. "Default" is dark. -->
            <ResourceDictionary
                xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml">
              <ResourceDictionary.ThemeDictionaries>

            """.ReplaceLineEndings("\n"));
        void Theme(string key, Func<string, string> color)
        {
            x.Append($"    <ResourceDictionary x:Key=\"{key}\">\n");
            foreach (var name in Dark.Keys) x.Append($"      <SolidColorBrush x:Key=\"{name}Brush\" Color=\"{color(name)}\" />\n");
            x.Append("    </ResourceDictionary>\n");
        }
        Theme("Default", n => Hex(Dark[n]));
        Theme("Light", n => Hex(Light[n]));
        Theme("HighContrast", n => TokenTable.HighContrast(n) is "Clear" ? "Transparent" : $"{{ThemeResource SystemColor{TokenTable.HighContrast(n)}Color}}");
        return x.Append("  </ResourceDictionary.ThemeDictionaries>\n</ResourceDictionary>\n").ToString();
    }
}
