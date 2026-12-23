using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace Fondation.App.Controls;

/// <summary>The generated icon of a project (GeneratedProjectIcon), or the dotted square without one.</summary>
public sealed partial class ProjectBadge : UserControl
{
    public static readonly DependencyProperty ProjectNameProperty = DependencyProperty.Register(
        nameof(ProjectName), typeof(string), typeof(ProjectBadge), new PropertyMetadata("", (d, _) => ((ProjectBadge)d).Draw()));
    public static readonly DependencyProperty HasProjectProperty = DependencyProperty.Register(
        nameof(HasProject), typeof(bool), typeof(ProjectBadge), new PropertyMetadata(true, (d, _) => ((ProjectBadge)d).Draw()));
    public static readonly DependencyProperty SizeProperty = DependencyProperty.Register(
        nameof(Size), typeof(double), typeof(ProjectBadge), new PropertyMetadata(14.0, (d, _) => ((ProjectBadge)d).Draw()));

    public ProjectBadge()
    {
        InitializeComponent();
        Draw();
    }

    public string ProjectName { get => (string)GetValue(ProjectNameProperty); set => SetValue(ProjectNameProperty, value); }
    public bool HasProject { get => (bool)GetValue(HasProjectProperty); set => SetValue(HasProjectProperty, value); }
    public double Size { get => (double)GetValue(SizeProperty); set => SetValue(SizeProperty, value); }

    private void Draw()
    {
        Width = Height = Size;
        Tile.Visibility = HasProject ? Visibility.Visible : Visibility.Collapsed;
        Dashed.Visibility = HasProject ? Visibility.Collapsed : Visibility.Visible;
        Dashed.Margin = new Thickness(Size * 0.08);
        Dashed.RadiusX = Dashed.RadiusY = Size * 0.2;
        if (!HasProject) return;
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
