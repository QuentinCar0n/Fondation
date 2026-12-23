using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using uniffi.fondation_client_core;

namespace Fondation.App.Composer;

/// <summary>
/// The logo of a provider (ProviderLogo, ProviderBrandMark), with the badge of the account at its corner when the
/// user gave it a color. The paths are those of the official files, copied from ProviderBrand.swift.
/// </summary>
public sealed partial class ProviderMark : UserControl
{
    private static readonly VectorDrawing OpenCode = new(320, 96, [new("M320 224V352H192V224H320Z", 0.35), new("M384 416H128V96H384V416ZM320 160H192V352H320V160Z", EvenOdd: true)]);
    private static readonly VectorDrawing Gemini = new(28, 0, [new("M14 28C14 26.0633 13.6267 24.2433 12.88 22.54C12.1567 20.8367 11.165 19.355 9.905 18.095C8.645 16.835 7.16333 15.8433 5.46 15.12C3.75667 14.3733 1.93667 14 0 14C1.93667 14 3.75667 13.6383 5.46 12.915C7.16333 12.1683 8.645 11.165 9.905 9.905C11.165 8.645 12.1567 7.16333 12.88 5.46C13.6267 3.75667 14 1.93667 14 0C14 1.93667 14.3617 3.75667 15.085 5.46C15.8317 7.16333 16.835 8.645 18.095 9.905C19.355 11.165 20.8367 12.1683 22.54 12.915C24.2433 13.6383 26.0633 14 28 14C26.0633 14 24.2433 14.3733 22.54 15.12C20.8367 15.8433 19.355 16.835 18.095 18.095C16.835 19.355 15.8317 20.8367 15.085 22.54C14.3617 24.2433 14 26.0633 14 28Z")]);
    private static readonly VectorDrawing Kiro = new(1200, 0,
        [new("M260 0H940A260 260 0 0 1 1200 260V940A260 260 0 0 1 940 1200H260A260 260 0 0 1 0 940V260A260 260 0 0 1 260 0Z", Color: 0x9046FF), new("M398.554 818.914C316.315 1001.03 491.477 1046.74 620.672 940.156C658.687 1059.66 801.052 970.473 852.234 877.795C964.787 673.567 919.318 465.357 907.64 422.374C827.637 129.443 427.623 128.946 358.8 423.865C342.651 475.544 342.402 534.18 333.458 595.051C328.986 625.86 325.507 645.488 313.83 677.785C306.873 696.424 297.68 712.819 282.773 740.645C259.915 783.881 269.604 867.113 387.87 823.883L399.051 818.914H398.554Z", Color: 0xFFFFFF), new("M636.123 549.353C603.328 549.353 598.359 510.097 598.359 486.742C598.359 465.623 602.086 448.977 609.293 438.293C615.504 428.852 624.697 424.131 636.123 424.131C647.555 424.131 657.492 428.852 664.447 438.541C672.398 449.474 676.623 466.12 676.623 486.742C676.623 525.998 661.471 549.353 636.375 549.353H636.123Z M771.24 549.353C738.445 549.353 733.477 510.097 733.477 486.742C733.477 465.623 737.203 448.977 744.41 438.293C750.621 428.852 759.814 424.131 771.24 424.131C782.672 424.131 792.609 428.852 799.564 438.541C807.516 449.474 811.74 466.12 811.74 486.742C811.74 525.998 796.588 549.353 771.492 549.353H771.24Z", Color: 0x000000)]);
    private static readonly VectorDrawing Pi = new(560, 0, [new("M560 560H420V280H560V560Z", Color: 0xF1BE58), new("M420 0V280H280V140H0V0H420Z", Color: 0xF08F88), new("M140 560H0V140H140V280H280V420H140V560Z", Color: 0x4D9ABF)]);

    public ProviderMark(ProviderBook book, string instanceId, double size = 16, double badge = 0, string label = "")
    {
        IsTabStop = false;
        Width = Height = size;
        VerticalAlignment = VerticalAlignment.Center;
        var name = label.Length > 0 ? label : book.Label(instanceId);
        var look = book.Look(instanceId);
        var grid = new Grid { Children = { Logo(book.Brand(instanceId), name, size) } };
        if (badge > 0 && look.Color is not null)
        {
            var mark = new AccountBadge(name, look, badge) { HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Bottom };
            mark.Margin = new Thickness(-size, 0, -badge * 0.3, -badge * 0.3);
            grid.Children.Add(mark);
        }
        Content = grid;
        this.Decorative();
    }

    internal static FrameworkElement Logo(ProviderBrand? brand, string name, double size) => brand switch
    {
        ProviderBrand.Claude => new VectorIcon(Vectors.Claude, size, Tokens.Brush("Claude")),
        ProviderBrand.Codex => new VectorIcon(Vectors.OpenAi, size),
        ProviderBrand.Antigravity => new Image { Width = size, Height = size, Source = new BitmapImage(new Uri(System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "Antigravity.png"))) },
        ProviderBrand.Opencode => new VectorIcon(OpenCode, size),
        ProviderBrand.Gemini => new VectorIcon(Gemini, size, new LinearGradientBrush
        {
            MappingMode = BrushMappingMode.Absolute, StartPoint = new(2.779, 11.380), EndPoint = new(31.010, 20.926),
            GradientStops =
            {
                new GradientStop { Color = Tokens.Rgb(0xFF9168C0), Offset = 0.0671 }, new GradientStop { Color = Tokens.Rgb(0xFF5684D1), Offset = 0.3426 },
                new GradientStop { Color = Tokens.Rgb(0xFF1BA1E3), Offset = 0.6721 },
            },
        }),
        ProviderBrand.Kiro => new VectorIcon(Kiro, size),
        ProviderBrand.Pi => new VectorIcon(Pi, size * 0.88).With(v => v.HorizontalAlignment = HorizontalAlignment.Center),
        _ => Initials(name, size),
    };

    /// <summary>For a brand without a drawing: its letters on a square; one letter when it is small.</summary>
    private static Border Initials(string name, double size)
    {
        var letters = Rust.ProviderMarkInitials(name);
        if (size < 14 && letters.Length > 1) letters = letters[..1];
        return new Border
        {
            Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.26), Background = Tokens.Brush("Fg08"), BorderBrush = Tokens.Brush("Fg14"), BorderThickness = new Thickness(0.5),
            Child = new Viewbox { Stretch = Stretch.Uniform, StretchDirection = StretchDirection.DownOnly, Child = Kit.Text(letters, size * (letters.Length > 1 ? 0.42 : 0.56), "Fg", FontWeights.SemiBold).With(t => { t.Opacity = 0.7; t.HorizontalAlignment = HorizontalAlignment.Center; t.IsTextScaleFactorEnabled = false; }) },
        };
    }
}

/// <summary>The letters of an account on its color (ProviderAccountBadge).</summary>
public sealed partial class AccountBadge : UserControl
{
    public AccountBadge(string name, AccountLook look, double size)
    {
        IsTabStop = false;
        var color = look.Color ?? 0x64748B;
        var letters = look.Badge.Length > 0 ? look.Badge[..Math.Min(3, look.Badge.Length)] : Rust.ProviderMarkInitials(name);
        var text = Kit.Text(letters, size * 0.62, "Fg", look.Bold ? FontWeights.ExtraBold : FontWeights.SemiBold).With(t =>
        {
            t.Foreground = Tokens.Fixed(Rust.ProviderForeground(Rust.ProviderHex(color)));
            t.HorizontalAlignment = HorizontalAlignment.Center;
            t.IsTextScaleFactorEnabled = false;
            t.TextTrimming = TextTrimming.None;
            if (look.Font == "serif") t.FontFamily = new FontFamily("Georgia"); else if (look.Font == "monospaced") t.FontFamily = Families.Mono;
        });
        Content = new Border
        {
            MinWidth = size, Height = size, CornerRadius = new CornerRadius(size / 2), Padding = new Thickness(size * 0.22, 0, size * 0.22, 0), Background = Tokens.Fixed(color),
            BorderBrush = Tokens.Fixed(0x000000, 0.18), BorderThickness = new Thickness(0.5), Child = text,
        };
        this.Decorative();
    }
}
