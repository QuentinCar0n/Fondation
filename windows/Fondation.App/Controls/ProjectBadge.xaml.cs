using Fondation.App.ChatViews;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace Fondation.App.Controls;

/// <summary>
/// The icon of a project: the one a person chose, else the one it brings, else a generated one (ProjectBadge,
/// GeneratedProjectIcon); the dotted square without a project.
/// </summary>
public sealed partial class ProjectBadge : UserControl
{
    public static readonly DependencyProperty ProjectNameProperty = DependencyProperty.Register(
        nameof(ProjectName), typeof(string), typeof(ProjectBadge), new PropertyMetadata("", (d, _) => ((ProjectBadge)d).Draw()));
    public static readonly DependencyProperty HasProjectProperty = DependencyProperty.Register(
        nameof(HasProject), typeof(bool), typeof(ProjectBadge), new PropertyMetadata(true, (d, _) => ((ProjectBadge)d).Draw()));
    public static readonly DependencyProperty SizeProperty = DependencyProperty.Register(
        nameof(Size), typeof(double), typeof(ProjectBadge), new PropertyMetadata(14.0, (d, _) => ((ProjectBadge)d).Draw()));

    private string chosen = "";
    private double chosenSize;

    public ProjectBadge()
    {
        InitializeComponent();
        this.While(() => { if (ProjectIcons.Shared is { } icons) { icons.Changed += Draw; Draw(); } }, () => { if (ProjectIcons.Shared is { } icons) icons.Changed -= Draw; });
        Draw();
    }

    public string ProjectName { get => (string)GetValue(ProjectNameProperty); set => SetValue(ProjectNameProperty, value); }
    public bool HasProject { get => (bool)GetValue(HasProjectProperty); set => SetValue(HasProjectProperty, value); }
    public double Size { get => (double)GetValue(SizeProperty); set => SetValue(SizeProperty, value); }

    private void Draw()
    {
        Width = Height = Size;
        var icons = HasProject && ProjectName.Length > 0 ? ProjectIcons.Shared : null;
        var choice = icons?.ChoiceOf(ProjectName) ?? "";
        if (choice != chosen || Size != chosenSize) (Chosen.Content, chosen, chosenSize) = (choice.Length == 0 ? null : ProjectIcons.Glyph(Rust.ProjectIconChoice(choice), Size), choice, Size);
        var picture = Chosen.Content is null ? icons?.ImageOf(ProjectName) : null;
        Chosen.Shown(Chosen.Content is not null);
        Picture.Shown(picture is not null);
        if (picture is not null)
        {
            Picture.CornerRadius = new CornerRadius(Size * 0.22);
            if ((Picture.Background as ImageBrush)?.ImageSource != picture) Picture.Background = new ImageBrush { ImageSource = picture, Stretch = Stretch.Uniform };
        }
        Tile.Shown(HasProject && Chosen.Content is null && picture is null);
        Dashed.Visibility = HasProject ? Visibility.Collapsed : Visibility.Visible;
        Dashed.Margin = new Thickness(Size * 0.08);
        Dashed.RadiusX = Dashed.RadiusY = Size * 0.2;
        if (Tile.Visibility == Visibility.Collapsed) return;
        var style = ProjectIconStyle.Of(ProjectName);
        Tile.CornerRadius = new CornerRadius(Size * 0.24);
        Tile.Background = new LinearGradientBrush
        {
            StartPoint = new Point(0, 0),
            EndPoint = new Point(1, 1),
            GradientStops =
            {
                new GradientStop { Color = Tokens.Rgb(style.Top | 0xFF000000), Offset = 0 },
                new GradientStop { Color = Tokens.Rgb(style.Bottom | 0xFF000000), Offset = 1 },
            },
        };
        Glyph.Symbol = RoleIcon.SymbolOf(style.Glyph);
        // The icons have a margin in their box: 0.62 of the tile draws the 0.54 of the Mac.
        Glyph.FontSize = Size * 0.62;
    }
}
