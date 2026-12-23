using Fondation.App.Theme;
using FluentIcons.Common;
using Microsoft.UI.Xaml;

namespace Fondation.App.Controls;

/// <summary>
/// The icons of the app, named by what they are for. A view never names a glyph: it asks for a role,
/// and the Fluent System Icon of that role is chosen here.
/// </summary>
public enum AppIcon
{
    None,
    ToggleSidebar, ToggleRightPanel, GoBack, GoForward,
    Search, Clear, NewChat, Settings, Add, CloseTab,
    FolderOpen, FolderClosed, ShowMore, ShowLess,
    StatusFailed, StatusDone, NoProject,
    SettingsGeneral, SettingsAppearance, SettingsAbout,
    SurfaceDetails,
}

/// <summary>A Fluent System Icon by role: <c>&lt;controls:RoleIcon Role="Search" FontSize="16" /&gt;</c>.</summary>
public sealed partial class RoleIcon : FluentIcons.WinUI.SymbolIcon
{
    public static readonly DependencyProperty RoleProperty = DependencyProperty.Register(
        nameof(Role), typeof(AppIcon), typeof(RoleIcon), new PropertyMetadata(AppIcon.None, (d, e) => ((RoleIcon)d).Symbol = SymbolOf((AppIcon)e.NewValue)));

    public AppIcon Role
    {
        get => (AppIcon)GetValue(RoleProperty);
        set => SetValue(RoleProperty, value);
    }

    private static Symbol SymbolOf(AppIcon role) => role switch
    {
        AppIcon.ToggleSidebar => Symbol.PanelLeft,
        AppIcon.ToggleRightPanel => Symbol.PanelRight,
        AppIcon.GoBack => Symbol.ArrowLeft,
        AppIcon.GoForward => Symbol.ArrowRight,
        AppIcon.Search => Symbol.Search,
        AppIcon.Clear or AppIcon.CloseTab => Symbol.Dismiss,
        AppIcon.NewChat => Symbol.Compose,
        AppIcon.Settings or AppIcon.SettingsGeneral => Symbol.Settings,
        AppIcon.Add => Symbol.Add,
        AppIcon.FolderOpen or AppIcon.ShowMore => Symbol.ChevronDown,
        AppIcon.FolderClosed => Symbol.ChevronRight,
        AppIcon.ShowLess => Symbol.ChevronUp,
        AppIcon.StatusFailed => Symbol.Warning,
        AppIcon.StatusDone => Symbol.CheckmarkCircle,
        AppIcon.SettingsAppearance => Symbol.PaintBrush,
        AppIcon.SettingsAbout or AppIcon.SurfaceDetails => Symbol.Info,
        _ => Symbol.Circle,
    };

    /// <summary>The symbol drawn in the generated icon of a project.</summary>
    internal static Symbol SymbolOf(ProjectGlyph glyph) => glyph switch
    {
        ProjectGlyph.Cube => Symbol.Cube,
        ProjectGlyph.Box => Symbol.Box,
        ProjectGlyph.Bolt => Symbol.Flash,
        ProjectGlyph.Leaf => Symbol.LeafOne,
        ProjectGlyph.Star => Symbol.Star,
        ProjectGlyph.Flame => Symbol.Fire,
        ProjectGlyph.Hexagon => Symbol.Hexagon,
        ProjectGlyph.Diamond => Symbol.Diamond,
        ProjectGlyph.Atom => Symbol.Molecule,
        ProjectGlyph.Puzzle => Symbol.PuzzlePiece,
        ProjectGlyph.Plane => Symbol.Send,
        ProjectGlyph.Mountain => Symbol.MountainTrail,
        ProjectGlyph.Drop => Symbol.Drop,
        ProjectGlyph.Moon => Symbol.WeatherMoon,
        ProjectGlyph.Seal => Symbol.Certificate,
        ProjectGlyph.Phone => Symbol.Phone,
        ProjectGlyph.Desktop => Symbol.Desktop,
        ProjectGlyph.Globe => Symbol.Globe,
        ProjectGlyph.Server => Symbol.Server,
        ProjectGlyph.Heart => Symbol.Heart,
        ProjectGlyph.Book => Symbol.BookOpen,
        ProjectGlyph.Game => Symbol.Games,
        ProjectGlyph.Database => Symbol.Database,
        ProjectGlyph.Sparkle => Symbol.Sparkle,
        ProjectGlyph.Terminal => Symbol.WindowConsole,
        ProjectGlyph.Palette => Symbol.Color,
        ProjectGlyph.Home => Symbol.Home,
        ProjectGlyph.Music => Symbol.MusicNote2,
        ProjectGlyph.Camera => Symbol.Camera,
        ProjectGlyph.Chat => Symbol.Chat,
        ProjectGlyph.Flask => Symbol.Beaker,
        ProjectGlyph.Cloud => Symbol.Cloud,
        ProjectGlyph.Card => Symbol.Payment,
        ProjectGlyph.Lock => Symbol.LockClosed,
        ProjectGlyph.Layers => Symbol.Layer,
        _ => Symbol.Circle,
    };
}
