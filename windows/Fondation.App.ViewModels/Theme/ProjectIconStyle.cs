using System.Text;

namespace Fondation.App.Theme;

/// <summary>What the generated icon of a project draws; the app maps each to a Fluent icon.</summary>
public enum ProjectGlyph
{
    Cube, Box, Bolt, Leaf, Star, Flame, Hexagon, Diamond, Atom, Puzzle, Plane, Mountain, Drop, Moon, Seal, Circles,
    Phone, Desktop, Globe, Server, Heart, Book, Game, Database, Sparkle, Terminal, Palette, Home, Music, Camera,
    Chat, Flask, Cloud, Card, Lock, Layers,
}

/// <summary>
/// The generated icon of a project (ProjectIcons.swift): the same colors and the same choice of
/// symbol for a name on every device.
/// </summary>
public sealed record ProjectIconStyle(uint Top, uint Bottom, ProjectGlyph Glyph)
{
    private static readonly (uint, uint)[] Gradients =
    [
        (0x6366F1, 0x4338CA), (0x3B82F6, 0x1D4ED8), (0x0EA5E9, 0x0369A1), (0x06B6D4, 0x0E7490),
        (0x14B8A6, 0x0F766E), (0x10B981, 0x047857), (0x22C55E, 0x15803D), (0xF59E0B, 0xB45309),
        (0xF97316, 0xC2410C), (0xEF4444, 0xB91C1C), (0xF43F5E, 0xBE123C), (0xEC4899, 0xBE185D),
        (0xD946EF, 0xA21CAF), (0xA855F7, 0x7E22CE), (0x8B5CF6, 0x6D28D9), (0x64748B, 0x334155),
    ];

    /// <summary>Words of a name to a symbol: short ones match whole, the others as a prefix.</summary>
    private static readonly (string Words, ProjectGlyph Glyph)[] Keywords =
    [
        ("ios iphone mobile ipad", ProjectGlyph.Phone), ("mac macos desktop", ProjectGlyph.Desktop),
        ("web site www frontend landing", ProjectGlyph.Globe), ("api server backend daemon service", ProjectGlyph.Server),
        ("health fit wellness medical care", ProjectGlyph.Heart), ("doc docs note notes wiki blog book", ProjectGlyph.Book),
        ("game games play", ProjectGlyph.Game), ("data db sql database analytics", ProjectGlyph.Database),
        ("ai ml agent llm bot gpt model", ProjectGlyph.Sparkle), ("cli shell term terminal script scripts", ProjectGlyph.Terminal),
        ("design ui ux art theme", ProjectGlyph.Palette), ("house home drive map maps geo", ProjectGlyph.Home),
        ("music audio sound voice podcast", ProjectGlyph.Music), ("photo image camera video media", ProjectGlyph.Camera),
        ("chat message messages mail inbox", ProjectGlyph.Chat), ("test tests lab labs experiment", ProjectGlyph.Flask),
        ("infra cloud deploy ops devops k8s", ProjectGlyph.Cloud),
        ("finance pay money bank billing shop store", ProjectGlyph.Card),
        ("auth security pass vault secret lock", ProjectGlyph.Lock),
        ("os kernel system core fondation foundation", ProjectGlyph.Layers),
    ];

    public static ProjectIconStyle Of(string name)
    {
        var h = Mix(Fnv1a(name.ToLowerInvariant()));
        var (top, bottom) = Gradients[h % (ulong)Gradients.Length];
        // The 16 symbols of a name without a known word are the first ones of the enum, in order.
        return new ProjectIconStyle(top, bottom, Keyword(name) ?? (ProjectGlyph)((h >> 32) % 16));
    }

    private static ulong Fnv1a(string s)
    {
        var h = 0xcbf29ce484222325UL;
        foreach (var b in Encoding.UTF8.GetBytes(s)) h = unchecked((h ^ b) * 0x100000001B3UL);
        return h;
    }

    private static ulong Mix(ulong x)
    {
        unchecked
        {
            var z = x + 0x9E3779B97F4A7C15UL;
            z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL;
            z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL;
            return z ^ (z >> 31);
        }
    }

    private static ProjectGlyph? Keyword(string name)
    {
        var words = Words(name);
        foreach (var (keys, glyph) in Keywords)
        {
            foreach (var k in keys.Split(' '))
            {
                if (words.Any(w => k.Length <= 3 ? w == k : w.StartsWith(k, StringComparison.Ordinal))) return glyph;
            }
        }
        return null;
    }

    /// <summary>Cuts joined words too: "FondationMac" is fondation, mac.</summary>
    private static List<string> Words(string name)
    {
        var words = new List<string>();
        var word = new StringBuilder();
        var previousLower = false;
        void End() { if (word.Length > 0) words.Add(word.ToString().ToLowerInvariant()); word.Clear(); }
        foreach (var c in name)
        {
            if (!char.IsLetterOrDigit(c)) { End(); previousLower = false; continue; }
            if (char.IsUpper(c) && previousLower) End();
            word.Append(c);
            previousLower = char.IsLower(c);
        }
        End();
        return words;
    }
}
