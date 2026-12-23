using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using System.Xml.Linq;
using Fondation.App.Theme;
using Xunit;

namespace Fondation.App.Tests;

/// <summary>Tokens.xaml against the Swift sources it copies: a color changed there fails here.</summary>
public sealed partial class TokensTests
{
    private static string Repo([CallerFilePath] string file = "") => Path.GetFullPath(Path.Combine(Path.GetDirectoryName(file)!, "..", ".."));

    private static readonly Dictionary<string, Dictionary<string, string>> Themes = XDocument
        .Load(Path.Combine(Repo(), "windows/Fondation.App/Theme/Tokens.xaml")).Descendants()
        .Where(e => e.Name.LocalName == "ResourceDictionary" && Key(e) is not null)
        .ToDictionary(e => Key(e)!, e => e.Elements().ToDictionary(b => Key(b)!, b => b.Attribute("Color")!.Value));

    private static string? Key(XElement e) => e.Attributes().FirstOrDefault(a => a.Name.LocalName == "Key")?.Value;

    [GeneratedRegex(@"static func (\w+)\(_ s: ColorScheme\) -> Color \{.*?\(?s == \.dark \? (?:FStyle\.)?hex\(0x([0-9A-F]{6})\) : (?:FStyle\.)?hex\(0x([0-9A-F]{6})\)\)? \}")]
    private static partial Regex Pair();

    [GeneratedRegex(@"static let (\w+) = hex\(0x([0-9A-F]{6})\)")]
    private static partial Regex Single();

    private static string Swift(string path) => File.ReadAllText(Path.Combine(Repo(), "apple", path));

    [Fact]
    public void Every_theme_has_the_same_tokens()
    {
        Assert.Equal(["Default", "HighContrast", "Light"], Themes.Keys.Order());
        Assert.Equal(Themes["Default"].Keys, Themes["Light"].Keys);
        Assert.Equal(Themes["Default"].Keys, Themes["HighContrast"].Keys);
    }

    [Theory]
    [InlineData("Packages/FondationKit/Sources/FondationKit/FStyle.swift", "", 18)]
    [InlineData("Apps/FondationMac/Sources/SettingsComponents.swift", "Settings", 5)]
    public void Colors_are_those_of_the_swift_sources(string file, string prefix, int atLeast)
    {
        // Names that differ, and values this app does not use.
        var names = new Dictionary<string, string> { ["sidebarOpaque"] = "Sidebar" };
        var compared = 0;
        foreach (Match m in Pair().Matches(Swift(file)))
        {
            var name = names.GetValueOrDefault(m.Groups[1].Value, char.ToUpperInvariant(m.Groups[1].Value[0]) + m.Groups[1].Value[1..]);
            if (!Themes["Default"].TryGetValue($"{prefix}{name}Brush", out var dark)) continue;
            Assert.Equal(("#FF" + m.Groups[2].Value, "#FF" + m.Groups[3].Value, name), (dark, Themes["Light"][$"{prefix}{name}Brush"], name));
            compared++;
        }
        Assert.True(compared >= atLeast, $"only {compared} colors found in {file}: did its form change?");
    }

    [Fact]
    public void Colors_that_are_the_same_in_both_modes_are_those_of_the_swift_sources()
    {
        var swift = Single().Matches(Swift("Packages/FondationKit/Sources/FondationKit/FStyle.swift"))
            .ToDictionary(m => m.Groups[1].Value, m => "#FF" + m.Groups[2].Value);
        foreach (var name in new[] { "claude", "working", "done", "added", "removed", "stop" })
        {
            var key = char.ToUpperInvariant(name[0]) + name[1..] + "Brush";
            Assert.Equal((swift[name], swift[name]), (Themes["Default"][key], Themes["Light"][key]));
        }
        var status = Swift("Packages/FondationKit/Sources/FondationWidgetCore/FStatus.swift");
        Assert.Contains("needsYouHexLight: UInt32 = 0x" + Themes["Light"]["NeedsYouBrush"][3..], status);
        Assert.Contains("needsYouHexDark: UInt32 = 0x" + Themes["Default"]["NeedsYouBrush"][3..], status);
    }

    [Fact]
    public void The_accents_are_those_of_the_swift_sources_and_the_default_one_is_in_the_file()
    {
        var swift = Swift("Packages/FondationKit/Sources/FondationKit/AccentPalette.swift");
        foreach (var p in AccentPalette.All)
        {
            Assert.Contains($"AccentPalette(id: \"{p.Id}\", name: \"{p.Name}\", light: 0x{p.Light:X6}, dark: 0x{p.Dark:X6})", swift);
        }
        foreach (var (theme, dark) in new[] { ("Default", true), ("Light", false) })
        {
            var t = AccentTokens.Of(AccentPalette.Default, dark);
            foreach (var (name, value) in new[]
            {
                ("Accent", t.Accent), ("OnAccent", t.OnAccent), ("AccentSoft", t.AccentSoft), ("SelectedRow", t.SelectedRow), ("Bubble", t.Bubble),
            })
            {
                Assert.Equal((name, $"#FF{value:X6}"), (name, Themes[theme][name + "Brush"]));
            }
        }
    }
}
