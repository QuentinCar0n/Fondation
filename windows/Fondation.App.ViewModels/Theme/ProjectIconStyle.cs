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
/// symbol for a name on every device, by the core.
/// </summary>
public sealed record ProjectIconStyle(uint Top, uint Bottom, ProjectGlyph Glyph)
{
    public static ProjectIconStyle Of(string name)
    {
        var style = Rust.ProjectIconStyle(name);
        return new ProjectIconStyle(style.top, style.bottom, GlyphOf(style.symbol));
    }

    /// <summary>The symbols of the Mac, by their names.</summary>
    private static ProjectGlyph GlyphOf(string symbol) => symbol switch
    {
        "shippingbox.fill" => ProjectGlyph.Box,
        "bolt.fill" => ProjectGlyph.Bolt,
        "leaf.fill" => ProjectGlyph.Leaf,
        "star.fill" => ProjectGlyph.Star,
        "flame.fill" => ProjectGlyph.Flame,
        "hexagon.fill" => ProjectGlyph.Hexagon,
        "diamond.fill" => ProjectGlyph.Diamond,
        "atom" => ProjectGlyph.Atom,
        "puzzlepiece.fill" => ProjectGlyph.Puzzle,
        "paperplane.fill" => ProjectGlyph.Plane,
        "mountain.2.fill" => ProjectGlyph.Mountain,
        "drop.fill" => ProjectGlyph.Drop,
        "moon.stars.fill" => ProjectGlyph.Moon,
        "seal.fill" => ProjectGlyph.Seal,
        "circle.hexagongrid.fill" => ProjectGlyph.Circles,
        "iphone" => ProjectGlyph.Phone,
        "macwindow" => ProjectGlyph.Desktop,
        "globe" => ProjectGlyph.Globe,
        "server.rack" => ProjectGlyph.Server,
        "heart.fill" => ProjectGlyph.Heart,
        "book.closed.fill" => ProjectGlyph.Book,
        "gamecontroller.fill" => ProjectGlyph.Game,
        "cylinder.split.1x2.fill" => ProjectGlyph.Database,
        "sparkles" => ProjectGlyph.Sparkle,
        "terminal.fill" => ProjectGlyph.Terminal,
        "paintpalette.fill" => ProjectGlyph.Palette,
        "house.fill" => ProjectGlyph.Home,
        "music.note" => ProjectGlyph.Music,
        "camera.fill" => ProjectGlyph.Camera,
        "bubble.left.fill" => ProjectGlyph.Chat,
        "flask.fill" => ProjectGlyph.Flask,
        "cloud.fill" => ProjectGlyph.Cloud,
        "creditcard.fill" => ProjectGlyph.Card,
        "lock.fill" => ProjectGlyph.Lock,
        "square.stack.3d.up.fill" => ProjectGlyph.Layers,
        _ => ProjectGlyph.Cube,
    };
}
